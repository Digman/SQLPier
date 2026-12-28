import Foundation
import XCTest

@testable import SQLPier

final class ConnectionTransferTests: XCTestCase {
  private let entry: Object = [
    "name": "Sales", "id": 154_032_749_646_511, "host": "db.example.invalid", "port": "",
    "user": "reader", "database": "sales", "type": 0, "useSSL": true,
    "sslCACertFileLocationEnabled": true, "sslCACertFileLocation": "/test/a.pem",
    "schemaLoadingMode": 2, "password": "canary-never-export", "mcp": true,
  ]

  func testInstalledFavoritesAndPortableFavorites() throws {
    let group: Object = ["Name": "Work", "Children": [["Name": "QA", "Children": [entry]]]]
    for local in [true, false] {
      let object: Object =
        local ? ["Favorites Root": ["Children": [group]]] : ["SPConnectionFavorites": [group]]
      for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
        let data = try PropertyListSerialization.data(
          fromPropertyList: object, format: format, options: 0)
        let parsed = try ConnectionSource.ace(data, title: "Fixture", local: local)
        let doc = try XCTUnwrap(
          try JSONSerialization.jsonObject(with: Data(parsed.document.utf8)) as? Object)
        let folders = try XCTUnwrap(doc["folders"] as? [Object])
        let rows = try XCTUnwrap(doc["connections"] as? [Object])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].str("folder"), folders[1].str("id"))
        XCTAssertEqual(folders[1].str("parent"), folders[0].str("id"))
        XCTAssertEqual(rows[0].num("port"), 3306)
        XCTAssertEqual(rows[0].str("ca"), "/test/a.pem")
        XCTAssertEqual(rows[0].str("mode"), "Manual")
        XCTAssertTrue(rows[0].flag("tls"))
        XCTAssertFalse(parsed.document.contains("canary"))
        XCTAssertFalse(parsed.document.contains("mcp"))
        XCTAssertNil(rows[0]["id"])
        if local {
          XCTAssertEqual(
            parsed.credentials[0],
            AceCredential(
              service: "Sequel Ace : Sales (154032749646511)",
              account: "reader@db.example.invalid/sales"))
        } else {
          XCTAssertTrue(parsed.credentials.isEmpty)
        }
      }
    }
  }

  func testSkippedFavoritesNeverDowngradeToTCP() throws {
    func copy(_ patch: Object) -> Object { entry.merging(patch) { _, new in new } }
    let entries = [
      copy(["type": 1]), copy(["type": 3]), copy(["type": 4]),
      copy(["sslCertificateFileLocationEnabled": true]), copy(["type": 2, "sshHost": "relay"]),
      copy(["timeZoneMode": 1]), copy(["timeZoneMode": "2"]), copy(["enableClearTextPlugin": 1]),
      copy(["port": "70000"]), copy(["useSSL": "maybe"]), copy(["type": "malformed"]),
      copy(["type": 2, "useSSL": false, "sshHost": "relay", "sshPort": 2200]),
      copy(["type": 2, "useSSL": false, "sshHost": "relay", "sshUser": "ops", "sshPort": "22"]),
    ]
    let data = try PropertyListSerialization.data(
      fromPropertyList: ["SPConnectionFavorites": entries],
      format: .binary, options: 0)
    let result = try ConnectionSource.ace(data, title: "Fixture", local: false)
    XCTAssertEqual(result.skipped.count, entries.count - 1)
    XCTAssertTrue(result.document.contains("ops@relay"))
    XCTAssertTrue(result.credentials.isEmpty)
    XCTAssertThrowsError(try ConnectionSource.ace(Data("not a plist".utf8), title: "", local: true))
  }

  func testFilteredSelectionsDoNotSelectHiddenRows() throws {
    let layout = try FavoriteFolders.decode(
      [
        "folders": ["Work", "EU", "US", "Personal"].map { ["id": $0, "name": $0] },
        "parents": ["EU": "Work", "US": "Work", "a": "EU", "b": "US", "c": "Personal"],
      ], collapsed: [])
    var selected = TransferSelection(
      [
        ["name": "orders", "id": "a", "duplicate": true],
        ["name": "items", "id": "b", "host": "db.example.invalid"],
        ["name": "archive", "id": "c"],
      ], layout: layout, exporting: false)
    XCTAssertEqual(selected.paths, [["Work", "EU"], ["Work", "US"], ["Personal"]])
    XCTAssertEqual(selected.chosen, [1, 2])
    selected.filter("", under: ["Work"])
    XCTAssertEqual(selected.visible, [0, 1])
    selected.invert()
    XCTAssertEqual(selected.chosen, [0, 2])
    selected.filter("DB.EXAMPLE", under: [])
    selected.selectVisible(true)
    XCTAssertEqual(selected.chosen, [0, 1, 2])
    selected.filter("", under: ["Work", "EU"])
    selected.selectVisible(false)
    XCTAssertEqual(selected.chosen, [1, 2])
    selected.filter("missing", under: [])
    selected.invert()
    XCTAssertEqual(selected.chosen, [1, 2])
  }

  func testFolderWireSeparatesPresentation() throws {
    var folders = FavoriteFolders()
    let group = try XCTUnwrap(folders.create("Clients", under: ""))
    XCTAssertTrue(folders.move("sample", into: group))
    folders.collapsed.insert(group)
    XCTAssertNil(folders.wire["collapsed"])
    let result = try FavoriteFolders.decode(folders.wire, collapsed: [group, "removed"])
    XCTAssertEqual(result, folders)
    XCTAssertEqual(result.ancestors("sample"), [group])
    XCTAssertThrowsError(
      try FavoriteFolders.decode(
        ["folders": [["id": "bad"], ["id": "bad"]], "parents": [:]], collapsed: []))
  }
}

