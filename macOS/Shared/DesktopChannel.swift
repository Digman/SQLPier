import Darwin
import Foundation

/// The private socket is negotiated with a control frame before sending a
/// desktop request. Returning nil allows the bundled one-shot transport *only*
/// before submission. Lost or malformed replies can never trigger a retry.
final class DesktopChannelPool {
  static let shared = DesktopChannelPool()
  private let lock = NSLock()
  private var available = [(channel: DesktopChannel, prepared: Bool)]()
  private let directory: String?

  init(directory: String? = nil) {
    self.directory = directory ?? Self.defaultDirectory
  }

  func exchange(_ request: Data, progress: Progress?, prepare: (() throws -> Void)? = nil) throws -> Object? {
    if progress?.isCancelled == true { throw CancellationError() }
    guard request.count < (12 << 20) - 64, let root = directory else {
      try prepare?()
      return nil
    }
    // Passive requests can reuse a socket without starting the service. A
    // socket opened this way cannot bypass preparation on the first active use.
    let cached: (channel: DesktopChannel, prepared: Bool)? = lock.withLock {
      while let item = available.popLast() {
        if (prepare == nil || item.prepared) && item.channel.reusable(in: root) { return item }
      }
      return nil
    }
    if cached == nil { try prepare?() }
    guard let channel = try cached?.channel ?? DesktopChannel.open(root) else { return nil }
    let reply = try channel.perform(request, progress: progress)
    if reply.str("code") != "busy" {
      lock.withLock {
        if available.count < 4 { available.append((channel, cached?.prepared ?? (prepare != nil))) }
      }
    }
    return reply
  }

  fileprivate static var defaultDirectory: String? {
    let env = ProcessInfo.processInfo.environment
    if let custom = env["SQLPIER_HOME"] { return custom.hasPrefix("/") ? custom : nil }
    guard let home = env["HOME"], home.hasPrefix("/") else { return nil }
    return home + "/Library/Application Support/SQLPier/Library"
  }
}

/// The last workspace releases this socket, including on a crash. Never put it
/// into the request pool or serialize it with the public connection fields.
final class WorkspaceConnection {
  let profile: Object
  var superseded = false  // Main thread only, shared by duplicates.
  private let lifetime: DesktopChannel

  private init(_ profile: Object, _ channel: DesktopChannel) {
    self.profile = profile
    lifetime = channel
  }

  // Only call off the main thread. A missing capability must never fall back to
  // ordinary execution by saved ID, or an old tab could follow a later edit.
  private static func acquire(_ request: Object, unsupported: String) throws -> (Object, DesktopChannel) {
    let data = try RPC.frame(request)
    guard let root = DesktopChannelPool.defaultDirectory else { throw PierError(L("server.socket")) }
    try DesktopService.shared.prepare()
    guard let channel = try DesktopChannel.open(root, pooled: false) else {
      throw PierError(L("server.socket"))
    }
    let reply = try channel.transmit(data + Data([10]), limit: 12 << 20)
    if !reply.flag("ok"), reply.str("error") == "未知动作" { throw PierError(L(unsupported)) }
    guard let result = try RPC.checkedReply(reply) as? Object else { throw PierError(L("ui.invalid_result")) }
    return (result, channel)
  }

  static func bind(_ saved: Object) throws -> WorkspaceConnection {
    let request: Object = ["op": "workspaceOpen", "id": saved.str("id"),
      "revision": saved.num("revision"), "viewRevision": saved.num("viewRevision")]
    let (result, channel) = try acquire(request, unsupported: "profiles.unsupported")
    let handle = result.str("workspace")
    guard handle.hasPrefix("workspace:"), UUID(uuidString: String(handle.dropFirst(10))) != nil,
      var profile = result["profile"] as? Object, profile.str("id") == saved.str("id"),
      profile.num("revision") == saved.num("revision"), profile.num("viewRevision") == saved.num("viewRevision"),
      WorkspaceBinding(profile) == WorkspaceBinding(saved), profile.flag("readonly") == saved.flag("readonly"),
      profile.flag("tls") == saved.flag("tls"), SQL.sameName(profile.str("ca"), saved.str("ca")),
      DatabaseScope.names(profile) == DatabaseScope.names(saved)
    else { throw PierError(L("profiles.changed")) }
    profile["workspaceID"] = handle
    profile["schemaRead"] = result["schemaRead"]
    profile["tableFields"] = result["tableFields"]
    profile["serverVersion"] = saved["serverVersion"]
    profile["catalogTicket"] = saved["catalogTicket"]
    return WorkspaceConnection(profile, channel)
  }

