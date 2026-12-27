import Foundation
import Darwin

enum MCPConfiguration: Int, CaseIterable {
  case json, service, command

  func text(for executable: URL) -> String {
    if self == .command {
      return "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "' mcp"
    }
    guard let data = try? JSONSerialization.data(withJSONObject: executable.path,
      options: [.fragmentsAllowed, .withoutEscapingSlashes]) else { return "" }
    let entry = """
    {
      "command": \(String(decoding: data, as: UTF8.self)),
      "args": ["mcp"]
    }
    """
    if self == .service { return entry }
    let nested = entry.replacingOccurrences(of: "\n", with: "\n    ")
    return """
    {
      "mcpServers": {
        "sqlpier": \(nested)
      }
    }
    """
  }
}

struct MCPProbe {
  // Only data returned by the bundled helper is known. A client's already
  // running stdio process cannot be inferred from a new probe or the socket.
  struct Components: Equatable {
    var helper: String?
    var service: String?

    static func version(_ value: String) -> String? {
      guard (1...24).contains(value.utf8.count), value.first?.isNumber == true,
        value.allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLetter || ".+-".contains($0)) })
      else { return nil }
      return value
    }

    init(helper: Object? = nil, service: Object? = nil) {
      self.helper = Self.version(helper?.str("version") ?? "")
      self.service = Self.version(service?.str("version") ?? "")
    }

    var label: String {
      let info = Bundle.main.infoDictionary
      let desktop = info?["CFBundleShortVersionString"] as? String ?? "—"
      let build = (info?["CFBundleVersion"] as? String).map { " (\($0))" } ?? ""
      return L("mcpTest.components", ["app": desktop + build, "helper": helper ?? "—",
                                     "service": service ?? "—"]) + "\n" + L("mcpTest.external")
    }
  }

  struct Status: Equatable {
    enum Missing { case bridge, service }
    let tools: Int
    let shared: Int
    let locked: Int
    var components = Components()
    var missing: Missing?
    var limited: Bool { missing != nil }
    var ready: Int { shared - locked }

    var summary: String {
      L("mcpTest.summary", ["tools": String(tools), "shared": String(shared),
                            "ready": String(ready), "locked": String(locked)])
    }

    func guidance(owned: Bool?) -> String {
      var lines = [summary]
      if let missing {
        lines.append(missing == .bridge ? L("mcpTest.bridge") : MCPProbe.upgrade(owned: owned))
      }
      if let hint = MCPProbe.accessHint(shared: shared, locked: locked) { lines.append(hint) }
      return lines.joined(separator: "\n")
    }
  }
  typealias Exchange = (_ frame: Object, _ response: Bool) throws -> Object
  static let protocolVersion = "2025-11-25"
  static let protocols = [protocolVersion, "2025-06-18", "2025-03-26", "2024-11-05"]
  static let serviceKey = "io.github.digman.sqlpier/service"
  static let helperKey = "io.github.digman.sqlpier/bridge"

  static func upgrade(owned: Bool?) -> String {
    guard let owned else { return L("mcpTest.tools") }
    return L(owned ? "mcpTest.owned" : "mcpTest.standalone")
  }

  static func accessHint(shared: Int?, locked: Int?) -> String? {
    if shared == 0 { return L("mcpTest.share") }
    return (locked ?? 0) > 0 ? L("mcpTest.unlock") : nil
  }

  static func owned(_ state: Object) -> Bool? {
    if state["desktopOwner"] is NSNull { return false }
    return state.strictInt("desktopOwner").map { $0 == Int(getpid()) }
  }

  static func upgradeHint(_ state: Object, owned: Bool?) -> String? {
    let service = state["mcp"] as? Object
    if !compatible(state["mcpHelper"] as? Object, service) { return L("mcpTest.bridge") }
    if let supported = service?["protocolVersions"] as? [String],
      Set(supported).isDisjoint(with: protocols) { return L("mcpTest.version") }
    return state.strictFlag("scopedPermissions") == true ? nil : upgrade(owned: owned)
  }

  static func compatible(_ helper: Object?, _ service: Object?) -> Bool {
    // Old releases omit the metadata. Check observed capabilities instead
    // of inferring incompatibility from a missing field or a version string.
    guard let a = helper?.strictInt("bridgeProtocol"),
      let b = service?.strictInt("bridgeProtocol") else { return true }
    return a == b
  }

  /// This is a fresh client. Only counters, capability flags and display
  /// versions leave the check. It never queries a database or echoes errors.
  static func inspect(_ exchange: Exchange) throws -> Status {
    var serial = 0
    func call(_ method: String, _ arguments: Object = [:]) throws -> Object {
      serial += 1
      let reply = try exchange(["jsonrpc": "2.0", "id": serial, "method": method, "params": arguments], true)
      guard reply.str("jsonrpc") == "2.0", reply.strictInt("id") == serial else {
        throw PierError(L("mcpTest.protocol"))
      }
      if let error = reply["error"] as? Object, let data = error["data"] as? Object {
        switch data.str("code") {
        case "service_unavailable": throw PierError(L("mcpTest.unreachable"))
        case "bridge_incompatible": throw PierError(L("mcpTest.bridge"))
        case "reinitialize": throw PierError(L("mcpTest.version"))
        case "tools_changed": throw PierError(L("mcpTest.changed"))
        default: break
        }
      }
      guard reply["error"] == nil,
        let value = reply["result"] as? Object, !value.flag("isError") else {
        throw PierError(L("mcpTest.protocol"))
      }
      return value
    }
    let initReply = try call("initialize", ["protocolVersion": protocolVersion,
      "capabilities": Object(), "clientInfo": ["name": "SQLPier", "version": "1"]])
    guard let server = initReply["serverInfo"] as? Object, server.str("name") == "sqlpier",
      protocols.contains(initReply.str("protocolVersion"))
    else { throw PierError(L("mcpTest.version")) }
    let meta = initReply["_meta"] as? Object
    let helper = meta?[helperKey] as? Object
    let service = meta?[serviceKey] as? Object
    guard compatible(helper, service) else { throw PierError(L("mcpTest.bridge")) }
    _ = try exchange(["jsonrpc": "2.0", "method": "notifications/initialized"], false)
    let listing = try call("tools/list")
    let current = (listing["_meta"] as? Object)?[serviceKey] as? Object
    guard compatible(helper, current) else { throw PierError(L("mcpTest.bridge")) }
    if let before = service?["toolset"] as? String, let after = current?["toolset"] as? String,
      before != after { throw PierError(L("mcpTest.changed")) }
    let tools = (listing["tools"] as? [Object] ?? []).map { $0.str("name") }
    guard Set(tools).isSuperset(of: ["list_connections", "describe_table", "search_schema",
      "start_query", "get_query", "cancel_query"]), !tools.contains(""), Set(tools).count == tools.count
    else { throw PierError(L("mcpTest.tools")) }
    var seen = Set<String>()
    var locked = 0
    let limit = 100
    while true {
      let args: Object = ["limit": limit, "offset": seen.count]
      let reply = try call("tools/call", ["name":"list_connections", "arguments":args] as Object)
      guard let data = reply["structuredContent"] as? Object, let rows = data["connections"] as? [Object],
        let more = data.strictFlag("hasMore"), rows.count <= limit,
        data.strictInt("offset") == seen.count, data.strictInt("count") == rows.count
      else { throw PierError(L("mcpTest.connections")) }
      for row in rows {
        if row["operations"] != nil {
          guard let ops = MCPOperations(value: row["operations"]),
            !ops.processList || (row.str("engine") == "mysql" && tools.contains("process_list")),
            !ops.killQuery || tools.contains("kill_query"), !ops.exportResults || tools.contains("export_results"),
            !(ops.processList || ops.exportResults) || row.str("scope") == "read"
          else { throw PierError(L("mcpTest.connections")) }
        }
        let all = row.strictFlag("writeAllDatabases") == true
        guard row["writeAllDatabases"] == nil || all && row["writeDatabases"] == nil,
          let databases = (row["writeDatabases"] ?? [String]()) as? [String],
          let readOnly = row.strictFlag("readOnly"), readOnly == (!all && databases.isEmpty),
          readOnly || (row.str("scope") == "read" && tools.contains("write_row")
            && databases.allSatisfy(MCPWriteSelection.valid)), let isLocked = row.strictFlag("locked"),
          !row.str("id").isEmpty, seen.insert(row.str("id")).inserted else {
          throw PierError(L("mcpTest.connections"))
        }
        if isLocked { locked += 1 }
      }
      if !more { break }
      guard !rows.isEmpty, data.strictInt("nextOffset") == seen.count else {
        throw PierError(L("mcpTest.connections"))
      }
    }
    let complete = tools.contains("get_table_context") && tools.contains("write_row")
    let oldBridge = helper == nil && service?.strictInt("bridgeProtocol") != nil
    return Status(tools: tools.count, shared: seen.count, locked: locked,
      components: Components(helper: helper, service: server),
      missing: complete ? nil : oldBridge ? .bridge : .service)
  }

  static func run(executable: URL = RPC.engine, progress: Progress) throws -> Status {
    guard !progress.isCancelled else { throw CancellationError() }
    let input = Pipe(), output = Pipe()
    let process = Process()
    process.executableURL = executable
    process.arguments = ["mcp"]
    let environment = ProcessInfo.processInfo.environment
    process.environment = environment.filter { ["HOME","TMPDIR","SQLPIER_HOME","USER","LANG","PATH"].contains($0.key) }
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { throw PierError(L("mcpTest.start")) }
    let writer = input.fileHandleForWriting
    let reader = output.fileHandleForReading
    defer {
      try? writer.close()
      try? reader.close()
      if process.isRunning { process.terminate() }
      process.waitUntilExit()
    }
    _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
    let deadline = ProcessInfo.processInfo.systemUptime + 12
    return try inspect { frame, respond in
      if progress.isCancelled { throw CancellationError() }
      var request = try JSONSerialization.data(withJSONObject: frame)
      request.append(10)
      do { try writer.write(contentsOf: request) } catch { throw PierError(L("mcpTest.closed")) }
      if !respond { return [:] }
      var data = Data()
      var bytes = [UInt8](repeating: 0, count: 16384)
      var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
      while ProcessInfo.processInfo.systemUptime < deadline {
        if progress.isCancelled { throw CancellationError() }
        let event = poll(&fd, 1, 100)
        if event == 0 || event < 0 && errno == EINTR { continue }
        guard event > 0 else { throw PierError(L("mcpTest.closed")) }
        let n = bytes.withUnsafeMutableBytes { Darwin.read(fd.fd, $0.baseAddress, $0.count) }
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw PierError(L("mcpTest.closed")) }
        guard data.count + n <= 4 << 20 else { throw PierError(L("mcpTest.protocol")) }
        data.append(contentsOf: bytes.prefix(n))
        if bytes.prefix(n).contains(10) {
          guard let obj = try? JSONSerialization.jsonObject(with: data) as? Object else {
            throw PierError(L("mcpTest.protocol"))
          }
          return obj
        }
      }
      throw PierError(L("mcpTest.timeout"))
    }
  }
}
