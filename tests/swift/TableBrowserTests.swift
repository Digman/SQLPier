import Foundation
import XCTest

@testable import SQLPier

final class TableBrowserTests: XCTestCase {
  private func request(table: String = "a`b", view: Bool = false, start: Int = 0, size: Int = 100)
    -> TablePreviewRequest
  {
    .init(
      shape: TableShape(database: "main", table: table, lite: true, view: view), revision: 5,
      refresh: 12, offset: start, limit: size)
  }

  func testLookaheadNeverBecomesADisplayedRow() throws {
    for size in TablePreviewRequest.sizes {
      let source = request(start: size * 2, size: size)
      XCTAssertEqual(source.sql, "SELECT * FROM `main`.`a``b` LIMIT \(size+1) OFFSET \(size*2)")
      let rows = (0...size).map { [String($0)] }
      let result = try source.page(["columns": ["id"], "rows": rows])
      XCTAssertEqual(result.rows.count, size)
      XCTAssertTrue(result.more)
      XCTAssertEqual(result.rows.last?.first as? String, String(size - 1))
      let last = try source.page(["columns": ["id"], "rows": Array(rows.dropLast())])
      XCTAssertFalse(last.more)
      XCTAssertEqual(last.rows.count, size)
      let empty = try source.page(["columns": ["id"], "rows": Cells()])
      XCTAssertTrue(empty.rows.isEmpty)
      XCTAssertFalse(empty.more)
    }
  }

  func testDatabaseProjectionKeepsSmallFieldsAndLoadsOnlyOneOriginalKey() throws {
    let fields: Cells = [["id", "int", "NO", "PRI", NSNull(), ""], ["n`ote", "longtext", "YES", "", NSNull(), ""],
      ["b", "longblob", "YES", "", NSNull(), ""], ["x", "varchar(50)", "YES", "", NSNull(), ""]]
    let shape = TableShape(database: "shop", table: "a`b", lite: false, view: false)
    var req = TablePreviewRequest(shape: shape, revision: 1, refresh: 1, offset: 100, limit: 100)
    let old = req.sql
    let projection = try XCTUnwrap(TableFieldProjection(shape: shape, fields: fields, alias: nil, unique: []))
    req.projection = projection
    XCTAssertEqual(req.fullSQL, old)
    XCTAssertTrue(req.sql.contains("OCTET_LENGTH(CONVERT(`n``ote` USING utf8mb4))"))
    XCTAssertTrue(req.sql.contains("THEN NULL ELSE `b`"))
    let prefix = String(repeating: "61", count: 128)
    let raw: Cells = [["12", NSNull(), NSNull(), "small", "t5000000:" + prefix, "b8000000:" + prefix],
      ["13", "", NSNull(), "", NSNull(), NSNull()]]
    let names = ["id", "__pier_value_1", "__pier_value_2", "x", "__pier_1", "__pier_2"]
    let values = try projection.decode(raw, headers: names, page: 2)
    XCTAssertEqual(values[0].count, 4)
    XCTAssertEqual(values[1][1] as? String, "")
    XCTAssertTrue(values[1][2] is NSNull)
    let ref = try XCTUnwrap(values[0][1] as? DeferredCell)
    XCTAssertEqual(ref.preview, String(repeating: "a", count: 128))
    XCTAssertEqual(ref.sourcePage, 2)
    XCTAssertTrue(ref.lookup?.sql.hasPrefix("SELECT `n``ote` FROM `shop`.`a``b` WHERE `id` = 12") == true)
    XCTAssertTrue(ref.lookup?.sql.hasSuffix(" LIMIT 2") == true)
    let other = try XCTUnwrap((values[0][2] as? DeferredCell)?.lookup)
    XCTAssertEqual(other.predicate, ref.lookup?.predicate)
    XCTAssertEqual(other.sql, ref.lookup?.sql.replacingOccurrences(of: "SELECT `n``ote`", with: "SELECT `b`"))
    XCTAssertThrowsError(try projection.decode(raw, headers: names.reversed(), page: 2))
    XCTAssertNil(TableFieldProjection(shape: shape, fields: Array(fields.dropFirst()), alias: nil, unique: []))
    XCTAssertNil(TableFieldProjection(shape: request(view: true).shape, fields: fields, alias: 0, unique: []))
  }

