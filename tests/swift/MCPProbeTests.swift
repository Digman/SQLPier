import XCTest
@testable import SQLPier

final class MCPProbeTests: XCTestCase {
  let tools = ["list_connections", "describe_table", "search_schema", "start_query", "get_query", "cancel_query"]
  func testPagedConnectionCheckOnlyListsNamesAndFlags() throws {
    var calls: [String] = []
    let status = try MCPProbe.inspect { request, response in
      let method = request.str("method")
      calls.append(method)
      var result = Object()
      switch method {
      case "initialize":
        result = ["protocolVersion": MCPProbe.protocolVersion, "serverInfo":["name":"sqlpier"]]
      case "notifications/initialized":
        XCTAssertFalse(response)
        XCTAssertNil(request["id"])
        return [:]
      case "tools/list":
        result = ["tools": tools.map { ["name": $0] }]
      case "tools/call":
        let args = try XCTUnwrap(request["params"] as? Object)
        XCTAssertEqual(args.str("name"),"list_connections")
        let scope = try XCTUnwrap(args["arguments"] as? Object)
        let offset = scope.num("offset")
        XCTAssertLessThanOrEqual(offset, 1)
        let rows: [Object] = [["id":String(offset),"locked":offset > 0,"readOnly":true]]
        let page: Object = ["connections":rows,"offset":offset,"count":1,"hasMore":offset == 0,"nextOffset":1]
        result = ["structuredContent":page,"isError":false]
      default: XCTFail("unsolicited method")
      }
      return ["jsonrpc":"2.0","id":request.num("id"),"result":result]
    }
    XCTAssertEqual(calls, ["initialize", "notifications/initialized","tools/list","tools/call","tools/call"])
    XCTAssertEqual(status, .init(tools: 6, shared: 2, locked: 1, missing: .service))
    XCTAssertEqual(status.ready,1)
    XCTAssertTrue(status.guidance(owned: false).contains(L("mcpTest.standalone")))
    XCTAssertTrue(status.guidance(owned: true).contains(L("mcpTest.owned")))
    XCTAssertTrue(status.guidance(owned: nil).contains(L("mcpTest.unlock")))
    XCTAssertTrue(status.components.label.contains(L("mcpTest.external")))
  }

  func testCompatibilityUsesProtocolAndContractsInsteadOfReleaseNumbers() throws {
    func inspect(version: String, wire: Int?, list: String, handshake: String = "a") throws -> MCPProbe.Status {
      try MCPProbe.inspect { request, _ in
        var result = Object()
        let helper: Object = ["version": "0.7.0", "bridgeProtocol": 1]
        let service: Object = ["bridgeProtocol": wire ?? 1, "toolset": handshake]
        switch request.str("method") {
        case "initialize":
          result = ["protocolVersion": "2025-06-18", "serverInfo": ["name": "sqlpier", "version": version]]
          if wire != nil { result["_meta"] = [MCPProbe.helperKey: helper, MCPProbe.serviceKey: service] }
        case "notifications/initialized": return [:]
        case "tools/list":
          result["tools"] = (tools + ["get_table_context", "write_row", "extra"]).map { ["name": $0] }
          if wire != nil { result["_meta"] = [MCPProbe.serviceKey: ["bridgeProtocol": wire!, "toolset": list] as Object] }
        case "tools/call":
          result["structuredContent"] = ["connections": [Object](), "offset": 0, "count": 0, "hasMore": false] as Object
        default: XCTFail("Unexpected request")
        }
        return ["jsonrpc": "2.0", "id": request.num("id"), "result": result]
      }
    }
    let newer = try inspect(version: "0.8.0", wire: 1, list: "a")
    XCTAssertFalse(newer.limited)
    XCTAssertEqual(newer.components.helper, "0.7.0")
    XCTAssertEqual(newer.components.service, "0.8.0")
    XCTAssertEqual(newer.guidance(owned: false), newer.summary + "\n" + L("mcpTest.share"))
    let legacy = try inspect(version: "0.7.0\nuntrusted", wire: nil, list: "a")
    XCTAssertFalse(legacy.limited)
    XCTAssertNil(legacy.components.helper)
    XCTAssertNil(legacy.components.service)
    XCTAssertFalse(legacy.components.label.contains("untrusted"))
    XCTAssertThrowsError(try inspect(version: "0.7.0", wire: 2, list: "a")) {
      XCTAssertEqual(($0 as? PierError)?.message, L("mcpTest.bridge"))
    }
    XCTAssertThrowsError(try inspect(version: "0.7.0", wire: 1, list: "b")) {
      XCTAssertEqual(($0 as? PierError)?.message, L("mcpTest.changed"))
    }
  }

  func testOnlyKnownDiagnosticsBecomeInstructions() {
    for (code, key) in [("tools_changed", "mcpTest.changed"), ("reinitialize", "mcpTest.version"),
      ("service_unavailable", "mcpTest.unreachable"), ("bridge_incompatible", "mcpTest.bridge"),
      ("other", "mcpTest.protocol")] {
      XCTAssertThrowsError(try MCPProbe.inspect { request, _ in
        let error: Object = ["message": "private", "data": ["code": code]]
        return ["jsonrpc": "2.0", "id": request.num("id"), "error": error]
      }) { XCTAssertEqual(($0 as? PierError)?.message, L(key)) }
    }
  }

