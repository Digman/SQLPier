import XCTest
@testable import SQLPier

final class MCPProbeTests: XCTestCase {
  let tools = ["list_connections", "describe_table", "search_schema", "run_query", "start_query",
    "get_query", "cancel_query", "get_table_context", "execute_sql"]
  let meta: Object = [MCPProbe.helperKey: ["bridgeProtocol": 2], MCPProbe.serviceKey: ["bridgeProtocol": 2]]
  let operations = ["processList": false, "killQuery": false, "exportResults": false]
  private func tool(_ name: String) -> Object {
    let key = name == "get_query" ? "resultIndex" : "statements"
    let property = ["type": key == "resultIndex" ? "integer" : "array"]
    return ["name": name, "inputSchema": ["properties": [key: property]]]
  }

  func testPagedConnectionCheckOnlyListsNamesAndFlags() throws {
    var calls: [String] = []
    let status = try MCPProbe.inspect { request, response in
      let method = request.str("method")
      calls.append(method)
      var result = Object()
      switch method {
      case "initialize":
        result = ["protocolVersion": MCPProbe.protocolVersion, "serverInfo":["name":"sqlpier"], "_meta":meta]
      case "notifications/initialized":
        XCTAssertFalse(response)
        XCTAssertNil(request["id"])
        return [:]
      case "tools/list":
        result = ["_meta":meta,"tools": tools.map(tool)]
      case "tools/call":
        let args = try XCTUnwrap(request["params"] as? Object)
        XCTAssertEqual(args.str("name"),"list_connections")
        let scope = try XCTUnwrap(args["arguments"] as? Object)
        let offset = scope.num("offset")
        XCTAssertLessThanOrEqual(offset, 1)
        let rows: [Object] = [["id":String(offset),"locked":offset > 0,"readOnly":true,"scope":"read","operations":operations]]
        let page: Object = ["connections":rows,"offset":offset,"count":1,"hasMore":offset == 0,"nextOffset":1]
        result = ["structuredContent":page,"isError":false]
      default: XCTFail("unsolicited method")
      }
      return ["jsonrpc":"2.0","id":request.num("id"),"result":result]
    }
    XCTAssertEqual(calls, ["initialize", "notifications/initialized","tools/list","tools/call","tools/call"])
    XCTAssertEqual(status, .init(tools: tools.count, shared: 2, locked: 1))
    XCTAssertEqual(status.ready,1)
    XCTAssertTrue(status.guidance.contains(L("mcpTest.unlock")))
    XCTAssertFalse(status.components.label.contains(L("mcpTest.external")))
    XCTAssertNil(status.components.matches("0.9.0"))
  }

  func testVersionsAndBridgeCountDoNotInferClientHealth() {
    let versions = MCPProbe.Components(helper: ["version": "0.7.0"], service: ["version": "0.9.0"])
    XCTAssertEqual(versions.matches("0.9.0"), true)
    XCTAssertEqual(versions.matches("0.8.1"), false)
    XCTAssertNil(versions.matches(nil))
    XCTAssertEqual(versions.service, "0.9.0")
    XCTAssertEqual(versions.helper, "0.7.0")
    XCTAssertEqual(versions.label, MCPProbe.Components(service: ["version": "0.9.0"]).label)
    for count in [0, 1, 31] {
      XCTAssertEqual(MCPProbe.Components.bridges(["stdioBridges": count]),
                     L("mcpTest.bridges", ["count": String(count)]))
    }
    for value in [false, -1, 1.5, "12", NSNull()] as [Any] {
      XCTAssertEqual(MCPProbe.Components.bridges(["stdioBridges": value]), L("mcpTest.noCount"))
    }
    XCTAssertEqual(MCPProbe.Components.bridges([:]), L("mcpTest.noCount"))
    XCTAssertTrue(MCPProbe.Components.launchInfo(["desktopOwner": NSNull(), "pid": 4242])
      .contains(L("mcpTest.independent") + "  ·  PID 4242"))
    XCTAssertTrue(MCPProbe.Components.launchInfo(["desktopOwner": Int(getpid())]).contains(L("mcpTest.managed")))
    XCTAssertEqual(MCPProbe.Components.launchInfo([:]), L("mcpTest.ownerUnknown"))
  }

