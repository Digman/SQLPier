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
      "mcpScope": on ? "read" : "off", "mcpWriteDatabases": [String](),
    ]
  }
  func testExtraAccessIsVisibleAndMissingSupportNeverEnablesEdits() throws {
    let pane = MCPAccess()
    var profile = row("a", true)
    pane.sender = { request, reply in
      XCTAssertEqual(request.str("op"), "list")
      reply(.success([profile]))
    }
    pane.load(scoped: true, connectionWrites: true)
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
    XCTAssertNil(MCPOperations.current(p))
    p["mcpOperations"] = ["processList": false, "killQuery": false, "exportResults": false]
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
    XCTAssertEqual(req.str("op"), "permissionsScoped")
    let targets = try XCTUnwrap(req["targets"] as? [Object])
    XCTAssertEqual(targets.map { $0.str("id") }, ["a", "c"])
    for t in targets {
      XCTAssertEqual(
        Set(t.keys), ["id", "revision", "viewRevision", "accessRevision", "expectedMCP", "expectedScope",
                      "writeDatabases", "expectedWriteDatabases"])
      XCTAssertFalse(t.flag("expectedMCP"))
    }
    XCTAssertNil(MCPChange([row("a"), row("a")], level: .read))
    XCTAssertNil(MCPChange([row("a", true)], level: .read))
    XCTAssertNil(MCPChange([["id": "a", "mcp": true]], level: .off))
    let off = try XCTUnwrap(MCPChange(selected, level: .off))
    XCTAssertEqual(off.request.str("op"), "permissionsScoped")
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

  func testWriteScopeIsExactAndNeedsConfirmationOnlyWhenExpanded() throws {
    let before = row("a", true)
    let write = try XCTUnwrap(MCPChange(writes: [.init(profile: before, databases: ["db", "db2"])]))
    XCTAssertTrue(write.expandsWrite)
    XCTAssertTrue(write.request.flag("confirmWrite"))
    XCTAssertEqual(write.request.str("scope"), "read")
    var now = row("a", true, version: 1)
    XCTAssertFalse(write.verified([now], [now]))
    now["mcpWriteDatabases"] = ["db", "db2"]
    XCTAssertTrue(write.verified([now], [now]))
    XCTAssertNil(MCPChange(writes: [.init(profile: now, databases: ["db", "db2"])]))
    let reduced = try XCTUnwrap(MCPChange(writes: [.init(profile: now, databases: ["db"])]))
    XCTAssertNil(reduced.request["confirmWrite"])
    let changed = try XCTUnwrap(MCPChange(writes: [.init(profile: now, databases: ["DB"])]))
    XCTAssertTrue(changed.expandsWrite)
    XCTAssertTrue(try XCTUnwrap(MCPChange([now], level: .read)).removesWriteOnly)
    // Elevating another connection to read access needs the full grant warning.
    for scope in [MCPLevel.off, .schema, .sample] {
      var other = row("b", scope != .off)
      other["mcpScope"] = scope.rawValue
      let mixed = try XCTUnwrap(MCPChange([now, other], level: .read))
      XCTAssertFalse(mixed.removesWriteOnly)
      XCTAssertEqual(mixed.targets.count, 2)
    }
    XCTAssertNil(MCPChange(writes: [before,now].map { .init(profile: $0, databases: ["db"]) }))
    XCTAssertNil(MCPChange(writes: [.init(profile: row("demo"), databases: ["main"])]))
    now["readonly"] = true
    XCTAssertNil(MCPChange(writes: [.init(profile: now, databases: ["db"])]))
    XCTAssertNotNil(MCPChange([now], level: .off))
  }

  func testConnectionWritesDoNotRequireDatabaseDiscoveryOrExpandOldGrants() throws {
    let blank = row("a", true)
    var limited = row("b", true), existing = row("c", true)
    limited["mcpWriteDatabases"] = ["*"]
    existing["mcpScope"] = "writeAll"
    XCTAssertEqual(MCPLevel.current(blank), .read)
    XCTAssertEqual(MCPLevel.current(limited), .write)
    XCTAssertEqual(MCPLevel.current(existing), .writeAll)
    let change = try XCTUnwrap(MCPChange([blank, limited, existing], level: .writeAll))
    XCTAssertTrue(change.expandsWrite)
    let args = change.request
    XCTAssertEqual(args.str("scope"), "writeAll")
    XCTAssertEqual(args.strictFlag("confirmWrite"), true)
    let targets = try XCTUnwrap(args["targets"] as? [Object])
    XCTAssertEqual(targets.map { $0.str("id") }, ["a", "b"])
    XCTAssertTrue(targets.allSatisfy { $0["writeDatabases"] as? [String] == [] })
    XCTAssertEqual(targets[1]["expectedWriteDatabases"] as? [String], ["*"])
    var receipt = ["a", "b"].map { row($0, true, version: 1) }
    XCTAssertFalse(change.verified(receipt, receipt))
    for i in receipt.indices { receipt[i]["mcpScope"] = "writeAll" }
    XCTAssertTrue(change.verified(receipt, receipt))
    var malformed = existing
    malformed["mcpWriteDatabases"] = ["orders"]
    XCTAssertNil(MCPLevel.current(malformed))
    var readonly = blank
    readonly["readonly"] = true
    XCTAssertNil(MCPChange([readonly], level: .writeAll))
    XCTAssertNil(MCPChange([row("demo")], level: .writeAll))
    XCTAssertNil(MCPChange([existing], level: .writeAll))
    XCTAssertNil(MCPChange([blank], level: .writeAll, scoped: false))
  }

  func testNarrowingConnectionGrantPreservesUntouchedConnections() throws {
    var all = row("a", true)
    all["mcpScope"] = "writeAll"
    all["databases"] = ["orders", "archive"]
    var other = all
    other["id"] = "b"
    let picker = MCPWriteSelection([all, other])
    XCTAssertNil(picker.change)
    picker.toggle(1)
    let narrow = try XCTUnwrap(picker.change)
    XCTAssertFalse(narrow.expandsWrite)
    XCTAssertNil(narrow.request["confirmWrite"])
    XCTAssertEqual(narrow.targets.map { $0.databases }, [["orders"]])
    let items = try XCTUnwrap(narrow.request["targets"] as? [Object])
    XCTAssertEqual(items.first?.str("expectedScope"), "writeAll")
    XCTAssertTrue(try XCTUnwrap(MCPChange([all], level: .read)).removesWriteOnly)
    XCTAssertNil(try XCTUnwrap(MCPChange([all], level: .off)).request["confirmWrite"])
    picker.toggle(1)
    XCTAssertNil(picker.change)
  }

  func testWritePickerStartsUncheckedAndComparesUTF8Bytes() {
    var p = row("a")
    p["database"] = "é"
    p["databases"] = ["é", "e\u{301}"]
    let picker = MCPWriteSelection([p])
    XCTAssertNil(picker.change)
    picker.toggle(1)
    picker.toggle(2)
    XCTAssertEqual(picker.change?.targets.first?.databases.count, 2)
    picker.toggle(1)
    XCTAssertEqual(picker.change?.targets.first?.databases.map { Data($0.utf8) }, [Data("e\u{301}".utf8)])
    XCTAssertNil(MCPChange(writes: [.init(profile: p, databases: [" "])]))
    XCTAssertNil(MCPChange(writes: [.init(profile: p, databases: ["name\nother"])]))
    p["sqlite"] = "fixture.db"
    XCTAssertNil(MCPChange(writes: [.init(profile: p, databases: ["other"])]))
    XCTAssertNotNil(MCPChange(writes: [.init(profile: p, databases: ["main"])]))
  }

  func testBatchWritesBindEachDatabaseToItsOwnConnectionAndReceipt() throws {
    var first = row("a", true)
    first["mcpWriteDatabases"] = ["orders", "archive"]
    var second = row("b", true)
    second["mcpScope"] = "sample"
    let selection: [MCPChange.Target] = [
      .init(profile: first, databases: ["archive"]),
      .init(profile: second, databases: ["orders"]),
      .init(profile: row("off"), databases: []),
      .init(profile: row("unchanged", true), databases: []),
    ]
    let change = try XCTUnwrap(MCPChange(writes: selection))
    XCTAssertFalse(change.removesWriteOnly)
    XCTAssertTrue(change.expandsWrite)
    XCTAssertTrue(change.request.flag("confirmWrite"))
    let sent = try XCTUnwrap(change.request["targets"] as? [Object])
    XCTAssertEqual(sent.map { $0.str("id") }, ["a", "b"])
    XCTAssertEqual(sent[0]["writeDatabases"] as? [String], ["archive"])
    XCTAssertEqual(sent[0]["expectedWriteDatabases"] as? [String], ["orders", "archive"])
    XCTAssertEqual(sent[1]["writeDatabases"] as? [String], ["orders"])
    XCTAssertEqual(sent[1].str("expectedScope"), "sample")
    var a = row("a", true, version: 1), b = row("b", true, version: 1)
    a["mcpWriteDatabases"] = ["archive"]
    b["mcpWriteDatabases"] = ["orders"]
    let receipt = [a, b]
    XCTAssertTrue(change.verified(receipt, [b, a]))
    b["mcpWriteDatabases"] = ["archive"]
    XCTAssertFalse(change.verified([a, b], receipt))
    XCTAssertFalse(change.verified(receipt, [a, b]))
    XCTAssertNil(MCPChange(writes: selection + [.init(profile: row("demo"), databases: ["main"])]))
    XCTAssertNil(MCPChange(writes: selection + [.init(profile: row("c"), databases: ["x", "x"])]))
    XCTAssertNil(MCPChange(writes: selection + [selection[1]]))
    XCTAssertNil(MCPChange([first, second], level: .write))
  }

  func testBatchPickerOnlyChangesMatchingDatabasesAndPreservesSkippedProfiles() throws {
    var first = row("a", true), second = row("b"), readOnly = row("c")
    first["databases"] = ["orders", "archive"]
    first["mcpWriteDatabases"] = ["archive"]
    second["database"] = "orders"
    readOnly["readonly"] = true
    readOnly["database"] = "orders"
    let picker = MCPWriteSelection([first, second, readOnly, row("demo")])
    XCTAssertNil(picker.change)
    picker.search.stringValue = "orders"
    picker.filter()
    XCTAssertEqual(picker.table.numberOfRows, 4)
    picker.toggle(0)
    let one = try XCTUnwrap(picker.change)
    XCTAssertEqual(one.targets.count, 1)
    XCTAssertEqual(one.targets.first?.profile.str("id"), "a")
    XCTAssertEqual(one.targets.first?.databases, ["archive", "orders"])
    picker.select.performClick(nil)
    XCTAssertEqual(picker.change?.targets.map { $0.databases }, [["archive", "orders"], ["orders"]])
    picker.select.performClick(nil)
    XCTAssertNil(picker.change)
    picker.search.stringValue = "missing"
    picker.filter()
    XCTAssertFalse(picker.select.isEnabled)
    picker.search.stringValue = ""
    picker.filter()
    picker.toggle(1)
    XCTAssertTrue(try XCTUnwrap(picker.change).removesWriteOnly)
    XCTAssertFalse(try XCTUnwrap(picker.change).expandsWrite)
  }

  func testUnrepresentablePriorGrantIsPreservedWhenAnotherConnectionChanges() throws {
    var legacy = row("legacy", true), other = row("new")
    legacy["mcpWriteDatabases"] = ["before\u{200b}after", "orders"]
    legacy["database"] = "orders"
    other["database"] = "orders"
    let profiles = [legacy, other, row("demo")]
    XCTAssertEqual(profiles.filter(MCPWriteSelection.canEdit).map { $0.str("id") }, ["new"])
    XCTAssertNil(MCPChange(writes: [.init(profile: legacy, databases: ["orders"])]))
    XCTAssertTrue(try XCTUnwrap(MCPChange([legacy], level: .read)).removesWriteOnly)
    let picker = MCPWriteSelection(profiles)
    XCTAssertNil(picker.change)
    picker.select.performClick(nil)
    let change = try XCTUnwrap(picker.change)
    XCTAssertEqual(change.targets.map { $0.profile.str("id") }, ["new"])
    XCTAssertEqual(change.targets.first?.databases, ["orders"])
    XCTAssertTrue(change.expandsWrite)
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
    pane.load(scoped: true, connectionWrites: true)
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
    let change = try XCTUnwrap(MCPChange(pane.selected, level: .writeAll))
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

  func testBatchOf94ConnectionsFiltersByDatabaseWithoutGrantingSiblingNames() throws {
    let profiles = (0..<94).map { i -> Object in
      var p = row("profile-\(i)")
      p["name"] = "Server \(i)"
      p["database"] = "orders"
      p["databases"] = ["orders", "archive_\(i)"]
      p["readonly"] = i == 0
      return p
    }
    let picker = MCPWriteSelection(profiles)
    picker.search.stringValue = "orders"
    picker.filter()
    picker.select.performClick(nil)
    let change = try XCTUnwrap(picker.change)
    XCTAssertEqual(change.targets.count, 93)
    XCTAssertTrue(change.targets.allSatisfy { $0.databases == ["orders"] })
    picker.search.stringValue = "Server 93"
    picker.filter()
    XCTAssertEqual(picker.table.numberOfRows, 3)
    picker.toggle(2)
    let updated = try XCTUnwrap(picker.change)
    XCTAssertEqual(updated.targets.last?.databases, ["orders", "archive_93"])
    XCTAssertTrue(updated.targets.dropLast().allSatisfy { $0.databases == ["orders"] })
    picker.search.stringValue = ""
    picker.filter()
    XCTAssertEqual(picker.table.numberOfRows, 280)
    XCTAssertEqual(picker.select.state, .mixed)
    picker.select.performClick(nil)
    XCTAssertTrue(try XCTUnwrap(picker.change).targets.allSatisfy { $0.databases.count == 2 })
    picker.select.performClick(nil)
    XCTAssertNil(picker.change)
  }

  func testClearingOnlyExistingGrantsCannotPromoteOtherProfiles() throws {
    var existing = row("a", true), lite = row("b"), schema = row("c", true)
    existing["mcpWriteDatabases"] = ["archive"]
    lite["sqlite"] = "fixture.db"
    schema["mcpScope"] = "schema"
    let selection: [MCPChange.Target] = [
      .init(profile: existing, databases: []),
      .init(profile: lite, databases: []),
      .init(profile: schema, databases: []),
    ]
    let revoke = try XCTUnwrap(MCPChange(writes: selection))
    XCTAssertEqual(revoke.targets.count, 1)
    XCTAssertTrue(revoke.removesWriteOnly)
    XCTAssertNil(revoke.request["confirmWrite"])
    let both = try XCTUnwrap(MCPChange(writes: [selection[0], .init(profile: lite, databases: ["main"])]))
    XCTAssertTrue(both.expandsWrite)
    XCTAssertFalse(both.removesWriteOnly)
    XCTAssertEqual(both.targets.map { $0.databases }, [[], ["main"]])
  }

  func testOldServicePermitsRevocationOnly() throws {
    var p = row("a", true)
    p.removeValue(forKey: "mcpScope")
    p.removeValue(forKey: "mcpWriteDatabases")
    XCTAssertNil(MCPChange([p], level: .sample, scoped: false))
    let off = try XCTUnwrap(MCPChange([p], level: .off, scoped: false))
    XCTAssertEqual(off.request.str("op"), "permissions")
    XCTAssertEqual(off.request.strictFlag("enabled"), false)
  }
}