  func testServiceHintsDoNotConfuseOwnershipOrAssumeBuildCompatibility() {
    XCTAssertNil(MCPProbe.owned([:]))
    XCTAssertEqual(MCPProbe.owned(["desktopOwner": NSNull()]), false)
    XCTAssertEqual(MCPProbe.owned(["desktopOwner": Int(getpid())]), true)
    XCTAssertEqual(MCPProbe.owned(["desktopOwner": Int(getpid()) + 1]), false)
    var state: Object = ["version": "0.7.0", "scopedPermissions": true]
    XCTAssertNil(MCPProbe.upgradeHint(state, owned: false))
    state["mcpHelper"] = ["bridgeProtocol": 1]
    state["mcp"] = ["bridgeProtocol": 2]
    XCTAssertEqual(MCPProbe.upgradeHint(state, owned: false), L("mcpTest.bridge"))
    state["mcp"] = ["protocolVersions": ["unrecognized"]]
    XCTAssertEqual(MCPProbe.upgradeHint(state, owned: true), L("mcpTest.version"))
    state["mcp"] = ["protocolVersions": ["2025-03-26"]]
    XCTAssertNil(MCPProbe.upgradeHint(state, owned: true))
    state["scopedPermissions"] = false
    XCTAssertEqual(MCPProbe.upgradeHint(state, owned: false), L("mcpTest.standalone"))
    XCTAssertEqual(MCPProbe.upgradeHint(state, owned: true), L("mcpTest.owned"))
    XCTAssertNil(MCPProbe.accessHint(shared: nil, locked: nil))
    XCTAssertNil(MCPProbe.accessHint(shared: 1, locked: 0))
    XCTAssertEqual(MCPProbe.accessHint(shared: 0, locked: 0), L("mcpTest.share"))
    XCTAssertEqual(MCPProbe.accessHint(shared: 1, locked: 1), L("mcpTest.unlock"))
  }

  func testWriteGrantRequiresConsistentFlagsAndTool() throws {
    func probe(_ row: Object, write: Bool) throws -> MCPProbe.Status {
      try MCPProbe.inspect { request, _ in
        let result: Object
        switch request.str("method") {
        case "initialize":
          result = ["protocolVersion": MCPProbe.protocolVersion, "serverInfo": ["name": "sqlpier"]]
        case "notifications/initialized": return [:]
        case "tools/list":
          result = ["tools": (tools + (write ? ["write_row"] : [])).map { ["name": $0] }]
        case "tools/call":
          result = ["structuredContent": ["connections": [row], "offset": 0, "count": 1, "hasMore": false]]
        default: throw PierError("unexpected method")
        }
        return ["jsonrpc": "2.0", "id": request.num("id"), "result": result]
      }
    }
    var row: Object = ["id": "fixture", "locked": false, "readOnly": false,
      "scope": "read", "writeDatabases": ["db"]]
    XCTAssertEqual(try probe(row, write: true).ready, 1)
    XCTAssertThrowsError(try probe(row, write: false))
    var gated = row
    gated["operations"] = ["processList": false, "killQuery": false, "exportResults": true]
    XCTAssertThrowsError(try probe(gated, write: true))
    gated["operations"] = ["processList": false, "killQuery": false, "exportResults": false]
    XCTAssertEqual(try probe(gated, write: true).ready, 1)
    row["scope"] = "sample"
    XCTAssertThrowsError(try probe(row, write: true))
    row["readOnly"] = true
    XCTAssertThrowsError(try probe(row, write: true))
    row["writeDatabases"] = "db"
    XCTAssertThrowsError(try probe(row, write: true))
    row = ["id": "all", "locked": false, "readOnly": false, "scope": "read", "writeAllDatabases": true]
    XCTAssertEqual(try probe(row, write: true).ready, 1)
    XCTAssertThrowsError(try probe(row, write: false))
    for invalid: Object in [
      ["readOnly": true], ["writeDatabases": ["db"]], ["writeAllDatabases": 1],
      ["writeAllDatabases": false], ["scope": "sample"],
    ] {
      let result = row.merging(invalid) { _, value in value }
      XCTAssertThrowsError(try probe(result, write: true))
    }
  }

  func testBadIDAndErrorDoNotIncludeServiceText() {
    XCTAssertThrowsError(try MCPProbe.inspect { _,_ in
      ["jsonrpc":"2.0","id":7,"error":["message":"untrusted reply"]]
    }) { error in XCTAssertFalse(error.localizedDescription.contains("untrusted reply")) }
  }

  func testConfigurationEscapesAndContainsOnlyHelper() throws {
    let url = URL(fileURLWithPath: "/Applications/O'Connor/\"示例\"\\test\n/SQLPier.app/Contents/Helpers/sqlpier")
    let json = MCPConfiguration.json.text(for: url)
    XCTAssertEqual(json.split(separator: "\n").count, 8)
    let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object)
    let map = try XCTUnwrap(config["mcpServers"] as? Object)
    let service = try XCTUnwrap(map["sqlpier"] as? Object)
    XCTAssertEqual(service.str("command"),url.path)
    XCTAssertEqual(service["args"] as? [String],["mcp"])
    XCTAssertEqual(service.count,2)
    let single = Data(MCPConfiguration.service.text(for: url).utf8)
    let standalone = try XCTUnwrap(JSONSerialization.jsonObject(with: single) as? Object)
    XCTAssertEqual(standalone.str("command"), url.path)
    XCTAssertEqual(standalone["args"] as? [String], ["mcp"])
    XCTAssertEqual(standalone.count, 2)
    XCTAssertTrue(MCPConfiguration.command.text(for: url).contains("'\\''"))
    let token = Progress(totalUnitCount: 1)
    token.cancel()
    XCTAssertThrowsError(try MCPProbe.run(executable: url, progress: token)) {
      XCTAssertTrue($0 is CancellationError)
    }
  }
}