  static func quick(_ request: Object) throws -> WorkspaceConnection {
    guard request.str("op") == "quickOpen" else { throw PierError(L("ui.invalid_result")) }
    let (result, channel) = try acquire(request, unsupported: "quick.unsupported")
    guard let profile = result["profile"] as? Object, profile.isQuick,
      UUID(uuidString: String(profile.str("id").dropFirst(6))) != nil,
      profile.num("revision") == 0, !profile.flag("mcp"), !profile.flag("remember"),
      let submitted = request["profile"] as? Object,
      profile.flag("readonly") == submitted.flag("readonly"),
      profile.str("environment") == submitted.str("environment"),
      profile.lite == submitted.lite else { throw PierError(L("ui.invalid_result")) }
    var live = ConnectionProbe(result).workspaceProfile(profile)
    live["schemaRead"] = result["schemaRead"]
    live["tableFields"] = result["tableFields"]
    return WorkspaceConnection(live, channel)
  }
}

final class DesktopChannel {
  private let descriptor: Int32
  private let root: String
  private var seq = 0
  private var returned: TimeInterval = 0

  private init(_ fd: Int32, root: String) {
    descriptor = fd
    self.root = root
  }
  deinit { Darwin.close(descriptor) }

  private static func timeoutError() -> PierError {
    PierError(L(errno == EAGAIN || errno == ETIMEDOUT ? "server.localTimeout" : "server.frame"))
  }

