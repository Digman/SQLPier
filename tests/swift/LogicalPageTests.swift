import Foundation
import XCTest

@testable import SQLPier

final class LogicalPageTests: XCTestCase {
  let request: Object = ["op": "resultPage", "job": "local", "set": 0, "page": 0, "pageSize": 250]

  private func packet(_ offset: Int) -> Object {
    var value: Object = ["done": true, "error": NSNull(), "total": 2, "sets": 1, "set": 0,
      "count": 2, "pages": 2, "page": 0, "columns": ["n", "data"], "truncated": false,
      "pageSize": 250, "effectiveSize": 2, "pageLimit": 2, "displayPages": 1, "offset": offset,
      "rows": [[String(offset), ""]], "binaryCells": [[Int]](), "sqliteTypes": ["it"],
      "origins": [[offset, 0]]]
    if offset == 0 { value["analysis"] = ["fixture": true] }
    value["deferredCells"] = [["row": 0, "column": 1, "bytes": 3, "sourcePage": 75, "kind": "text"] as Object]
    return value
  }

  func testSegmentsBindPhysicalCellsAndPreserveFirstAnalysis() throws {
    var calls = 0
    let result = try LogicalPage.read(request, lite: true, progress: Progress(totalUnitCount: 1)) { op, _ in
      XCTAssertNil(op["sql"])
      XCTAssertEqual(op.str("op"), "resultPage")
      XCTAssertEqual(op.num("offset"), calls)
      defer { calls += 1 }
      return self.packet(calls)
    }
    XCTAssertEqual(calls, 2)
    XCTAssertNotNil(result.header["analysis"])
    XCTAssertEqual(result.rows.count, 2)
    let source = ResultPage(job: "local", set: 0, page: 0)
    var budget = 1024
    let values = try source.resolve(result.rows, remaining: &budget, overflow: "limit") { op in
      XCTAssertEqual(op.str("op"), "cell")
      XCTAssertEqual(op.num("row"), 0)
      return ["offset": 0, "bytes": 3, "data": op.num("page") == 0 ? "b25l" : "dHdv"] as Object
    }
    XCTAssertEqual(values[0][1] as? String, "one")
    XCTAssertEqual(values[1][1] as? String, "two")
    XCTAssertEqual(values[1][0] as? SQLiteNumber, .integer(1))
  }