  func testWideMySQLTableProjectsOrdinaryTextAndBlobAtPageThreshold() throws {
    var fields: Cells = [["id", "int", "NO", "PRI", NSNull(), ""],
      ["note", "TEXT", "YES", "", NSNull(), ""], ["file", "blob", "YES", "", NSNull(), ""]]
    for i in 3..<40 { fields.append(["v\(i)", "int", "NO", "", NSNull(), ""]) }
    let shape = TableShape(database: "shop", table: "logs", lite: false, view: false)
    let projection = try XCTUnwrap(TableFieldProjection(shape: shape, fields: fields, alias: nil, unique: []))
    let threshold = (2 << 20) / 42
    XCTAssertTrue(projection.list.contains("OCTET_LENGTH(CONVERT(`note` USING utf8mb4)) >= \(threshold)"))
    XCTAssertTrue(projection.list.contains("OCTET_LENGTH(`file`) >= \(threshold)"))
    let prefix = String(repeating: "61", count: 128)
    let headers = ["id", "__pier_value_1", "__pier_value_2"] + (3..<40).map { "v\($0)" } + ["__pier_1", "__pier_2"]
    var raw: [Any] = ["41", NSNull(), NSNull()]
    raw.append(contentsOf: Array(repeating: "0", count: 37))
    raw.append(contentsOf: ["t60000:" + prefix, "b65535:" + prefix])
    let row = try projection.decode([raw], headers: headers, page: 0)[0]
    XCTAssertEqual(row.count, 40)
    XCTAssertEqual((row[1] as? DeferredCell)?.kind, .text)
    XCTAssertEqual((row[2] as? DeferredCell)?.kind, .binary)
  }

  func testSQLiteProjectionFitsTheStatementBudgetOrUsesTheFullPage() throws {
    var req = request()
    let keys: Cells = (0..<64).map { ["k\($0)", "TEXT", "1", "PRI", NSNull(), ""] }
    let values: Cells = (0..<600).map { ["内容\($0)", "TEXT", "0", "", NSNull(), ""] }
    req.projection = TableFieldProjection(shape: req.shape, fields: keys + values, alias: nil, unique: [])
    XCTAssertNil(req.projection)
    XCTAssertEqual(req.sql, req.fullSQL)
    let fields = Array(keys.prefix(2)) + values.prefix(2)
    let small = try XCTUnwrap(TableFieldProjection(shape: req.shape, fields: fields, alias: nil, unique: []))
    let bytes = small.list.utf8.count
    XCTAssertNotNil(TableFieldProjection(shape: req.shape, fields: fields, alias: nil, unique: [], budget: bytes))
    XCTAssertNil(TableFieldProjection(shape: req.shape, fields: fields, alias: nil, unique: [], budget: bytes - 1))
  }

