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
  // 版本号仅供比对。协议与工具兼容性仍由握手和能力标记决定。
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

    static var desktop: String? {
      version(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
    }

    var label: String {
      let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).map { " (\($0))" } ?? ""
      return L("mcpTest.components", ["app": (Self.desktop ?? "—") + build, "service": service ?? "—"])
    }

    func matches(_ desktop: String?) -> Bool? {
      guard let desktop, let service else { return nil }
      return service == desktop
    }

    static func bridges(_ state: Object?) -> String {
      guard let count = state?.strictInt("stdioBridges"), count >= 0 else { return L("mcpTest.noCount") }
      return L("mcpTest.bridges", ["count": String(count)])
    }

    static func launchInfo(_ state: Object) -> String {
      let source: String
      if state["desktopOwner"] is NSNull { source = L("mcpTest.independent") }
      else if let owned = MCPProbe.owned(state) { source = L(owned ? "mcpTest.managed" : "mcpTest.other") }
      else { source = L("mcpTest.ownerUnknown") }
      guard let pid = state.strictInt("pid"), pid > 0 else { return source }
      return source + "  ·  PID \(pid)"
    }
  }

  struct Status: Equatable {
    let tools: Int
    let shared: Int
    let locked: Int
    var components = Components()
    var ready: Int { shared - locked }

    var summary: String {
      L("mcpTest.summary", ["tools": String(tools), "shared": String(shared),
                            "ready": String(ready), "locked": String(locked)])
    }

    var guidance: String {
      var lines = [summary]
      if let hint = MCPProbe.accessHint(shared: shared, locked: locked) { lines.append(hint) }
      return lines.joined(separator: "\n")
    }
  }
  typealias Exchange = (_ frame: Object, _ response: Bool) throws -> Object
  static let protocolVersion = "2025-11-25"
  static let httpProtocols = [protocolVersion, "2025-06-18"]
  static let protocols = httpProtocols + ["2025-03-26", "2024-11-05"]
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
    return state.strictFlag("sqlPermissions") == true ? nil : upgrade(owned: owned)
  }

  static func compatible(_ helper: Object?, _ service: Object?) -> Bool {
    helper?.strictInt("bridgeProtocol") == 2 && service?.strictInt("bridgeProtocol") == 2
  }

  /// This is a fresh client. Only counters, capability flags and display
  /// versions leave the check. It never queries a database or echoes errors.
  static func inspect(http: Bool = false, _ exchange: Exchange) throws -> Status {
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
    func validate(_ component: Object?) throws {
      if http {
        guard let component, !component.str("toolset").isEmpty else { throw PierError(L("mcpHttp.invalid")) }
      } else if !compatible(helper, component) {
        throw PierError(L("mcpTest.bridge"))
      }
    }
    try validate(service)
    _ = try exchange(["jsonrpc": "2.0", "method": "notifications/initialized"], false)
    let listing = try call("tools/list")
    let current = (listing["_meta"] as? Object)?[serviceKey] as? Object
    try validate(current)
    if let before = service?["toolset"] as? String, let after = current?["toolset"] as? String,
      before != after { throw PierError(L("mcpTest.changed")) }
    let tools = listing["tools"] as? [Object] ?? []
    let available = Set(tools.map { $0.str("name") })
    // 工具名不变时也要检查批次能力，不能用相同的版本号推断后台已更新。
    for tool in tools {
      let name = tool.str("name")
      guard ["run_query", "start_query", "get_query", "execute_sql"].contains(name) else { continue }
      let key = name == "get_query" ? "resultIndex" : "statements"
      guard let schema = tool["inputSchema"] as? Object, let properties = schema["properties"] as? Object,
        let field = properties[key] as? Object, field.str("type") == (key == "resultIndex" ? "integer" : "array")
      else { throw PierError(L("mcpTest.tools")) }
    }
    guard available.isSuperset(of: ["list_connections", "describe_table", "search_schema",
      "run_query", "start_query", "get_query", "cancel_query", "get_table_context", "execute_sql"]),
      !available.contains(""), available.count == tools.count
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
        guard let scope = MCPLevel(rawValue: row.str("scope")), scope != .off,
          row.strictFlag("readOnly") == (scope != .write),
          let ops = MCPOperations(value: row["operations"]), ops.isEmpty || scope.supportsOperations,
          !ops.processList || (row.str("engine") == "mysql" && available.contains("process_list")),
          !ops.killQuery || available.contains("kill_query"), !ops.exportResults || available.contains("export_results"),
          let isLocked = row.strictFlag("locked"),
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
    return Status(tools: tools.count, shared: seen.count, locked: locked,
      components: Components(helper: helper, service: server))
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