  func testVisibleCopyUsesDisplayOrderButWholeExportUsesPhysicalChunks() throws {
    let page = try LogicalPage.read(request, lite: true, progress: Progress(totalUnitCount: 1)) { op, _ in
      self.packet(op.num("offset"))
    }
    let format = ResultFile(.json, columns: ["data"], target: "", lite: true)
    for all in [false, true] {
      var pages = [Int](), cells = [Int]()
      let export = ResultExport(source: ResultPage(job: "local", set: 0, page: 0), names: ["n", "data"],
        indexes: [1], snapshot: all ? [] : Array(page.rows.reversed()), typed: true,
        allPages: all ? 2 : nil, expected: 2, truncated: false)
      let text = try export.clipboardText(format, progress: Progress(totalUnitCount: 2)) { op in
        let p = op.num("page")
        if op.str("op") == "page" {
          pages.append(p)
          var reply = self.packet(p)
          reply["page"] = p
          reply["origins"] = nil
          return reply
        }
        XCTAssertEqual(op.str("op"), "cell")
        cells.append(p)
        return ["offset": 0, "bytes": 3, "data": p == 0 ? "b25l" : "dHdv"] as Object
      }
      let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object)
      XCTAssertEqual(pages, all ? [0, 1] : [])
      XCTAssertEqual(cells, all ? [0, 1] : [1, 0])
      XCTAssertEqual(json.rows as? [[String]], all ? [["one"], ["two"]] : [["two"], ["one"]])
    }
  }

  func testNonFiniteSQLiteRealsStayReadOnlyAndTextRemainsText() throws {
    var part = packet(0)
    part["nonFinite"] = true
    part["rows"] = [["inf", "inf"], ["-inf", "2"]]
    part["sqliteTypes"] = ["rt", "rt"]
    part["origins"] = nil
    part["deferredCells"] = nil
    let page = try LogicalPage.read(request, lite: true, progress: Progress(totalUnitCount: 1), first: part)
    XCTAssertFalse(TypedRows(part, lite: true).reliable)
    XCTAssertEqual(page.rows[0][0] as? SQLiteNumber, .real(.infinity))
    XCTAssertEqual(page.rows[0][1] as? String, "inf")
    XCTAssertEqual(page.rows[1][0] as? SQLiteNumber, .real(-.infinity))
    XCTAssertEqual(SQL.literal(page.rows[0][0], lite: true), "'inf'")
    XCTAssertThrowsError(try SQL.export("SQL", part.columns, page.rows, table: "test", lite: true, typed: false))
    for bad in ["NaN", "1e999", "inf; SELECT 1"] {
      part["rows"] = [[bad, "inf"], ["-inf", "2"]]
      XCTAssertThrowsError(try LogicalPage.read(request, lite: true, progress: Progress(totalUnitCount: 1), first: part))
    }
  }

  func testLocalColumnComparisonFollowsCacheOrdering() {
    let items = ["ä", "z", "item10", "item2", "item02", "straße2", "STRASSE10"]
    let rows: Cells = items.map { [$0] }
    let sorted = ColumnFilter.page(rows, search: "", condition: nil, order: 0, ascending: true)
    XCTAssertEqual(sorted.map { cellText($0[0]) }, ["item02", "item2", "item10", "straße2", "STRASSE10", "z", "ä"])
    let rule = ColumnFilter(column: 0, name: "n", condition: .less, value: .text("z"))
    XCTAssertFalse(rule.matches(["ä"]))
    XCTAssertTrue(rule.matches(["item10"]))
  }

  func testNumericTextTiesBeyondDecimalPrecision() {
    let tiny = "1." + String(repeating: "0", count: 43) + "1"
    let expected = ["-" + tiny, "-1", "-2e-400", "-1e-400", "0", "1e-400", "2e-400", "1", tiny]
    let rows: Cells = expected.reversed().map { [$0] }
    for ascending in [true, false] {
      let sorted = ColumnFilter.page(rows, search: "", condition: nil, order: 0, ascending: ascending)
      XCTAssertEqual(sorted.map { cellText($0[0]) }, ascending ? expected : Array(expected.reversed()))
    }
    let rule = ColumnFilter(column: 0, name: "amount", condition: .less, value: .text("-1"))
    XCTAssertTrue(rule.matches(["-" + tiny]))
    XCTAssertFalse(rule.matches(["-1"]))
  }

  func testLateOrMalformedSegmentsCannotPublishPartialPages() {
    for fault in ["set", "sets", "total", "page", "count", "columns", "offset", "pageLimit", "origins", "repeat", "rows", "cancel"] {
      let progress = Progress(totalUnitCount: 1)
      XCTAssertThrowsError(try LogicalPage.read(request, lite: true, progress: progress, first: packet(0)) { _, token in
        var part = self.packet(1)
        switch fault {
        case "repeat": part["origins"] = [[0, 0]]
        case "origins": part["origins"] = [[1, 250]]
        case "rows": part["rows"] = Cells()
        case "columns": part["columns"] = ["another", "column"]
        case "cancel": token.cancel()
        default: part[fault] = 8
        }
        return part
      }, fault)
    }
  }

  func testReadDelayDrainsReadyMetadataEvenBeforeTheJobFinishes() {
    for idle in [0.04, 0.05] {
      for done in [false, true] {
        let more = LogicalPage.nextRead(done: done, buffered: true, advanced: true, total: 5, idle: idle)
        XCTAssertEqual(more?.delay, 0)
        XCTAssertEqual(more?.observed, 0)
      }
      let end = LogicalPage.nextRead(done: false, buffered: false, advanced: true, total: 5, idle: idle)
      XCTAssertEqual(end?.delay, 0)
      XCTAssertEqual(end?.observed, 5)
      XCTAssertEqual(LogicalPage.nextRead(done: false, buffered: false, advanced: false, total: 5, idle: idle)?.delay, idle)
      XCTAssertNil(LogicalPage.nextRead(done: true, buffered: false, advanced: true, total: 5, idle: idle))
    }
  }

  func testStreamingDrainsOnlyTheBufferedPartOfTheCurrentPage() throws {
    var part = packet(0)
    part["done"] = false
    let first = try LogicalPage.read(request, lite: true, progress: Progress(totalUnitCount: 1), first: part)
    XCTAssertTrue(first.hasBufferedRows)
    part["count"] = 1
    part["pages"] = 1
    let partial = try LogicalPage.read(request, lite: true, progress: Progress(totalUnitCount: 1), first: part)
    XCTAssertFalse(partial.hasBufferedRows)
    part["count"] = 3
    part["pages"] = 3
    part["total"] = 3
    part["displayPages"] = 2
    XCTAssertFalse(LogicalPage(header: part, rows: first.rows, offset: 1).hasBufferedRows)
    XCTAssertFalse(LogicalPage(header: part, rows: [], offset: 0).hasBufferedRows)
  }

  func testStreamingMayReturnOnlyProgressOrShrinkToANarrowerCapacity() throws {
    var op = request
    op["offset"] = 4
    var part = packet(0)
    part["total"] = 8
    part["count"] = 8
    part["displayPages"] = 4
    part["offset"] = 2
    part["rows"] = Cells()
    part["origins"] = nil
    part["deferredCells"] = nil
    let page = try LogicalPage.read(op, lite: true, progress: Progress(totalUnitCount: 1), first: part)
    XCTAssertEqual(page.offset, 2)
    XCTAssertTrue(page.rows.isEmpty)
    op["skipUnchanged"] = true
    op["observed"] = 8
    let waiting = try LogicalPage.read(op, lite: true, progress: Progress(totalUnitCount: 1),
      first: ["waiting": true, "total": 8])
    XCTAssertTrue(waiting.header.flag("waiting"))
    XCTAssertFalse(waiting.hasBufferedRows)
    XCTAssertThrowsError(try LogicalPage.read(op, lite: true, progress: Progress(totalUnitCount: 1),
      first: ["waiting": true, "total": 9]))
  }
}