extension ConnectionTransferTests {
  private func source(_ rows: [Object], local: Bool) throws -> ConnectionSource {
    let payload: Object =
      local
      ? ["Favorites Root": ["Children": rows]]
      : ["SPConnectionFavorites": rows]
    let data = try PropertyListSerialization.data(
      fromPropertyList: payload, format: .binary, options: 0)
    return try .ace(data, title: "Synthetic", local: local)
  }

  func testOnlyOriginalFavoritesCanProvideKeychainReferences() throws {
    let url = URL(fileURLWithPath: "/fixture/Export.plist")
    XCTAssertThrowsError(try ConnectionSource.load(url, installedAce: true)) {
      XCTAssertEqual($0 as? AceFileError, .wrongFile)
    }
    for (code, expected): (Int32, AceFileError) in [
      (ENOENT, .missing), (ENOTDIR, .missing), (EPERM, .denied), (EACCES, .denied),
      (ELOOP, .wrongFile), (EIO, .unreadable(EIO)),
    ] {
      XCTAssertEqual(AceFileError.openFailure(code), expected)
    }
    let invalid = entry.merging(["timeZoneMode": 1]) { _, new in new }
    let conflict = try source([entry, invalid], local: true)
    XCTAssertEqual(conflict.skipped.count, 1)
    XCTAssertTrue(conflict.credentials.isEmpty)
    let exported = try source([entry], local: false)
    let original = try source([entry], local: true)
    XCTAssertTrue(exported.credentials.isEmpty)
    XCTAssertTrue(exported.matchedCredentials(from: exported).isEmpty)
    let forged = entry.merging(["name": "Other name", "id": -9]) { _, new in new }
    let export = try source([forged], local: false)
    XCTAssertEqual(export.matchedCredentials(from: original), original.credentials)
    XCTAssertTrue(
      try source([entry, forged], local: false).matchedCredentials(from: original).isEmpty)
    XCTAssertTrue(
      try export.matchedCredentials(from: source([entry, forged], local: true)).isEmpty)
    for change: Object in [
      ["host": "other.example.invalid"], ["port": 3308], ["user": "ADMIN"],
      ["database": "different"], ["useSSL": false], ["sslCACertFileLocation": "/other/ca"],
      ["type": 2, "sshHost": "remote", "useSSL": false],
    ] {
      let changed = try source([entry.merging(change) { _, new in new }], local: false)
      XCTAssertTrue(changed.matchedCredentials(from: original).isEmpty)
    }
    let data = try PropertyListSerialization.data(
      fromPropertyList: ["SPConnectionFavorites": [entry]], format: .xml, options: 0)
    XCTAssertThrowsError(try ConnectionSource.ace(data, title: "Synthetic", local: true))
  }