  static func open(_ root: String, pooled: Bool = true) throws -> DesktopChannel? {
    var st = stat()
    guard lstat(root, &st) == 0 else { return nil }
    guard st.st_uid == geteuid(), (st.st_mode & S_IFMT) == S_IFDIR,
      (st.st_mode & 0o077) == 0
    else { throw PierError(L("server.socket")) }
    let path = Array((root + "/pier.sock").utf8) + [0]
    var address = sockaddr_un()
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard path.count <= capacity else { return nil }
    let length = socklen_t(MemoryLayout<sockaddr_un>.size - capacity + path.count)
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(length)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw timeoutError() }
    let channel = DesktopChannel(fd, root: root)
    var one: Int32 = 1
    var timeout = timeval(tv_sec: 160, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
      setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0,
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0
    else { throw timeoutError() }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, length)
      }
    }
    if connected != 0 {
      if errno == ENOENT || errno == ECONNREFUSED { return nil }
      throw timeoutError()
    }
    var uid: uid_t = 0, gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
      throw PierError(L("server.socket"))
    }
    if !pooled { return channel }
    let hello = try channel.transmit(Data("{\"op\":\"desktopChannel\"}\n".utf8), limit: 4096)
    if hello.str("code") == "busy" { throw PierError(hello.str("error"), serverReply: true) }
    guard hello.flag("ok"), let data = hello["data"] as? Object, data.num("channel") == 1
    else { return nil }
    return channel
  }

  /// Keep the dedicated connection open until the service confirms cleanup.
  /// It never enters the pool, even when no query windows remain.
  static func adopt(pid: Int, instance: String) throws -> DesktopChannel {
    guard let root = DesktopChannelPool.defaultDirectory,
      let channel = try open(root, pooled: false)
    else { throw PierError(L("server.socket")) }
    let request: Object = ["op": "desktopAttach", "owner": getpid(), "pid": pid, "instance": instance]
    let offer = try channel.transmit(RPC.frame(request) + Data([10]), limit: 4096)
    guard let info = try RPC.checkedReply(offer) as? Object, info.num("pid") == pid,
      info.str("instance") == instance, info.str("mode") == "cli"
    else { throw PierError(L("server.frame")) }
    let reply = try channel.transmit(Data([49]), limit: 4096)
    guard let status = try RPC.checkedReply(reply) as? Object, status.num("pid") == pid,
      status.str("instance") == instance, status.num("desktopOwner") == Int(getpid())
    else { throw PierError(L("server.frame")) }
    return channel
  }

  func waitForExit() -> Bool {
    var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    var byte: UInt8 = 0
    return Darwin.poll(&event, 1, 5000) > 0
      && Darwin.recv(descriptor, &byte, 1, MSG_DONTWAIT) == 1 && byte == 49
  }

  var connected: Bool {
    var preview: UInt8 = 0
    let n = Darwin.recv(descriptor, &preview, 1, MSG_PEEK | MSG_DONTWAIT)
    return n < 0 && errno == EAGAIN
  }

  /// The peer closes idle channels after 45 s. Check for a close/restart
  /// before checkout, never after a partial send.
  func reusable(in directory: String) -> Bool {
    guard root.utf8.elementsEqual(directory.utf8),
      ProcessInfo.processInfo.systemUptime - returned < 30
    else { return false }
    return connected
  }

  /// An immutable read may be cancelled while blocked in recv. A callback
  /// racing completion must never shut down the next borrower's descriptor.
  private final class ReadGuard: @unchecked Sendable {
    let lock = NSLock()
    var socket: Int32?
    init(_ descriptor: Int32) { socket = descriptor }
    func finish() { lock.withLock { socket = nil } }
    func cancel() {
      lock.withLock {
        if let socket { _ = Darwin.shutdown(socket, SHUT_RDWR) }
      }
    }
  }

  func perform(_ request: Data, progress: Progress?) throws -> Object {
    let cancel = progress.map { _ in ReadGuard(descriptor) }
    if let cancel { progress?.cancellationHandler = { cancel.cancel() } }
    defer {
      cancel?.finish()
      progress?.cancellationHandler = nil
    }
    if progress?.isCancelled == true { throw CancellationError() }
    seq += 1
    var wire = Data("{\"seq\":\(seq),\"request\":".utf8)
    wire.append(request)
    wire.append(125)
    wire.append(10)
    do {
      let result = try transmit(wire, limit: 64 << 20)
      cancel?.finish()
      guard result["seq"] as? Int == seq else { throw PierError(L("server.frame")) }
      if progress?.isCancelled == true { throw CancellationError() }
      returned = ProcessInfo.processInfo.systemUptime
      return result
    } catch {
      if progress?.isCancelled == true { throw CancellationError() }
      throw error
    }
  }

  fileprivate func transmit(_ packet: Data, limit: Int) throws -> Object {
    try packet.withUnsafeBytes { bytes in
      guard let base = bytes.baseAddress else { throw PierError(L("ui.invalid_result")) }
      var offset = 0
      while offset < bytes.count {
        let n = Darwin.send(descriptor, base.advanced(by: offset), bytes.count - offset, 0)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw Self.timeoutError() }
        offset += n
      }
    }
    var bytes = Data()
    var chunk = [UInt8](repeating: 0, count: 64 << 10)
    while bytes.count < limit {
      let n = chunk.withUnsafeMutableBytes {
        Darwin.recv(descriptor, $0.baseAddress, min($0.count, limit - bytes.count), 0)
      }
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { throw n == 0 ? PierError(L("server.frame")) : Self.timeoutError() }
      let next = chunk.prefix(n)
      bytes.append(contentsOf: next)
      if next.last == 10 { return try RPC.decodeReply(bytes) }
    }
    throw PierError(L("server.replyLarge"))
  }
}
