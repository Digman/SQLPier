import XCTest
@testable import SQLPier

final class MCPHTTPTests: XCTestCase {
  private let sample: Object = [
    "revision": UUID().uuidString, "enabled": true, "running": true,
    "sessions": 28, "port": 49152,
  ]

  func testPreviewDoesNotIncludeBearerAndCopyMatchesClientFormat() throws {
    let live = try XCTUnwrap(MCPHTTP(sample))
    let url = "http://127.0.0.1:49152/mcp", fixture = UUID().uuidString
    XCTAssertEqual(live.url?.absoluteString, url)
    for format in MCPHTTP.Format.allCases {
      let preview = live.configuration(format)
      XCTAssertTrue(preview.contains("Bearer ••••••••"))
      let copy = live.configuration(format, token: fixture)
      XCTAssertEqual(preview.replacingOccurrences(of: "••••••••", with: fixture), copy)
      if format == .codex {
        XCTAssertTrue(copy.contains("[mcp_servers.sqlpier]"))
        XCTAssertTrue(copy.contains("http_headers = { Authorization = \"Bearer \(fixture)\" }"))
        XCTAssertTrue(copy.contains("url = \"\(url)\""))
      } else {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(copy.utf8)) as? Object)
        let entry = format == .json ? json : try XCTUnwrap((json["mcpServers"] as? Object)?["sqlpier"] as? Object)
        XCTAssertEqual(entry.str("type"), "http")
        XCTAssertEqual(entry.str("url"), url)
        XCTAssertEqual((entry["headers"] as? Object)?.str("Authorization"), "Bearer \(fixture)")
      }
    }
    let disable = live.change(token: fixture)
    XCTAssertEqual(disable.strictFlag("enabled"), false)
    XCTAssertNil(disable["tokenHash"])
  }

  func testOnlyRunningLocalEndpointsCanBeCopied() throws {
    for (key, value) in ["enabled": false, "sessions": -1, "port": 65536, "revision": "invalid"] as Object {
      var state = sample
      state[key] = value
      XCTAssertNil(MCPHTTP(state))
    }
    var offline = sample
    offline["running"] = false
    offline["problem"] = "bind"
    let unavailable = try XCTUnwrap(MCPHTTP(offline))
    XCTAssertNil(unavailable.url)
    XCTAssertTrue(unavailable.configuration(.json).isEmpty)
    XCTAssertThrowsError(try MCPHTTPProbe().run(unavailable, token: "", progress: Progress(totalUnitCount: 1)))
  }

  func testHTTPProbeRejectsLegacyProtocolsAndReleasesTheSession() throws {
    let endpoint = try XCTUnwrap(MCPHTTP(sample))
    let url = try XCTUnwrap(endpoint.url)
    for version in ["2024-11-05", "2025-03-26"] {
      var methods = [String]()
      let id = UUID().uuidString
      let progress = Progress(totalUnitCount: -1)
      XCTAssertThrowsError(try MCPHTTPProbe.inspect(endpoint, token: "fixture", progress: progress) { request in
        methods.append(request.httpMethod ?? "")
        if request.httpMethod == "DELETE" {
          XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Session-Id"), id)
          XCTAssertNil(request.value(forHTTPHeaderField: "MCP-Protocol-Version"))
          return (nil, nil)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
          headerFields: ["Mcp-Session-Id": id])
        let body: Object = ["jsonrpc": "2.0", "id": 1, "result": ["protocolVersion": version]]
        return (response, try JSONSerialization.data(withJSONObject: body))
      }) { error in
        XCTAssertEqual((error as? PierError)?.message, L("mcpHttp.invalid"))
      }
      XCTAssertEqual(methods, ["POST", "DELETE"])
    }
  }

  func testChangeUsesOneWriteAndReadsBackOnlyUncertainReceipts() throws {
    let access = MCPAccess()
    let live = try XCTUnwrap(MCPHTTP(sample))
    var disabled = sample
    disabled["revision"] = UUID().uuidString
    disabled["enabled"] = false
    disabled["running"] = false
    disabled["sessions"] = 0
    let stopped = try XCTUnwrap(MCPHTTP(disabled))
    let lost: Result<Any, Error> = .failure(PierError("response unavailable"))
    let status: Object = ["running": true, "pid": 4242, "stdioBridges": 0, "mcpHttp": disabled]
    let replacement: Object = ["running": true, "pid": 5252, "stdioBridges": 3, "mcpHttp": sample]
    let cases: [(Result<Any, Error>, Result<Any, Error>, MCPAccess.HTTPChange)] = [
      (.success(disabled), lost, .confirmed(stopped)),
      (lost, .success(status), .readback(status)),
      (.success(sample), .success(replacement), .readback(replacement)),
      (lost, lost, .readback(nil)),
      (lost, .success(["running": false]), .readback(["running": false])),
    ]
    for (receipt, readback, expected) in cases {
      let done = expectation(description: "listener change")
      var calls = [String]()
      access.sender = { [weak access] request, reply in
        XCTAssertTrue(access?.busy == true)
        let op = request.str("op")
        calls.append(op)
        if op == "configureMcpHttp" {
          XCTAssertEqual(request.strictFlag("enabled"), false)
          XCTAssertNil(request["tokenHash"])
          reply(receipt)
        } else {
          XCTAssertEqual(op, "status")
          reply(readback)
        }
      }
      // Disabling skips the keychain. The sender is a fixture for both calls.
      access.configureHTTP(live) { result in
        XCTAssertFalse(access.busy)
        switch (result, expected) {
        case let (.confirmed(endpoint), .confirmed(wanted)):
          XCTAssertEqual(endpoint, wanted)
          XCTAssertEqual(calls, ["configureMcpHttp"])
        case let (.readback(state), .readback(wanted)):
          XCTAssertEqual(state as NSDictionary?, wanted as NSDictionary?)
          XCTAssertEqual(calls, ["configureMcpHttp", "status"])
        default: XCTFail("Unexpected HTTP change result")
        }
        done.fulfill()
      }
      wait(for: [done], timeout: 3)
    }
  }

  func testKnownSessionIsReleasedEvenIfInitializationIsCancelledOrMalformed() throws {
    let live = try XCTUnwrap(MCPHTTP(sample))
    let url = try XCTUnwrap(live.url)
    let header = "Mcp-Session-Id", session = UUID().uuidString
    for cancel in [true, false] {
      let progress = Progress(totalUnitCount: 1)
      var requests = [URLRequest]()
      XCTAssertThrowsError(try MCPHTTPProbe.inspect(live, token: "fixture", progress: progress) { request in
        requests.append(request)
        if request.httpMethod == "DELETE" { return (nil, nil) }
        if cancel { progress.cancel() }
        let reply = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
          headerFields: [header: session])
        return (reply, Data("{}".utf8))
      }) { error in
        XCTAssertEqual(error is CancellationError, cancel)
      }
      XCTAssertEqual(requests.map(\.httpMethod), ["POST", "DELETE"])
      XCTAssertEqual(requests.last?.value(forHTTPHeaderField: header), session)
      XCTAssertNil(requests.last?.httpBody)
    }
    var calls = 0
    XCTAssertThrowsError(try MCPHTTPProbe.inspect(live, token: "fixture", progress: Progress(totalUnitCount: 1)) { _ in
      calls += 1
      return (nil, nil)
    })
    XCTAssertEqual(calls, 1)
  }

  func testProbeAgainstStandaloneService() throws {
    guard let binary = ProcessInfo.processInfo.environment["SQLPIER_BIN"],
      FileManager.default.isExecutableFile(atPath: binary)
    else { throw XCTSkip("Set SQLPIER_BIN to the helper built by the batch checks") }
    let home = URL(fileURLWithPath: "/tmp").appendingPathComponent("pier-http-" + UUID().uuidString)
    let files = FileManager.default
    try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: home) }
    let daemon = Process()
    daemon.executableURL = URL(fileURLWithPath: binary)
    daemon.environment = ["SQLPIER_HOME": home.path, "HOME": home.path, "PATH": "/usr/bin:/bin"]
    daemon.arguments = ["serve"]
    try daemon.run()
    defer {
      if daemon.isRunning { daemon.terminate() }
      daemon.waitUntilExit()
    }
    let pool = DesktopChannelPool(directory: home.path)
    let deadline = Date().addingTimeInterval(5)
    while !files.fileExists(atPath: home.appendingPathComponent("pier.sock").path) {
      guard daemon.isRunning, Date() < deadline else { return XCTFail("Private helper unavailable") }
      Thread.sleep(forTimeInterval: 0.02)
    }
    func request(_ change: Object? = nil) throws -> MCPHTTP {
      let frame = try RPC.frame(change ?? ["op": "ping"])
      let reply = try XCTUnwrap(pool.exchange(frame, progress: nil))
      let data = try XCTUnwrap(try RPC.checkedReply(reply) as? Object)
      return try XCTUnwrap(MCPHTTP(change == nil ? data["mcpHttp"] as? Object : data))
    }
    let initial = try request()
    XCTAssertFalse(initial.enabled)
    let token = UUID().uuidString
    let change = initial.change(token: token)
    XCTAssertFalse(String(describing: change).contains(token))
    let live = try request(change)
    XCTAssertTrue(live.running)
    XCTAssertThrowsError(try MCPHTTPProbe().run(live, token: "invalid", progress: Progress(totalUnitCount: -1))) {
      XCTAssertEqual(($0 as? PierError)?.message, L("mcpHttp.denied"))
    }
    let cancelled = Progress(totalUnitCount: -1)
    cancelled.cancel()
    XCTAssertThrowsError(try MCPHTTPProbe().run(live, token: token, progress: cancelled)) {
      XCTAssertTrue($0 is CancellationError)
    }
    let status = try MCPHTTPProbe().run(live, token: token, progress: Progress(totalUnitCount: -1))
    XCTAssertEqual(status.shared, 0)
    XCTAssertNil(status.components.helper)
    XCTAssertNotNil(status.components.service)
    let end = Date().addingTimeInterval(3)
    while try request().sessions > 0 {
      guard Date() < end else { return XCTFail("Probe session not released") }
      Thread.sleep(forTimeInterval: 0.02)
    }
    XCTAssertFalse(try request(live.change(token: nil)).enabled)
  }
}
