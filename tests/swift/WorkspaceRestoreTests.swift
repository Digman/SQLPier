import XCTest

@testable import SQLPier

final class WorkspaceRestoreTests: XCTestCase {
  private var original: Object {
    ["id": "one", "name": "Local", "environment": "Local", "host": "db.example",
     "port": 3306, "database": "sales", "user": "staff", "ssh": "jump.example",
     "revision": 3, "viewRevision": 4, "readonly": false]
  }

  private func entry(_ profile: Object, legacy: Bool = false, database: String = "sales")
    throws -> MainWindow.SavedWorkspace
  {
    var file: Object = [
      "profile": profile.str("id"),
      "tabs": [["caption": "Draft", "sql": "SELECT 1", "database": database, "draft": true]]]
    if !legacy {
      let data = try JSONEncoder().encode(WorkspaceBinding(profile))
      file["binding"] = try JSONSerialization.jsonObject(with: data)
    }
    return try JSONDecoder().decode(
      MainWindow.SavedWorkspace.self, from: JSONSerialization.data(withJSONObject: file))
  }

  func testWorkspaceFileBoundariesAndValidation() throws {
    typealias Workspace = MainWindow.SavedWorkspace
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let saved = try entry(original)
    var bytes = try JSONEncoder().encode([saved])
    bytes.append(Data(repeating: 0x20, count: (16 << 20) - bytes.count))
    try bytes.write(to: file, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: file) }
    XCTAssertEqual(try Workspace.read(file).first?.tabs.first?.sql, "SELECT 1")
    bytes.append(0x20)
    try bytes.write(to: file)
    XCTAssertThrowsError(try Workspace.read(file)) {
      XCTAssertEqual($0.localizedDescription, L("menu.sessionSize"))
    }
    XCTAssertThrowsError(try Workspace.read(file.deletingLastPathComponent()))
    XCTAssertThrowsError(try Workspace.validate([]))
    XCTAssertNoThrow(try Workspace.validate(Array(repeating: saved, count: 32)))
    XCTAssertThrowsError(try Workspace.validate(Array(repeating: saved, count: 33))) {
      XCTAssertEqual($0.localizedDescription, L("menu.sessionCount"))
    }
    var workspace: Object = ["profile": "one"]
    let tab = ["caption": "Tab", "sql": "SELECT 1", "database": "sales"]
    for count in [0, 64, 65] {
      workspace["tabs"] = Array(repeating: tab, count: count)
      try JSONSerialization.data(withJSONObject: [workspace]).write(to: file)
      if count == 64 { XCTAssertEqual(try Workspace.read(file)[0].tabs.count, count) }
      else { XCTAssertThrowsError(try Workspace.read(file)) }
    }
  }

  func testSameDestinationSurvivesCosmeticAndCredentialChanges() throws {
    var edited = original
    edited["name"] = "Renamed"
    edited["mode"] = "Manual"
    edited["revision"] = 8
    edited["tls"] = true
    edited["remember"] = false
    let saved = try entry(original)
    let plan = WorkspaceRestore([saved], profiles: [edited])
    XCTAssertNil(plan.choices.first?.change)
    XCTAssertEqual(try plan.destinations([0], current: [edited])[0].str("name"), "Renamed")
    let archive = try JSONEncoder().encode(saved)
    for field in ["db.example", "jump.example", "staff", "3306"] {
      XCTAssertFalse(String(decoding: archive, as: UTF8.self).contains(field))
    }
  }

  func testHostPortUserSSHAndDefaultDatabaseAreBoundEvenWithSameProfileID() throws {
    let saved = try entry(original)
    for key in ["host", "port", "user", "ssh", "database"] {
      var edited = original
      edited[key] = key == "port" ? 3307 : "other" as Any
      edited["databases"] = ["other", "sales"]
      let plan = WorkspaceRestore([saved], profiles: [edited])
      XCTAssertEqual(plan.choices[0].change, .target, key)
      XCTAssertNotEqual(WorkspaceBinding(original).target, WorkspaceBinding(edited).target)
    }
    var prod = original
    prod["environment"] = "Production"
    prod["readonly"] = true
    XCTAssertEqual(WorkspaceRestore([saved], profiles: [prod]).choices[0].change, .environment)
    XCTAssertEqual(WorkspaceBinding(original).target, WorkspaceBinding(prod).target)
  }

  func testExecutionHandleIsNotTheSavedIDOrDestination() throws {
    var live = original
    live["workspaceID"] = "workspace:" + UUID().uuidString
    XCTAssertNotEqual(live.executionID, original.str("id"))
    XCTAssertEqual(original.executionID, original.str("id"))
    XCTAssertEqual(WorkspaceBinding(live), WorkspaceBinding(original))
    let saved = try entry(live)
    XCTAssertEqual(saved.profile, original.str("id"))
    XCTAssertFalse(String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("workspace:"))
    XCTAssertEqual(WorkspaceRestore([saved], profiles: [original]).choices[0].initial, 0)
  }

  func testLegacyAndMissingProfilesRequireReviewAndNeverPickFirstAutomatically() throws {
    let legacy = try entry(original, legacy: true)
    XCTAssertEqual(WorkspaceRestore([legacy], profiles: [original]).choices[0].change, .legacy)
    var replacement = original
    replacement["id"] = "two"
    let saved = try entry(original)
    let plan = WorkspaceRestore([saved], profiles: [replacement])
    XCTAssertEqual(plan.choices[0].change, .missing)
    XCTAssertNil(plan.choices[0].initial)
    XCTAssertThrowsError(try plan.destinations([-1], current: [replacement]))
    XCTAssertEqual(try plan.destinations([0], current: [replacement])[0].str("id"), "two")
    var locked = original
    locked["locked"] = true
    let lockedPlan = WorkspaceRestore([saved], profiles: [locked, replacement])
    XCTAssertEqual(lockedPlan.choices[0].change, .locked)
    XCTAssertNil(lockedPlan.choices[0].initial)
    XCTAssertEqual(lockedPlan.choices[0].candidates.map { $0.str("id") }, ["two"])
    let blocked = WorkspaceRestore([try entry(original, database: "other")], profiles: [original])
    XCTAssertEqual(blocked.choices[0].change, .incompatible)
    XCTAssertTrue(blocked.choices[0].candidates.isEmpty)
  }

  func testSQLiteAndDemoDoNotRedirectToOtherEnginesOrExposeLocalPaths() throws {
    let file: Object = ["id": "file", "sqlite": "/private/example/old.sqlite", "environment": "Local"]
    let saved = try entry(file, database: "main")
    let data = try JSONEncoder().encode(saved)
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("old.sqlite"))
    var changed = file
    changed["sqlite"] = "/private/example/new.sqlite"
    let plan = WorkspaceRestore([saved], profiles: [changed, ["id": "demo"], ["id": "mysql"]])
    XCTAssertEqual(plan.choices[0].change, .target)
    XCTAssertEqual(plan.choices[0].candidates.count, 1)
    XCTAssertThrowsError(try plan.destinations([0], current: [file]))
  }

  func testRecheckBeforeOpeningAllWorkspaces() throws {
    var second = original
    second["id"] = "two"
    let plan = WorkspaceRestore([try entry(original), try entry(second)], profiles: [original, second])
    XCTAssertThrowsError(try plan.destinations([0, 0], current: [original]))
    for (key, value) in [
      "locked": true, "readonly": true, "environment": "Staging", "host": "other",
      "revision": 4, "databases": ["elsewhere"],
    ] as Object {
      var different = second
      different[key] = value
      XCTAssertThrowsError(try plan.destinations([0, 0], current: [original, different]), key)
    }
    second["name"] = "A newer label"
    XCTAssertEqual(try plan.destinations([0, 0], current: [original, second]).count, 2)
  }
}
