import Foundation
import XCTest

@testable import SQLPier

final class ProjectionTests: XCTestCase {
  private let id = UUID().uuidString
  private let snapshot = ResultFilter.Snapshot(
    source: ResultPage(job: "original", set: 2, page: 0), names: ["n", "value"],
    pages: 12, count: 3000, lite: true, typed: true, truncated: false)

  func testLocalSearchUsesTheProjectionDisplayAndCaseRules() {
    let values: Cells = [
      [SQLiteNumber.real(1e20), "Straße"],
      [SQLiteNumber.real(1e-7), "κόσμος"],
      [SQLiteNumber.real(-0.0), "中文 Жук"],
    ]
    for (search, row) in [
      ("1e+20", 0), ("1E-07", 1), ("-0.0", 2),
      ("strasse", 0), ("ΚΌΣΜΟΣ", 1), ("中文 ЖУК", 2),
    ] {
      let hits = ColumnFilter.page(
        values, search: search, condition: nil, order: nil, ascending: true)
      XCTAssertEqual(hits.count, 1, search)
      XCTAssertEqual(hits.first?.last as? String, values[row].last as? String, search)
    }
  }

  private func reply(_ page: Int = 0) -> Object {
    var data: Object = [
      "view": id, "set": 2, "page": page, "pages": 12, "count": 3000,
      "columns": snapshot.names, "truncated": false, "deferred": true,
      "matches": 2, "displayPages": 2,
    ]
    if page == 0 {
      data["origins"] = [[11, 195]]
      data["rows"] = [["2995", ""]]
      data["binaryCells"] = [[Int]]()
      data["sqliteTypes"] = ["it"]
      data["deferredCells"] = [
        ["row": 0, "column": 1, "kind": "text", "bytes": 300000] as Object
      ]
    } else {
      data["origins"] = [[3, 7]]
      data["rows"] = [["757", "base64:AP8="]]
      data["binaryCells"] = [[0, 1]]
      data["sqliteTypes"] = ["ib"]
    }
    return data
  }

  func testProjectSortPageAndReleaseNeverSubmitSQL() throws {
    var calls = [String]()
    let rule = ColumnFilter(
      column: 0, name: "n", condition: .atLeast, value: .number(.integer(700)))
    let request: ResultFilter.ProjectionFetch = { op, _ in
      calls.append(op.str("op"))
      XCTAssertNil(op["sql"])
      XCTAssertEqual(op.str("job"), "original")
      XCTAssertNil(op["pageSize"], "旧投影必须沿用后台的分组，不发送新协议参数")
      if op.str("op") == "project" {
        let values = try XCTUnwrap(op["projection"] as? Object)
        XCTAssertEqual(values.num("set"), 2)
        let condition = try XCTUnwrap(values["condition"] as? Object)
        XCTAssertEqual(condition.str("kind"), "number")
        XCTAssertEqual(condition.str("value"), "700")
        XCTAssertEqual(condition.str("op"), "ge")
        let order = try XCTUnwrap(values["order"] as? Object)
        XCTAssertEqual(order["ascending"] as? Bool, false)
        return self.reply()
      }
      XCTAssertEqual(op.str("view"), self.id)
      return self.reply(op.num("page"))
    }
    try autoreleasepool {
      let result = try ResultFilter.project(
        snapshot, search: "", condition: rule, order: .init(column: 0, ascending: false),
        progress: Progress(totalUnitCount: 12), fetch: request,
        release: { op in
          XCTAssertEqual(op.str("view"), self.id)
          calls.append(op.str("op"))
        })
      XCTAssertEqual(result.index.count, 2)
      XCTAssertEqual(result.index.pages, 2)
      let ref = try XCTUnwrap(result.first[0][1] as? DeferredCell)
      XCTAssertEqual(ref.row, 195)
      XCTAssertEqual(ref.sourcePage, 11)
      XCTAssertEqual(ref.column, 1)
      let next = try result.index.rows(at: 1, size: 500, progress: Progress(totalUnitCount: 1))
      XCTAssertEqual(FieldValue(next[0][0]), .number(.integer(757)))
      XCTAssertEqual(FieldValue(next[0][1]), .binary(Data([0, 255])))
      XCTAssertThrowsError(try result.index.rows(at: 2, progress: Progress(totalUnitCount: 1)))
    }
    XCTAssertEqual(calls, ["project", "projectPage", "projectRelease"])
  }

  func testStaleMalformedCancelledAndUnavailablePagesNeverPublishASubset() throws {
    for fault in ["origin", "slot", "width", "count", "stale", "cancel", "missing"] {
      let token = Progress(totalUnitCount: 1)
      let result = try ResultFilter.project(
        snapshot, search: "7", condition: nil, order: nil,
        progress: Progress(totalUnitCount: 12),
        fetch: { op, progress in
          if op.str("op") == "project" { return self.reply() }
          var page = self.reply(1)
          switch fault {
          case "origin": page["origins"] = [[12, 0]]
          case "slot": page["origins"] = [[2, 250]]
          case "width": page["rows"] = [["1"]]
          case "count": page["count"] = 2999
          case "stale": page["view"] = UUID().uuidString
          case "cancel": progress.cancel()
          default: return nil
          }
          return page
        },
        release: { _ in })
      XCTAssertThrowsError(try result.index.rows(at: 1, progress: token))
    }
  }

  func testEmptyProjectionAndCancelledFirstRead() throws {
    let token = Progress(totalUnitCount: 12)
    let result = try ResultFilter.project(
      snapshot, search: "absent", condition: nil, order: nil,
      progress: token, fetch: { _, _ in
        var page = self.reply()
        page["origins"] = [[Int]]()
        page["rows"] = Cells()
        page["deferredCells"] = nil
        page["matches"] = 0
        page["displayPages"] = 0
        return page
      }, release: { _ in })
    XCTAssertEqual(result.index.pages, 0)
    XCTAssertTrue(result.first.isEmpty)
    token.cancel()
    XCTAssertThrowsError(
      try ResultFilter.project(
        snapshot, search: "absent", condition: nil, order: nil,
        progress: token, fetch: { _, _ in XCTFail("cancelled before submission"); return nil },
        release: { _ in }))
  }
}
