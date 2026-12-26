import Darwin
import Foundation

/// A closed window may go away before the service releases its transaction.
/// Keep just the reviewed identity until the release has been acknowledged.
struct DesktopSession: Hashable {
  let id, session, lease: String

  init?(_ tab: QueryPane) {
    guard !tab.lease.isEmpty && !tab.closedSession else { return nil }
    id = tab.profile.executionID
    session = tab.session
    lease = tab.lease
  }

  init?(_ request: Object, lease: String) {
    id = request.str("id")
    session = request.str("session")
    self.lease = lease
    guard !id.isEmpty, !session.isEmpty, !lease.isEmpty else { return nil }
  }

  var identity: Object { ["id": id, "session": session, "lease": lease] }
  var close: Object { ["op": "close", "id": id, "session": session, "lease": lease] }
}

/// Main-loop bookkeeping shared by query tabs and temporary tool sessions.
/// Never retain the SQL or replay an admission whose response was lost.
struct DesktopLeases {
  var sessions = Set<DesktopSession>()
  private var missing = [String: Object]()
  var needsCheck: Bool { !sessions.isEmpty || !missing.isEmpty }

  mutating func received(_ request: Object, _ result: Result<Any, Error>) {
    let session = request.str("session"), previous = request.str("lease")
    guard !session.isEmpty, !request.flag("transient") else { return }
    if request.str("op") == "close" {
      guard let target = DesktopSession(request, lease: previous) else { return }
      if case .success(let value) = result, value as? Bool == true {
        sessions.remove(target)
        missing.removeValue(forKey: session)
      } else {
        sessions.insert(target)
      }
      return
    }
    guard previous.isEmpty, !request.str("requestID").isEmpty else { return }
    if case .success(let value as Object) = result, !value.str("job").isEmpty,
      let target = DesktopSession(request, lease: value.str("lease"))
    {
      sessions.insert(target)
      missing.removeValue(forKey: session)
    } else if case .failure(let error as PierError) = result, error.serverReply,
      request.str("op") == "start" {
      return
    } else {
      missing[session] = [
        "op": "receipt", "id": request.str("id"), "session": session, "lease": "",
        "requestID": request.str("requestID"),
      ]
    }
  }

  /// A missing first response may have created a session. Only its exact
  /// receipt can recover the lease. The service still validates the full set.
  func reviewed(lookup: (Object) throws -> Any) -> [DesktopSession] {
    var targets = sessions
    for request in missing.values {
      guard let reply = try? lookup(request) as? Object, !reply.str("job").isEmpty,
        let target = DesktopSession(request, lease: reply.str("lease"))
      else { continue }
      targets.insert(target)
    }
    return Array(targets)
  }
}

/// Owns only the helper this app launched. An already listening CLI service or
/// another app's helper may be used, but is never stopped by this instance.
final class DesktopService {
  static let shared = DesktopService()

  private final class Child {
    let process = Process()
    let lifetime = Pipe()
    let exited = DispatchSemaphore(value: 0)

    func launch() throws -> Bool {
      let ready = Pipe()
      process.executableURL = RPC.engine
      process.arguments = ["desktop-serve"]
      process.standardInput = lifetime
      process.standardOutput = ready
      process.standardError = FileHandle.nullDevice
      process.terminationHandler = { [exited] _ in exited.signal() }
      try process.run()
      defer { try? ready.fileHandleForReading.close() }
      // Wait only on the initial launch. The service sends a byte after binding
      // its socket. No SQL request has been submitted at this point.
      var descriptor = pollfd(
        fd: ready.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
      let count = Darwin.poll(&descriptor, 1, 5000)
      guard count > 0 else {
        throw PierError(L(count == 0 ? "server.localTimeout" : "status.startFailed"))
      }
      switch try ready.fileHandleForReading.read(upToCount: 1)?.first {
      case 49: return true   // Bound the socket.
      case 48: return false  // Concurrent owner is ready.
      default: throw PierError(L("status.startFailed"))
      }
    }

    deinit { try? lifetime.fileHandleForWriting.close() }
  }

  private let lock = NSLock()
  private var child: Child?
  private var quitting = false

  /// Called off the main thread only when no reusable desktop channel exists.
  /// Serialize first use across concurrently opening tabs and a pending quit.
  func prepare() throws {
    try lock.withLock {
      guard !quitting else { throw PierError(L("server.stopping")) }
      if child?.process.isRunning == true { return }
      child = nil
      if try serviceExists() { return }
      let next = Child()
      if try next.launch() { child = next }
    }
  }

  private func serviceExists() throws -> Bool {
    guard let status = try RPC.call(["op": "status"]) as? Object,
      let running = status["running"] as? Bool
    else { throw PierError(L("ui.invalid_result")) }
    return running
  }

  enum Shutdown: Equatable {
    case stopped, borrowed([DesktopSession]), unconfirmed
  }

  /// A definite refusal leaves every lease intact. A lost acknowledgement
  /// must not return those leases to the editor as if they were still valid.
  private func stop(
    _ leases: DesktopLeases, cleanupIssue: String?, restarting: Bool, before deadline: DispatchTime
  )
    throws -> Shutdown
  {
    let targets = leases.reviewed { request in
      guard DispatchTime.now() < deadline else { throw PierError(L("server.localTimeout")) }
      return try RPC.call(request)
    }
    return try lock.withLock {
      guard DispatchTime.now() < deadline else { throw PierError(L("server.localTimeout")) }
      guard !quitting else { throw PierError(L("server.stopping")) }
      guard let running = child, running.process.isRunning else {
        child = nil
        if !restarting && !leases.needsCheck && cleanupIssue == nil {
          quitting = true
          return .stopped
        }
        let running = try serviceExists()
        if restarting && running { throw PierError(L("status.externalHelp")) }
        if running, let cleanupIssue { throw PierError(cleanupIssue) }
        quitting = !restarting
        return running ? .borrowed(targets) : .stopped
      }
      if let cleanupIssue { throw PierError(cleanupIssue) }
      do {
        let tabs = targets.map(\.identity)
        let response = try RPC.call([
          "op": "desktopQuit", "owner": getpid(), "pid": running.process.processIdentifier, "tabs": tabs,
        ])
        guard response as? Bool == true else { return .unconfirmed }
      } catch let e as PierError where e.serverReply {
        throw e
      } catch {
        return .unconfirmed
      }
      guard running.exited.wait(timeout: .now() + 5) == .success,
        running.process.terminationReason == .exit, running.process.terminationStatus == 0
      else { return .unconfirmed }
      child = nil
      quitting = !restarting
      return .stopped
    }
  }

  func stop(_ leases: DesktopLeases, cleanupIssue: String? = nil, restarting: Bool = false,
    completion: @escaping (Result<Shutdown, Error>) -> Void
  ) {
    // Keep receipt recovery bounded and do not issue a stop after the quit
    // window has expired. A lookup is read-only and must never launch a service.
    let deadline = DispatchTime.now() + 12
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result {
        let outcome = try self.stop(
          leases, cleanupIssue: cleanupIssue, restarting: restarting, before: deadline)
        if restarting {
          guard outcome == .stopped else { throw PierError(L("close.unconfirmed")) }
          try self.prepare()
        }
        return outcome
      }
      RunLoop.main.perform(inModes: [.default, .common, .modalPanel]) { completion(result) }
      CFRunLoopWakeUp(CFRunLoopGetMain())
    }
  }

  func resume() { lock.withLock { quitting = false } }
}
