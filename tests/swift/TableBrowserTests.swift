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