  func testSQLiteProjectionChecksTextEncodingWithoutDisablingBlobs() throws {
    let fields: Cells = [["id", "INTEGER", "1", "PRI", NSNull(), ""],
      ["note", "TEXT", "0", "", NSNull(), ""]]
    let projection = try XCTUnwrap(TableFieldProjection(shape: request().shape, fields: fields, alias: 0, unique: []))
    XCTAssertTrue(projection.list.contains("typeof(`note`) = 'blob' OR (typeof(`note`) = 'text' AND OCTET_LENGTH('x') = 1)"))
    let names = ["id", "__pier_value_1", "__pier_1"]
    let cached = DeferredCell(row: 0, column: 1, bytes: 200000, kind: .text)
    let decoded = try projection.decode([["1", cached, NSNull()]], headers: names, page: 2)
    XCTAssertEqual(decoded[0][1] as? DeferredCell, cached)
    let dynamicKey = try XCTUnwrap(TableFieldProjection(shape: request().shape, fields: fields, alias: nil, unique: []))
    XCTAssertTrue(dynamicKey.list.contains("typeof(`id`) != 'text' OR OCTET_LENGTH('x') = 1"))
    let longKey = DeferredCell(row: 0, column: 0, bytes: 144000, kind: .text)
    let blob = DeferredCell(row: 0, column: 1, bytes: 150000, kind: .binary)
    let row = try dynamicKey.decode([[longKey, blob, NSNull()]], headers: names, page: 0)[0]
    XCTAssertEqual(row[0] as? DeferredCell, longKey)
    XCTAssertEqual(row[1] as? DeferredCell, blob)
  }

  func testCacheIsBoundToExactObjectAndConfiguration() {
    let initial = request(table: "Café")
    XCTAssertEqual(initial, request(table: "Café"))
    XCTAssertNotEqual(initial, request(table: "Cafe\u{301}"))
    XCTAssertNotEqual(initial, request(table: "Café", view: true))
    XCTAssertNotEqual(initial, request(table: "Café", start: 100))
    XCTAssertNotEqual(initial, request(table: "Café", size: 250))
    XCTAssertFalse(initial.sameObject(initial.shape, revision: 6, refresh: 12))
    XCTAssertFalse(initial.sameObject(initial.shape, revision: 5, refresh: 13))
    XCTAssertFalse(
      initial.sameObject(
        TableShape(database: "test", table: "Café", lite: true, view: false), revision: 5,
        refresh: 12))
  }

  func testRejectsIncompleteAndMalformedPreviews() {
    let source = request()
    for invalid: Object in [
      ["columns": ["id"], "rows": [["1"]], "truncated": true],
      ["columns": ["id"], "rows": [["1", "2"]]],
      ["columns": ["id"], "rows": Array(repeating: ["1"], count: 102)],
      ["columns": [], "rows": Cells()], ["columns": ["id"]],
    ] {
      XCTAssertThrowsError(try source.page(invalid))
    }
  }

  func testSlowReadKeepsOnlyLatestSelection() {
    var sent: [String] = []
    var callbacks: [PreviewReadQueue.Completion] = []
    let queue = PreviewReadQueue { request, callback in
      sent.append(request.str("sql"))
      callbacks.append(callback)
    }
    var selected = 0
    var shown = [Int]()
    for index in 0...30 {
      selected = index
      queue.submit(["sql": String(index)], current: { selected == index }) { _ in
        shown.append(index)
      }
    }
    XCTAssertEqual(sent, ["0"])
    callbacks.removeFirst()(.success(true))
    XCTAssertEqual(sent, ["0", "30"])
    XCTAssertTrue(shown.isEmpty)
    callbacks.removeFirst()(.success(true))
    XCTAssertEqual(shown, [30])
  }

  func testOldSelectionAndClosedWorkspaceCannotStartQueuedRead() {
    var callbacks: [PreviewReadQueue.Completion] = []
    let queue = PreviewReadQueue { _, callback in callbacks.append(callback) }
    var open = true
    let stale: PreviewReadQueue.Completion = { _ in XCTFail("delivered stale preview") }
    queue.submit([:], current: { open }, receive: stale)
    queue.submit([:], current: { open }, receive: stale)
    open = false
    callbacks.removeFirst()(.failure(PierError("expired")))
    XCTAssertTrue(callbacks.isEmpty)
    var calls = 0
    queue.submit([:], current: { true }) { _ in calls += 1 }
    queue.submit([:], current: { true }, receive: stale)
    queue.discardWaiting()
    callbacks.removeFirst()(.success(true))
    XCTAssertTrue(callbacks.isEmpty)
    XCTAssertEqual(calls, 1)
  }
}
