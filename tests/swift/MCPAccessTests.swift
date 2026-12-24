import AppKit
import XCTest

@testable import SQLPier

final class MCPAccessTests: XCTestCase {
  func testQuitDeadlineAlsoFiresDuringModalWait() {
    let wait = QuitWait()
    var expired = 0
    wait.arm(seconds: 0.005) { expired += 10 }
    wait.arm(seconds: 0.02) { expired += 1 }
    let end = Date(timeIntervalSinceNow: 0.5)
    while !wait.finished && Date() < end {
      _ = RunLoop.main.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.025))
    }
    XCTAssertTrue(wait.finished)
    XCTAssertEqual(expired, 1)
    XCTAssertFalse(wait.complete())
    let normal = QuitWait()
    normal.arm(seconds: 0.001) { XCTFail("Deadline fired after reply") }
    XCTAssertTrue(normal.complete())
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    XCTAssertFalse(normal.complete())
  }

  private func row(_ id: String, _ on: Bool = false, version: Int = 0) -> Object {
    [
      "id": id, "mcp": on, "accessRevision": version, "revision": 1,
      "viewRevision": 4, "password": "never-sent", "name": "Same name",
    ]
  }
  func testMixedSelectionOnlyTransmitsChangedIDsAndVersions() throws {
    let selected = [row("a"), row("b", true), row("c")]
    let change = try XCTUnwrap(MCPChange(selected, enable: true))
    let req = change.request
    XCTAssertEqual(req.str("op"), "permissions")
    let targets = try XCTUnwrap(req["targets"] as? [Object])
    XCTAssertEqual(targets.map { $0.str("id") }, ["a", "c"])
    for t in targets {
      XCTAssertEqual(
        Set(t.keys), ["id", "revision", "viewRevision", "accessRevision", "expectedMCP"])
      XCTAssertFalse(t.flag("expectedMCP"))
    }
    XCTAssertNil(MCPChange([row("a"), row("a")], enable: true))
    XCTAssertNil(MCPChange([row("a", true)], enable: true))
    XCTAssertNil(MCPChange([["id": "a", "mcp": true]], enable: false))
    let off = try XCTUnwrap(MCPChange(selected, enable: false))
    XCTAssertEqual(off.request.str("op"), "permissions")
    XCTAssertEqual((off.request["targets"] as? [Object])?.map { $0.str("id") }, ["b"])
    let receipt: [Object] = [["id":"b", "mcp":false, "accessRevision":1]]
    XCTAssertFalse(off.verified(true, [row("b")]))
    XCTAssertFalse(off.verified(receipt, [row("b")]))
    XCTAssertTrue(off.verified(receipt, [row("b",version:1)]))
  }
  func testReceiptsRequireFreshReadbackAndMatchingVersion() throws {
    let change = try XCTUnwrap(MCPChange([row("a"), row("c")], enable: true))
    let receipt: [Object] = ["a", "c"].map { ["id": $0, "mcp": true, "accessRevision": 1] }
    let a = row("a", true, version: 1)
    let c = row("c", true, version: 1)
    XCTAssertTrue(change.verified(receipt, [c, row("d"), a]))
    XCTAssertFalse(change.verified(receipt, [a]))
    XCTAssertFalse(change.verified(receipt, [a, a, c]))
    XCTAssertFalse(change.verified(receipt, [a, row("c", true, version: 3)]))
    XCTAssertFalse(change.verified(receipt, [a, row("c", false, version: 1)]))
    XCTAssertFalse(change.verified([receipt[0], receipt[0]], [a, c]))
    XCTAssertFalse(change.verified(NSNull(), [a, c]))
    var newer = c
    newer["revision"] = 2
    XCTAssertFalse(change.verified(receipt, [a, newer]))
    newer = c
    newer["viewRevision"] = 5
    XCTAssertFalse(change.verified(receipt, [a, newer]))
  }
}
