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
      "viewRevision": 4, "password": "never-sent", "name": "Same name", "readonly": false,
      "mcpScope": on ? "read" : "off",
      "mcpOperations": ["processList": false, "killQuery": false, "exportResults": false],
    ]
  }
  func testExtraAccessIsVisibleAndMissingSupportNeverEnablesEdits() throws {
    let pane = MCPAccess()
    var profile = row("a", true)
    profile.removeValue(forKey: "mcpOperations")
    pane.sender = { request, reply in
      XCTAssertEqual(request.str("op"), "list")
      reply(.success([profile]))
    }
    pane.load()
    pane.toggle(0)
    XCTAssertFalse(pane.operations.isEnabled)
    XCTAssertEqual(pane.operations.toolTip, L("access.operationsUnavailable"))
    profile["mcpOperations"] = ["processList": true, "killQuery": true, "exportResults": false]
    pane.load()
    pane.toggle(0)
    XCTAssertTrue(pane.operations.isEnabled && pane.operations.selected)
    XCTAssertTrue(pane.operations.toolTip?.contains(L("access.killQuery")) == true)
    let cell = try XCTUnwrap(pane.tableView(pane.list, viewFor: pane.list.tableColumns[3], row: 0) as? NSTableCellView)
    XCTAssertEqual(cell.textField?.stringValue, MCPLevel.read.title + " +2")
    XCTAssertTrue(cell.toolTip?.contains(L("access.processList")) == true)
    XCTAssertEqual(MCPLevel.read.status(locked: true, extraCount: 2), MCPLevel.read.title + " +2 · " + L("access.lockedOn"))
  }

  func testExtraAccessChecksScopeAndBindsBothReceipts() throws {
    var p = row("a", true)
    let old = try XCTUnwrap(MCPOperations.current(p))
    XCTAssertNil(old.request(p))
    var next = old
    next.killQuery = true
    XCTAssertNil(next.request(p))
    next.processList = true
    let request = try XCTUnwrap(next.request(p))
    XCTAssertEqual(request.strictFlag("confirm"), true)
    XCTAssertNil(request["password"])
    var now = p
    now["mcpOperations"] = next.fields
    now["accessRevision"] = 1
    XCTAssertTrue(next.verified(p, now, [now]))
    XCTAssertFalse(next.verified(p, p, [now]))
    XCTAssertFalse(next.verified(p, now, [p]))
    XCTAssertEqual(old.request(now)?.strictFlag("confirm"), false)
    let revoke = try XCTUnwrap(MCPChange([now], level: .off))
    var off = row("a", false, version: 2)
    off["mcpOperations"] = next.fields
    XCTAssertFalse(revoke.verified([off], [off]))
    off["mcpOperations"] = old.fields
    XCTAssertTrue(revoke.verified([off], [off]))
    p["readonly"] = true
    XCTAssertNil(next.request(p))
    p["sqlite"] = "fixture"
    next.killQuery = false
    XCTAssertNil(next.request(p))
    next.processList = false
    next.exportResults = true
    XCTAssertNotNil(next.request(p))
    p["mcpScope"] = "schema"
    XCTAssertNil(next.request(p))
    XCTAssertNil(MCPOperations(value: ["processList": false, "killQuery": true, "exportResults": false]))
  }

  func testMixedSelectionOnlyTransmitsChangedIDsAndVersions() throws {
    let selected = [row("a"), row("b", true), row("c")]
    let change = try XCTUnwrap(MCPChange(selected, level: .read))
    let req = change.request
    XCTAssertEqual(req.str("op"), "permissions")
    let targets = try XCTUnwrap(req["targets"] as? [Object])
    XCTAssertEqual(targets.map { $0.str("id") }, ["a", "c"])
    for t in targets {
      XCTAssertEqual(
        Set(t.keys), ["id", "revision", "viewRevision", "accessRevision", "expectedScope"])
      XCTAssertEqual(t.str("expectedScope"), "off")
    }
    XCTAssertNil(MCPChange([row("a"), row("a")], level: .read))
    XCTAssertNil(MCPChange([row("a", true)], level: .read))
    XCTAssertNil(MCPChange([["id": "a", "mcp": true]], level: .off))
    let off = try XCTUnwrap(MCPChange(selected, level: .off))
    XCTAssertEqual(off.request.str("op"), "permissions")
    XCTAssertEqual((off.request["targets"] as? [Object])?.map { $0.str("id") }, ["b"])
    let receipt: [Object] = [row("b",version:1)]
    XCTAssertFalse(off.verified(true, [row("b")]))
    XCTAssertFalse(off.verified(receipt, [row("b")]))
    XCTAssertTrue(off.verified(receipt, [row("b",version:1)]))
  }
  func testReceiptsRequireFreshReadbackAndMatchingVersion() throws {
    let change = try XCTUnwrap(MCPChange([row("a"), row("c")], level: .read))
    let receipt: [Object] = ["a", "c"].map { row($0, true, version: 1) }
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

  func testBooleanOrFractionalRevisionCannotConfirmAGrant() throws {
    let change = try XCTUnwrap(MCPChange([row("a")], level: .read))
    let saved = row("a", true, version: 1)
    for value in [NSNumber(value: true), NSNumber(value: 1.0)] {
      var bad = saved
      bad["accessRevision"] = value
      XCTAssertNil(MCPChange([bad], level: .off))
      XCTAssertFalse(change.verified([bad], [saved]))
      XCTAssertFalse(change.verified([saved], [bad]))
    }
  }

  func testReviewSeparatesReductionsRevocationsAndMixedGrants() throws {
    let ordered: [MCPLevel] = [.off, .schema, .sample, .read, .write]
    for (index, from) in ordered.enumerated() {
      var source = row("a", from != .off)
      source["mcpScope"] = from.rawValue
      for (target, level) in ordered.enumerated() where index != target {
        let change = try XCTUnwrap(MCPChange([source], level: level))
        XCTAssertEqual(change.reducesOnly, target > 0 && target < index)
        XCTAssertEqual(change.reviewBody.contains(L("access.interrupt")), target > 0 && index > 0)
        XCTAssertEqual(change.reviewBody.contains(L("access.revokeBody")), level == .off)
        XCTAssertEqual(change.request.flag("confirmWrite"), level == .write)
      }
    }
    var writing = row("b", true)
    writing["mcpScope"] = "write"
    writing["mcpOperations"] = ["processList": true, "killQuery": false, "exportResults": false]
    let mixed = try XCTUnwrap(MCPChange([writing, row("c"), row("d", true)], level: .read))
    XCTAssertFalse(mixed.reducesOnly)
    XCTAssertTrue(mixed.reviewBody.contains(L("access.readHelp")))
    XCTAssertTrue(mixed.reviewBody.contains(L("access.resetOperations")))
    XCTAssertEqual(mixed.targets.count, 2)
  }

  func testOneConnectionWriteGrantHasOneExplicitConfirmationAndNoDatabaseList() throws {
    let first = row("a"), second = row("b", true)
    var existing = row("c", true)
    existing["mcpScope"] = "write"
    let write = try XCTUnwrap(MCPChange([first, second, existing], level: .write))
    XCTAssertEqual(write.targets.map { $0.str("id") }, ["a", "b"])
    XCTAssertEqual(write.request.strictFlag("confirmWrite"), true)
    XCTAssertEqual(write.request.str("scope"), "write")
    let targets = try XCTUnwrap(write.request["targets"] as? [Object])
    XCTAssertEqual(targets.map { $0.str("expectedScope") }, ["off", "read"])
    XCTAssertFalse(targets.contains { $0["password"] != nil || $0["writeDatabases"] != nil })
    var saved = [row("a", true, version: 1), row("b", true, version: 1)]
    for i in saved.indices { saved[i]["mcpScope"] = "write" }
    XCTAssertTrue(write.verified(saved, saved + [existing]))
    var wrong = saved
    wrong[1]["mcpScope"] = "read"
    XCTAssertFalse(write.verified(saved, wrong))
    XCTAssertFalse(write.verified(wrong, saved))
    let downgrade = try XCTUnwrap(MCPChange([existing], level: .read))
    XCTAssertNil(downgrade.request["confirmWrite"])
    XCTAssertNil(MCPChange([existing], level: .write))
    XCTAssertNil(MCPChange([row("demo")], level: .write))
    var readonly = second
    readonly["readonly"] = true
    XCTAssertNil(MCPChange([first, readonly], level: .write))
    var invalid = first
    invalid["mcpScope"] = "writeAll"
    XCTAssertNil(MCPLevel.current(invalid))
    XCTAssertNil(MCPChange([invalid], level: .read))
  }

  func testEnvironmentFilterUsesProfileValuesAndOnlyTargetsVisibleConnections() throws {
    let rows = (0..<94).map { i -> Object in
      var p = row("connection-\(i)", i.isMultiple(of: 2))
      p["environment"] = environmentNames[i % environmentNames.count]
      p["name"] = profileLabel("Development")
      p["host"] = i.isMultiple(of: 3) ? "east.example" : "west.example"
      p["locked"] = i.isMultiple(of: 4)
      return p
    }
    let pane = MCPAccess()
    var calls = [String]()
    pane.sender = { request, reply in
      calls.append(request.str("op"))
      reply(.success(rows))
    }
    pane.load()
    func toggle(_ name: String) throws {
      let i = try XCTUnwrap(environmentNames.firstIndex(of: name))
      pane.environmentOptions[i].performClick(nil)
    }
    XCTAssertEqual(pane.visible.count, 94)
    pane.toggleAll()
    try toggle("Development")
    XCTAssertTrue(pane.selected.isEmpty)
    XCTAssertEqual(pane.visible.count, 19)
    XCTAssertTrue(pane.visible.allSatisfy { $0.str("environment") == "Development" })
    try toggle("Testing")
    pane.toggleAll()
    let ids = rows.filter { ["Development", "Testing"].contains($0.str("environment")) }.map { $0.str("id") }
    let change = try XCTUnwrap(MCPChange(pane.selected, level: .write))
    let targets = try XCTUnwrap(change.request["targets"] as? [Object])
    XCTAssertEqual(targets.map { $0.str("id") }, ids)
    XCTAssertEqual(change.request.strictFlag("confirmWrite"), true)
    pane.filter.selectItem(at: 3)
    pane.filterChanged()
    XCTAssertTrue(pane.selected.isEmpty)
    pane.toggleAll()
    pane.search.stringValue = "east"
    pane.filterChanged()
    XCTAssertTrue(pane.selected.isEmpty)
    XCTAssertEqual(pane.visible.map { $0.str("id") },
      ["connection-12", "connection-36", "connection-72"])
    pane.toggleAll()
    pane.allEnvironments.performClick(nil)
    XCTAssertTrue(pane.selected.isEmpty)
    XCTAssertEqual(pane.visible.count, 8)
    XCTAssertEqual(pane.filter.indexOfSelectedItem, 3)
    XCTAssertEqual(pane.search.stringValue, "east")
    try toggle("Testing")
    pane.toggleAll()
    pane.search.stringValue = "no-match"
    pane.filterChanged()
    XCTAssertTrue(pane.visible.isEmpty && pane.selected.isEmpty)
    XCTAssertFalse(pane.select.isEnabled || pane.grant.isEnabled || pane.revoke.isEnabled)
    pane.search.stringValue = "east"
    pane.filterChanged()
    XCTAssertEqual(pane.visible.count, 2)
    try toggle("Testing")
    XCTAssertEqual(pane.allEnvironments.state, .on)
    XCTAssertEqual(pane.visible.count, 8)
    XCTAssertEqual(calls, ["list"])
  }
}
