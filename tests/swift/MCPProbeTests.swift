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
    XCTAssertEqual(status, .init(tools: 6, shared: 2, locked: 1))
    XCTAssertEqual(status.ready,1)
  }

  func testBadIDAndErrorDoNotIncludeServiceText() {
    XCTAssertThrowsError(try MCPProbe.inspect { _,_ in
      ["jsonrpc":"2.0","id":7,"error":["message":"untrusted reply"]]
    }) { error in XCTAssertFalse(error.localizedDescription.contains("untrusted reply")) }
  }

  func testConfigurationEscapesAndContainsOnlyHelper() throws {
    let url = URL(fileURLWithPath:"/Applications/Utilities/O'Connor/SQLPier.app/Contents/Helpers/sqlpier")
    let json = MCPConfiguration.json.text(for: url)
    let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object)
    let map = try XCTUnwrap(config["mcpServers"] as? Object)
    let service = try XCTUnwrap(map["sqlpier"] as? Object)
    XCTAssertEqual(service.str("command"),url.path)
    XCTAssertEqual(service["args"] as? [String],["mcp"])
    XCTAssertEqual(service.count,2)
    XCTAssertTrue(MCPConfiguration.command.text(for: url).contains("'\\''"))
    let token = Progress(totalUnitCount: 1)
    token.cancel()
    XCTAssertThrowsError(try MCPProbe.run(executable: url, progress: token)) {
      XCTAssertTrue($0 is CancellationError)
    }
  }
}