  func testSyncSelectionHonorsFiltersAndNeverInsertsDuplicates() throws {
    var rows: [Object] = ["missing", "missing", "saved", "ambiguous", "shared", "temporary"]
      .enumerated().map { i, status in
        [
          "id": "source-\(i)", "name": "row-\(i)", "duplicate": true, "passwordState": status,
          "targetID": "saved-\(i)", "targetRevision": 0,
        ]
      }
    rows.append(["id": "new", "duplicate": false, "name": "New"])
    var selection = TransferSelection(rows, layout: FavoriteFolders(), exporting: false, ace: true)
    let matches = Dictionary(
      uniqueKeysWithValues: rows.indices.map {
        ($0, AceCredential(service: "fixture", account: String($0)))
      })
    XCTAssertEqual(selection.chosen, [6])
    selection.toggle(0)
    XCTAssertEqual(selection.chosen, [6])
    selection.filter("row-0", under: [])
    selection.setMatches(matches)
    XCTAssertEqual(selection.chosen, [6, 0])
    selection.filter("", under: [])
    selection.selectVisible(true)
    XCTAssertEqual(selection.chosen, [0, 1, 6])
    XCTAssertEqual(selection.syncCount, 2)
    selection.invert()
    XCTAssertTrue(selection.chosen.isEmpty)
    selection.selectVisible(true)
    selection.setMatches([:])
    XCTAssertEqual(selection.chosen, [6])
    XCTAssertEqual(selection.selectableVisible, [6])
  }

  func testUpdatingDuplicateIsExplicitAndNeverReadsCredentials() throws {
    let imported = try source([entry], local: false)
    let matches = imported.matchedCredentials(from: try source([entry], local: true))
    XCTAssertNotNil(matches[0])
    let rows: [Object] = [
      ["id": "a", "duplicate": true, "name": "New", "updateID": "saved", "updateName": "Old",
        "updateViewRevision": 4, "updateFields": ["name"], "passwordState": "missing",
        "updateRevision": 3, "updateAccessRevision": 2, "updateMCP": true,
        "updateReadonly": false, "updateRemember": false,
        "targetID": "saved", "targetRevision": 0],
      ["id": "b", "duplicate": true, "name": "Ambiguous"],
      ["id": "c", "duplicate": false, "name": "New connection"],
    ]
    var choice = TransferSelection(rows, layout: FavoriteFolders(), exporting: false, ace: true,
      allowUpdates: true)
    XCTAssertEqual(choice.editable, [0])
    var local: Object = ["revision": 3, "accessRevision": 2, "readonly": false, "mcp": true, "remember": false]
    XCTAssertTrue(TransferSelection.preserved(local, against: rows[0]))
    local["revision"] = 4
    XCTAssertFalse(TransferSelection.preserved(local, against: rows[0]))
    local["revision"] = 3
    local["mcp"] = false
    XCTAssertFalse(TransferSelection.preserved(local, against: rows[0]))
    choice.setMatches(matches)
    XCTAssertEqual(choice.chosen, [0,2])
    choice.setUpdateMode(true)
    XCTAssertEqual(choice.chosen, [2])
    XCTAssertEqual(choice.syncCount, 0)
    choice.filter("Old", under: [])
    XCTAssertEqual(choice.visible, [0])
    choice.selectVisible(true)
    XCTAssertEqual(choice.updateCount, 1)
    let planned = choice.credentialTargets(matches)
    XCTAssertTrue(planned.lookups.isEmpty)
    XCTAssertEqual(planned.unmatched, 1) // The selected metadata update never reads Keychain.
    let request = try TransferBatch(selection: choice, source: imported, matches: matches, original: nil,
      reload: { _ in XCTFail("Unexpected reload"); return imported },
      read: { _ in XCTFail("Unexpected password lookup"); return nil })
    XCTAssertEqual(request.indices, [2])
    XCTAssertEqual(request.updates.count, 1)
    XCTAssertEqual(request.updates.first?.num("viewRevision"), 4)
    XCTAssertEqual(request.updates.first?.str("id"), "saved")
    XCTAssertTrue(request.sync.isEmpty && request.credentials.isEmpty)
    choice.setUpdateMode(false)
    XCTAssertEqual(choice.chosen, [2])
    XCTAssertFalse(choice.canSelect(1))
    var file = TransferSelection(rows, layout: FavoriteFolders(), exporting: false, allowUpdates: true)
    file.selectVisible(true)
    file.setUpdateMode(true)
    XCTAssertEqual(file.chosen, [2])
    XCTAssertEqual(file.selectableVisible, [0,2])
    file.toggle(0)
    file.setUpdateMode(false)
    XCTAssertEqual(file.chosen, [2])
    XCTAssertTrue(TransferSelection(rows, layout: FavoriteFolders(), exporting: false).editable.isEmpty)
  }

