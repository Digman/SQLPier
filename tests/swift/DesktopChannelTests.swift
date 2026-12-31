import Foundation
import XCTest

@testable import SQLPier

final class DesktopChannelTests: XCTestCase {
  func testReplyPreservesTextAndMetadataTypes() throws {
    let marker = "\u{feff}"
    for name in ["abc", marker + "abc", marker + marker + "abc"] {
      let page: Object = ["columns": [name], "rows": [[name], [NSNull()]] as Cells,
        "transactionActive": false, "binaryCells": [[Int]](), "sqliteTypes": ["t", "n"]]
      let data = try RPC.frame(["ok": true, "data": [page], "seq": 3, "time": 0.125,
        "large": UInt64.max, "negative": -2])
      let reply = try RPC.decodeReply(data)
      let pages = try XCTUnwrap(try RPC.checkedReply(reply) as? [Object])
      let decoded = try XCTUnwrap(pages.first)
      XCTAssertEqual(decoded.columns, [name])
      XCTAssertEqual(decoded.rows.first?.first as? String, name)
      XCTAssertTrue(TypedRows(decoded, lite: true).reliable)
      XCTAssertEqual(CFGetTypeID(try XCTUnwrap(decoded["transactionActive"] as? NSNumber)), CFBooleanGetTypeID())
      XCTAssertEqual(reply.num("seq"), 3)
      XCTAssertEqual(reply.num("negative"), -2)
      XCTAssertEqual(reply["large"] as? UInt64, UInt64.max)
      XCTAssertEqual(reply["time"] as? Double, 0.125)
    }
    XCTAssertThrowsError(try RPC.decodeReply(Data("[1]".utf8)))
    XCTAssertThrowsError(try RPC.decodeReply(Data("{\"data\":\"\u{feff}\"".utf8)))
  }

  func testPrivateChannelReuseCancellationAndRestart() throws {
    guard let binary = ProcessInfo.processInfo.environment["SQLPIER_BIN"],
      FileManager.default.isExecutableFile(atPath: binary)
    else { throw XCTSkip("Set SQLPIER_BIN to the helper built by the batch checks") }
    let home = URL(fileURLWithPath: "/tmp").appendingPathComponent("pier-" + UUID().uuidString)
    let files = FileManager.default
    try files.createDirectory(
      at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: home) }
    let pool = DesktopChannelPool(directory: home.path)
    let ping = try RPC.frame(["op": "ping"])
    XCTAssertNil(try pool.exchange(ping, progress: nil))
    let env = ProcessInfo.processInfo.environment.merging(["SQLPIER_HOME": home.path]) {
      _, value in value
    }
    for _ in 0..<2 {
      let daemon = Process()
      daemon.executableURL = URL(fileURLWithPath: binary)
      daemon.environment = env
      daemon.arguments = ["serve"]
      try daemon.run()
      defer {
        if daemon.isRunning { daemon.terminate() }
        daemon.waitUntilExit()
      }
      let deadline = Date().addingTimeInterval(5)
      while !files.fileExists(atPath: home.appendingPathComponent("pier.sock").path) {
        guard daemon.isRunning, Date() < deadline else { return XCTFail("Private helper unavailable") }
        Thread.sleep(forTimeInterval: 0.02)
      }
      let first = try XCTUnwrap(pool.exchange(ping, progress: nil))
      XCTAssertEqual(first.num("seq"), 1)
      XCTAssertEqual((first["data"] as? Object)?.num("pid"), Int(daemon.processIdentifier))
      let cancelled = Progress(totalUnitCount: 1)
      cancelled.cancel()
      XCTAssertThrowsError(try pool.exchange(ping, progress: cancelled)) {
        XCTAssertTrue($0 is CancellationError)
      }
      let second = try XCTUnwrap(pool.exchange(ping, progress: Progress(totalUnitCount: 1)))
      XCTAssertEqual(second.num("seq"), 2)
      XCTAssertEqual((second["data"] as? Object)?.num("pid"), Int(daemon.processIdentifier))
      var preparations = 0
      func active() throws -> Int {
        let reply = try XCTUnwrap(pool.exchange(ping, progress: nil) { preparations += 1 })
        return reply.num("seq")
      }
      XCTAssertEqual(try active(), 1)
      XCTAssertEqual(try pool.exchange(ping, progress: nil)?.num("seq"), 2)
      XCTAssertEqual(try active(), 3)
      XCTAssertEqual(preparations, 1)
      let key = "\u{feff}abc"
      let query = try RPC.frame(["op": "query", "id": "demo", "sql": "SELECT '\(key)' AS id, 'abc', NULL"])
      let reply = try XCTUnwrap(pool.exchange(query, progress: nil))
      let page = try XCTUnwrap(try RPC.checkedReply(reply) as? Object)
      let row = try XCTUnwrap(page.rows.first)
      XCTAssertEqual(row[0] as? String, key)
      XCTAssertEqual(row[1] as? String, "abc")
      XCTAssertTrue(row[2] is NSNull)
      let stop = Process()
      stop.executableURL = daemon.executableURL
      stop.environment = env
      stop.arguments = ["stop"]
      stop.standardOutput = FileHandle.nullDevice
      try stop.run()
      stop.waitUntilExit()
      XCTAssertEqual(stop.terminationStatus, 0)
      guard stop.terminationStatus == 0 else { return }
      daemon.waitUntilExit()
      XCTAssertEqual(daemon.terminationStatus, 0)
    }
  }
}
