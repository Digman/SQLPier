import Foundation
import XCTest

@testable import SQLPier

final class GridCopyTests: XCTestCase {
  let columns = ["id", "title", "title", "note"]
  let large = String(repeating: "甲😺\t\"two\n", count: 600)
  var data: Cells {
    [
      [SQLiteNumber.integer(3), large, "", NSNull()], [SQLiteNumber.integer(1), "one", "NULL", ""],
      [SQLiteNumber.integer(2), "two", "中", BinaryCell(description: "base64:AP8=")],
    ]
  }

  func testFullRowsFollowDisplayOrderEvenWhenOneColumnIsSelected() throws {
    let page = data
    let scope = GridTransfer.Scope.rows
    let (source, indexes) = try XCTUnwrap(
      scope.resolve(page, selected: [2, 0], columns: columns, rectangle: [1]))
    XCTAssertEqual(indexes, IndexSet(columns.indices))
    XCTAssertEqual(source.count, 2)
    XCTAssertEqual(source.map { cellText($0[0]) }, ["3", "2"])
    let rows = GridTransfer(names: columns, rows: source.map { $0.map(FieldValue.init) })
    let pasted = try SQL.csv(rows.tsv(headers: true), delimiter: 9)
    XCTAssertEqual(pasted.first, columns.map(Optional.some))
    XCTAssertEqual(pasted[1], ["3", large, "", nil])
    XCTAssertEqual(pasted[2], ["2", "two", "中", "AP8="])
    XCTAssertEqual(rows.rows[1][3], .binary(Data([0, 255])))
    let (one, all) = try XCTUnwrap(
      scope.resolve(page, selected: [1], columns: columns, rectangle: [2, 3]))
    XCTAssertEqual(one.count, 1)
    XCTAssertEqual(all.count, 4)
    XCTAssertNil(scope.resolve(page, selected: [], columns: columns, rectangle: [1]))
    XCTAssertNil(scope.resolve(page, selected: [3], columns: columns, rectangle: []))
    XCTAssertNil(scope.resolve([["no"]], selected: [0], columns: columns, rectangle: []))
  }

  func testRectangleAndPageAreIndependent() throws {
    let page = data
    let block = GridTransfer.Scope.selection
    XCTAssertNil(block.resolve(page, selected: [], columns: columns, rectangle: []))
    XCTAssertNil(block.resolve(page, selected: [], columns: columns, rectangle: [1]))
    XCTAssertEqual(
      GridTransfer.Scope.visible.resolve(page, selected: [], columns: columns, rectangle: [1])?.0
        .count, 3)
    let small = try XCTUnwrap(
      block.resolve(page, selected: [0, 1], columns: columns, rectangle: [1, 2]))
    XCTAssertEqual(small.0.count, 2)
    XCTAssertEqual(small.1, [1, 2])
    XCTAssertNil(block.resolve(page, selected: [1], columns: columns, rectangle: [4]))
    let visible = try XCTUnwrap(
      GridTransfer.Scope.visible.resolve(page, selected: [0, 1], columns: columns, rectangle: [2]))
    XCTAssertEqual(visible.0.count, page.count)
    XCTAssertEqual(visible.1, IndexSet(columns.indices))
  }

  func testColumnFilterAndGlobalSearchAreIndependent() {
    let list: Cells = [
      ["x", "red"], ["red", "x"], ["Red", "x"], ["red", "y"], ["reddish", "x"], [NSNull(), "x"],
    ]
    func count(_ test: RowCondition, _ search: String = "") -> Int {
      let rule = ColumnFilter(column: 0, name: "color", condition: test, value: .text("red"))
      return ColumnFilter.page(list, search: search, condition: rule, order: nil, ascending: true)
        .count
    }
    XCTAssertEqual(count(.equal), 2)
    XCTAssertEqual(count(.equal, "x"), 1)
    XCTAssertEqual(count(.different), 3)
    XCTAssertEqual(count(.prefix), 3)
    XCTAssertEqual(count(.suffix), 2)
    XCTAssertEqual(count(.contains), 3)
    XCTAssertFalse(RowCondition.contains.available(.text("")))
    XCTAssertFalse(RowCondition.different.available(.null))
    XCTAssertFalse(RowCondition.suffix.available(.binary(Data())))
    let composed = ColumnFilter(column: 0, name: "a", condition: .equal, value: .text("é"))
    XCTAssertTrue(composed.matches(["é"]))
    XCTAssertFalse(composed.matches(["e\u{301}"]))
  }

