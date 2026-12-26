import Foundation
import Darwin

enum MCPConfiguration: Int, CaseIterable {
  case json, service, command

  func text(for executable: URL) -> String {
    if self == .command {
      return "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "' mcp"
    }
    let service: Object = ["command": executable.path, "args": ["mcp"]]
    let root: Object = self == .service ? service : ["mcpServers": ["sqlpier": service]]
    guard let data = try? JSONSerialization.data(withJSONObject: root,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "" }
    return String(decoding: data, as: UTF8.self)
  }
}

struct MCPProbe {
  struct Status: Equatable {
    let tools: Int
    let shared: Int
    let locked: Int
    var ready: Int { shared - locked }
  }
  typealias Exchange = (_ frame: Object, _ response: Bool) throws -> Object
  static let protocolVersion = "2025-11-25"

  /// Exercise the same protocol as an external client. Only counters leave this
  /// function. No query, connection details or raw error body enter the report.
  static func inspect(_ exchange: Exchange) throws -> Status {
    var serial = 0
    func call(_ method: String, _ arguments: Object = [:]) throws -> Object {
      serial += 1
      let reply = try exchange(["jsonrpc": "2.0", "id": serial, "method": method, "params": arguments], true)
      guard reply.str("jsonrpc") == "2.0", reply["id"] as? Int == serial, reply["error"] == nil,
        let value = reply["result"] as? Object, !value.flag("isError") else {
        throw PierError(L("mcpTest.protocol"))
      }
      return value
    }
    let initReply = try call("initialize", ["protocolVersion": protocolVersion,
      "capabilities": Object(), "clientInfo": ["name": "SQLPier", "version": "1"]])
    guard (initReply["serverInfo"] as? Object)?.str("name") == "sqlpier",
      initReply.str("protocolVersion") == protocolVersion else { throw PierError(L("mcpTest.version")) }
    _ = try exchange(["jsonrpc": "2.0", "method": "notifications/initialized"], false)
    let listing = try call("tools/list")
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
        let more = data["hasMore"] as? Bool, rows.count <= limit,
        data["offset"] as? Int == seen.count, data["count"] as? Int == rows.count
      else { throw PierError(L("mcpTest.connections")) }
      for row in rows {
        guard row["readOnly"] as? Bool == true, let isLocked = row["locked"] as? Bool,
          !row.str("id").isEmpty, seen.insert(row.str("id")).inserted else {
          throw PierError(L("mcpTest.connections"))
        }
        if isLocked { locked += 1 }
      }
      if !more { break }
      guard !rows.isEmpty, data["nextOffset"] as? Int == seen.count else {
        throw PierError(L("mcpTest.connections"))
      }
    }
    return Status(tools: tools.count, shared: seen.count, locked: locked)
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