  func testCompatibilityUsesProtocolAndContractsInsteadOfReleaseNumbers() throws {
    func inspect(version: String, wire: Int?, list: String, handshake: String = "a") throws -> MCPProbe.Status {
      try MCPProbe.inspect { request, _ in
        var result = Object()
        let helper: Object = ["version": "0.7.0", "bridgeProtocol": 2]
        let service: Object = ["bridgeProtocol": wire ?? 2, "toolset": handshake]
        switch request.str("method") {
        case "initialize":
          result = ["protocolVersion": "2025-06-18", "serverInfo": ["name": "sqlpier", "version": version]]
          if wire != nil { result["_meta"] = [MCPProbe.helperKey: helper, MCPProbe.serviceKey: service] }
        case "notifications/initialized": return [:]
        case "tools/list":
          result["tools"] = (tools + ["extra"]).map(tool)
          if wire != nil { result["_meta"] = [MCPProbe.serviceKey: ["bridgeProtocol": wire!, "toolset": list] as Object] }
        case "tools/call":
          result["structuredContent"] = ["connections": [Object](), "offset": 0, "count": 0, "hasMore": false] as Object
        default: XCTFail("Unexpected request")
        }
        return ["jsonrpc": "2.0", "id": request.num("id"), "result": result]
      }
    }
    let newer = try inspect(version: "0.8.0", wire: 2, list: "a")
    XCTAssertEqual(newer.components.helper, "0.7.0")
    XCTAssertEqual(newer.components.service, "0.8.0")
    XCTAssertEqual(newer.guidance, newer.summary + "\n" + L("mcpTest.share"))
    XCTAssertThrowsError(try inspect(version: "0.7.0", wire: nil, list: "a"))
    XCTAssertNil(MCPProbe.Components.version("0.7.0\nuntrusted"))
    XCTAssertThrowsError(try inspect(version: "0.7.0", wire: 1, list: "a")) {
      XCTAssertEqual(($0 as? PierError)?.message, L("mcpTest.bridge"))
    }
    XCTAssertThrowsError(try inspect(version: "0.7.0", wire: 2, list: "b")) {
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
    var state: Object = ["sqlPermissions": true, "mcpHelper": ["bridgeProtocol": 2], "mcp": ["bridgeProtocol": 1]]
    XCTAssertEqual(MCPProbe.upgradeHint(state, owned: false), L("mcpTest.bridge"))
    state["mcp"] = ["bridgeProtocol": 2, "protocolVersions": ["unrecognized"]] as Object
    XCTAssertEqual(MCPProbe.upgradeHint(state, owned: true), L("mcpTest.version"))
    state["mcp"] = ["bridgeProtocol": 2, "protocolVersions": ["2025-03-26"]] as Object
    XCTAssertNil(MCPProbe.upgradeHint(state, owned: true))
    state["sqlPermissions"] = false
    XCTAssertEqual(MCPProbe.upgradeHint(state, owned: false), L("mcpTest.standalone"))
    XCTAssertEqual(MCPProbe.upgradeHint(state, owned: true), L("mcpTest.owned"))
    XCTAssertNil(MCPProbe.accessHint(shared: nil, locked: nil))
    XCTAssertNil(MCPProbe.accessHint(shared: 1, locked: 0))
    XCTAssertEqual(MCPProbe.accessHint(shared: 0, locked: 0), L("mcpTest.share"))
    XCTAssertEqual(MCPProbe.accessHint(shared: 1, locked: 1), L("mcpTest.unlock"))
  }

  func testWriteGrantRequiresConsistentFlagsAndTool() throws {
    func probe(_ row: Object, missing: String? = nil, old: String? = nil) throws -> MCPProbe.Status {
      try MCPProbe.inspect { request, _ in
        let result: Object
        switch request.str("method") {
        case "initialize":
          result = ["protocolVersion": MCPProbe.protocolVersion, "serverInfo": ["name": "sqlpier"], "_meta":meta]
        case "notifications/initialized": return [:]
        case "tools/list":
          result = ["_meta":meta, "tools": tools.filter { $0 != missing }.map { $0 == old ? ["name": $0] : tool($0) }]
        case "tools/call":
          result = ["structuredContent": ["connections": [row], "offset": 0, "count": 1, "hasMore": false]]
        default: throw PierError("unexpected method")
        }
        return ["jsonrpc": "2.0", "id": request.num("id"), "result": result]
      }
    }
    var row: Object = ["id": "fixture", "locked": false, "readOnly": false,
      "scope": "write", "operations": operations]
    XCTAssertEqual(try probe(row).ready, 1)
    for name in ["run_query", "start_query", "get_query", "execute_sql"] {
      XCTAssertThrowsError(try probe(row, old: name)) {
        XCTAssertEqual(($0 as? PierError)?.message, L("mcpTest.tools"))
      }
      XCTAssertThrowsError(try probe(row, missing: name))
    }
    for invalid: Object in [["readOnly": true], ["scope": "sample"], ["scope": "read"], ["scope": "off"],
      ["operations": ["processList": false, "killQuery": false, "exportResults": true]]] {
      XCTAssertThrowsError(try probe(row.merging(invalid) { _, v in v }))
    }
    row["scope"] = "sample"
    row["readOnly"] = true
    XCTAssertEqual(try probe(row).ready, 1)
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