  func testColumnFilterTreatsEmptyNullAndDeferredSeparately() {
    let deferred = DeferredCell(row: 0, column: 0, bytes: 33000, kind: .text)
    let values: Cells = [
      [NSNull()], ["NULL"], [""], [BinaryCell(description: "base64:")], [SQLiteNumber.integer(0)],
    ]
    func count(_ test: RowCondition) -> Int {
      let rule = ColumnFilter(column: 0, name: "v", condition: test, value: .text("NULL"))
      return values.filter(rule.matches).count
    }
    XCTAssertEqual(count(.isNull), 1)
    XCTAssertEqual(count(.notNull), 4)
    XCTAssertEqual(count(.equal), 1)
    XCTAssertEqual(count(.empty), 2)
    XCTAssertEqual(count(.notEmpty), 2)
    XCTAssertFalse(ColumnFilter.loaded(0, rows: [[deferred, "x"]]))
    XCTAssertTrue(ColumnFilter.loaded(1, rows: [[deferred, "x"]]))
    let binary = ColumnFilter(
      column: 0, name: "v", condition: .equal, value: .binary(Data([0, 255])))
    XCTAssertTrue(binary.matches([BinaryCell(description: "base64:AP8=")]))
    XCTAssertFalse(binary.matches(["base64:AP8="]))
    XCTAssertFalse(binary.matches([BinaryCell(description: "base64:AP8=", textStorage: true)]))
    XCTAssertFalse(binary.matches([deferred]))
  }

  func testWideIntegerOrderingAndStableTies() {
    let page: Cells = [
      ["9007199254740993", "first"], ["9007199254740992", "second"], ["9007199254740993", "third"],
      ["2", "last"], [NSNull(), "null"],
    ]
    let sorted = ColumnFilter.page(page, search: "", condition: nil, order: 0, ascending: true)
    XCTAssertEqual(sorted.map { cellText($0[1]) }, ["null", "last", "second", "first", "third"])
    let condition = ColumnFilter(
      column: 0, name: "id", condition: .greater, value: .text("9007199254740992"))
    XCTAssertEqual(page.filter(condition.matches).count, 2)
    let reverse = ColumnFilter.page(page, search: "", condition: nil, order: 0, ascending: false)
    XCTAssertEqual(reverse.map { cellText($0[1]) }, ["first", "third", "second", "last", "null"])
    let small = ColumnFilter(
      column: 0, name: "id", condition: .atMost, value: .number(.integer(Int64.max - 1)))
    XCTAssertFalse(small.matches([SQLiteNumber.integer(Int64.max)]))
    XCTAssertTrue(small.matches([SQLiteNumber.integer(Int64.max - 1)]))
  }