  func testMixedImportSkipsMissingPasswordsAndRevalidatesBeforeReading() throws {
    let rows: [Object] = (0..<4).map { i in
      entry.merging(["id": i + 10, "database": "db\(i)"]) { _, new in new }
    }
    let source = try source(rows, local: false)
    let installed = try self.source(rows.reversed(), local: true)
    let matches = source.matchedCredentials(from: installed)
    XCTAssertEqual(matches.count, 4)
    let preview: [Object] = rows.indices.map { i in
      [
        "id": "source-\(i)", "duplicate": i < 3, "passwordState": i < 3 ? "missing" : "",
        "targetID": "saved-\(i)", "targetRevision": 0,
      ]
    }
    var selected = TransferSelection(
      preview, layout: FavoriteFolders(), exporting: false, ace: true)
    let noAccess = try TransferBatch(
      selection: selected, source: source, matches: [:], original: nil,
      reload: { _ in
        XCTFail("Unexpected file access")
        return installed
      },
      read: { _ in
        XCTFail("Unexpected credential read")
        return nil
      })
    XCTAssertEqual(noAccess.indices, [3])
    XCTAssertTrue(noAccess.sync.isEmpty)
    selected.setMatches(matches)
    let partial = matches.filter { $0.key != 3 }
    let planned = selected.credentialTargets(partial)
    XCTAssertEqual(planned.lookups, [0, 1, 2])
    XCTAssertEqual(planned.unmatched, 1)
    XCTAssertEqual(selected.credentialTargets([:]).unmatched, 0)
    let url = URL(fileURLWithPath: "/fixture/Favorites.plist")
    let known = try TransferBatch(
      selection: selected, source: source, matches: partial, original: url,
      reload: { _ in installed }, read: { _ in "fixture-only" })
    XCTAssertEqual(known.missing, planned.unmatched)
    XCTAssertEqual(known.indices, [3])
    var reads = [AceCredential]()
    let batch = try TransferBatch(
      selection: selected, source: source, matches: matches, original: url,
      reload: { requested in
        XCTAssertEqual(requested, url)
        return installed
      },
      read: { address in
        reads.append(address)
        if address == matches[1] { return nil }
        return address == matches[2] ? "" : "fixture-only"
      })
    XCTAssertEqual(reads, rows.indices.compactMap { matches[$0] })
    XCTAssertEqual(batch.indices, [3])
    XCTAssertEqual(batch.sync.map { $0.str("id") }, ["saved-0"])
    XCTAssertEqual(batch.credentials.map { $0.num("index") }, [0, 3])
    XCTAssertEqual(batch.missing, 2)
    var changed = rows
    changed[3]["id"] = 555
    XCTAssertThrowsError(
      try TransferBatch(
        selection: selected, source: source, matches: matches, original: url,
        reload: { _ in try self.source(changed, local: true) },
        read: { _ in
          XCTFail("Read before validating all selected credentials")
          return nil
        }))
    XCTAssertThrowsError(
      try TransferBatch(
        selection: selected, source: source, matches: matches, original: url,
        reload: { _ in installed }, read: { _ in throw CancellationError() })
    ) {
      XCTAssertTrue($0 is CancellationError)
    }
  }
}