  func testFormattedRowsAndRectangleKeepRawValuesAndDuplicateTitles() throws {
    let names = ["id", "title", "title", "create_time"]
    let page: Cells = [["7", "a|b\nsecond", NSNull(), "1798082100"], ["8", "", "NULL", "0"]]
    func render(_ scope: GridTransfer.Scope, as format: ResultFormat) throws -> String {
      let (rows, indexes) = try XCTUnwrap(
        scope.resolve(page, selected: [1, 0], columns: names, rectangle: [1, 2]))
      let copy = ResultExport(
        source: .init(job: "fixture", set: 0, page: 1), names: names, indexes: indexes,
        snapshot: rows, typed: true, allPages: nil, expected: rows.count, truncated: false)
      let options = ResultFile(format, columns: indexes.map { names[$0] }, target: "", lite: true)
      return try copy.clipboardText(options, progress: Progress(totalUnitCount: 2)) { _ in
        XCTFail("A loaded selection must not issue a page read")
        throw CancellationError()
      }
    }
    let raw = try render(.rows, as: .json)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object)
    XCTAssertEqual(object.columns, names)
    XCTAssertEqual(object.rows.count, 2)
    XCTAssertTrue(object.rows[0][2] is NSNull)
    XCTAssertEqual(object.rows[1][2] as? String, "NULL")
    XCTAssertEqual(object.rows[0][3] as? String, "1798082100")
    let block = try render(.selection, as: .markdown)
    XCTAssertEqual(block, "| title | title |\n| --- | --- |\n| a\\|b<br>second | NULL |\n|  | NULL |")
    let json = try render(.selection, as: .json)
    let selected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? Object)
    XCTAssertEqual(selected.columns, ["title", "title"])
    XCTAssertEqual(selected.rows[0].count, 2)
    XCTAssertEqual(selected.rows[0][0] as? String, "a|b\nsecond")
  }

  func testCompleteCopyUsesOnlyCachedTypedPagesAndRejectsPartialResults() throws {
    func export(truncated: Bool = false) -> ResultExport {
      ResultExport(
        source: .init(job: "test", set: 2, page: 1), names: ["id", "text"], indexes: [0, 1],
        snapshot: [], typed: true, allPages: 2, expected: 2, truncated: truncated)
    }
    let format = ResultFile(.json, columns: ["id", "text"], target: "", lite: true)
    for state in [
      "ready", "stale", "empty", "corrupt", "expired", "cancel", "overflow", "truncated",
      "noStatus", "wrongSet", "missingTypes", "wrongPage",
    ] {
      let progress = Progress(totalUnitCount: 2)
      var ops = [String]()
      let read: FieldStream.Fetch = { request in
        let page = request.num("page")
        XCTAssertEqual(request.str("job"), "test")
        XCTAssertEqual(request.num("set"), 2)
        ops.append(request.str("op"))
        if request.str("op") == "cell" {
          XCTAssertEqual(request.num("column"), 1)
          let bytes = Data(self.large.utf8)
          return ["bytes": bytes.count, "offset": 0, "data": bytes.base64EncodedString()]
        }
        XCTAssertEqual(request.str("op"), "page")
        XCTAssertTrue(request.flag("typed"))
        var record: Object = [
          "done": true, "sets": 3, "error": NSNull(), "rows": [[String(page), ""]], "columns": ["id", "text"],
          "page": page, "pages": 2, "count": 2, "truncated": false, "sqliteTypes": ["it"],
          "binaryCells": [],
        ]
        if page == 1 {
          record["deferredCells"] = [
            ["row": 0, "column": 1, "kind": "text", "bytes": self.large.utf8.count]
          ]
          switch state {
          case "stale": record["columns"] = ["text", "id"]
          case "expired": throw PierError("expired")
          case "cancel": progress.cancel()
          case "empty": record["rows"] = []
          case "corrupt": record["truncated"] = true
          case "noStatus": record["error"] = nil
          case "wrongSet": record["sets"] = 2
          case "missingTypes": record["sqliteTypes"] = nil
          case "wrongPage": record["page"] = 0
          default: break
          }
        }
        return record
      }
      let result = Result {
        try export(truncated: state == "truncated").clipboardText(
          format, progress: progress,
          limit: state == "overflow" ? 256 : (16 << 20), fetch: read)
      }
      if state == "ready" {
        let json = try XCTUnwrap(
          try JSONSerialization.jsonObject(with: Data(try result.get().utf8)) as? Object)
        XCTAssertEqual(json.rows.count, 2)
        XCTAssertEqual(cellText(json.rows[1][1]), large)
        XCTAssertEqual(ops, ["page", "page", "cell"])
      } else {
        XCTAssertThrowsError(try result.get())
      }
      if state == "truncated" { XCTAssertTrue(ops.isEmpty) }
      if state == "overflow" { XCTAssertFalse(ops.contains("cell")) }
    }
  }
}
