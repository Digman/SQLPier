import Foundation
import XCTest

@testable import SQLPier

final class ResultFilterTests: XCTestCase {
  private let source = ResultPage(job: "cached", set: 1, page: 6)
  private var snapshot: ResultFilter.Snapshot {
    .init(
      source: source, names: ["n", "value"], pages: 14, count: 3500,
      lite: true, typed: true, truncated: false)
  }
  private var token: Progress { Progress(totalUnitCount: 14) }
  private func page(_ index: Int) -> Object {
    let rows: Cells = (0..<250).map { offset in
      let n = 250 * index + offset
      return [String(n), n % 7 == 0 ? "中文-Match" : "no"]
    }
    return [
      "page": index, "pages": 14, "count": 3500, "sets": 2, "error": NSNull(), "done": true,
      "truncated": false, "columns": snapshot.names, "rows": rows, "binaryCells": [[Int]](),
      "sqliteTypes": Array(repeating: "it", count: 250),
    ]
  }

  func testReadAllAdvancesByPublishedPrefixAndStopsOnCancellation() throws {
    let cached = ResultFilter.Snapshot(source: source, names: ["x"], pages: 1001, count: 1001,
      lite: false, typed: true, truncated: false)
    var requests = 0
    let fetch: ResultFilter.Fetch = { _, pages, _ in
      requests += 1
      XCTAssertLessThanOrEqual(pages.count, 250)
      return pages.prefix(80).map { i in
        ["page": i, "pages": 1001, "count": 1001, "sets": 2, "error": NSNull(), "done": true,
         "truncated": false, "columns": ["x"], "rows": [[String(i)]], "binaryCells": [[Int]]()]
      }
    }
    var seen = [Int]()
    try cached.readAll(progress: token, fetch: fetch) { index, rows, _ in
      seen.append(index)
      XCTAssertEqual(rows[0][0] as? String, String(index))
    }
    XCTAssertEqual(seen, Array(0...1000))
    XCTAssertEqual(requests, 17)
    let cancelled = token
    XCTAssertThrowsError(try cached.readAll(progress: cancelled, fetch: fetch) { index, _, _ in
      XCTAssertEqual(index, 0)
      cancelled.cancel()
    }) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(requests, 18)
  }

  func testScanFromPageSevenRepaginatesEveryHitAndRestoresTypedValues() throws {
    var visited = [Int]()
    let read: ResultFilter.Fetch = { origin, indices, _ in
      XCTAssertEqual(origin, self.source)
      let batch = indices.prefix(3)
      visited += batch
      return batch.map(self.page)
    }
    let result = try ResultFilter.scan(
      snapshot, search: "中文-maTch", condition: nil, progress: token, fetch: read)
    XCTAssertEqual(visited, Array(0..<14))
    XCTAssertEqual(result.first.count, 250)
    XCTAssertEqual(result.index.pages, 2)
    XCTAssertEqual(result.index.count, 500)
    XCTAssertEqual(result.index.snapshot.pages, 14)
    XCTAssertEqual(result.first[0][0] as? SQLiteNumber, .integer(0))
    visited = []
    let second = try result.index.rows(at: 1, progress: token, fetch: read)
    XCTAssertEqual(visited, Array(7..<14))
    XCTAssertEqual(second.count, 250)
    XCTAssertEqual(second.first?[0] as? SQLiteNumber, .integer(1750))
    XCTAssertEqual(second.last?[0] as? SQLiteNumber, .integer(3493))
    XCTAssertThrowsError(try result.index.rows(at: 2, progress: token, fetch: read))
    let back = try result.index.rows(at: 0, progress: token, fetch: read)
    XCTAssertEqual(back.map { cellText($0[0]) }, result.first.map { cellText($0[0]) })
  }

  func testNoResultsAndCombinedConditions() throws {
    let read: ResultFilter.Fetch = { _, pages, _ in pages.map(self.page) }
    let rule = ColumnFilter(
      column: 0, name: "n", condition: .greater, value: .number(.integer(3480)))
    let match = try ResultFilter.scan(
      snapshot, search: "match", condition: rule, progress: token, fetch: read)
    XCTAssertEqual(match.index.pages, 1)
    XCTAssertEqual(match.first.map { cellText($0[0]) }, ["3486", "3493"])
    let empty = try ResultFilter.scan(
      snapshot, search: "absent", condition: rule, progress: token, fetch: read)
    XCTAssertEqual(empty.index.count, 0)
    XCTAssertEqual(empty.index.pages, 0)
    XCTAssertTrue(empty.first.isEmpty)
    XCTAssertThrowsError(try empty.index.rows(at: 0, progress: token, fetch: read))
  }

  func testOriginAfterMergingDeferredAndBinaryRows() throws {
    let base = ResultFilter.Snapshot(
      source: source, names: snapshot.names, pages: 3, count: 3,
      lite: true, typed: true, truncated: false)
    let read: ResultFilter.Fetch = { _, pages, _ in
      pages.map { i in
        var response = self.page(i)
        response["pages"] = 3
        response["count"] = 3
        response["rows"] = [[String(i), i == 1 ? "base64:AP8=" : ""]]
        response["sqliteTypes"] = [i == 1 ? "ib" : "it"]
        if i == 1 {
          response["binaryCells"] = [[0, 1]]
        } else {
          response["deferredCells"] = [
            ["row": 0, "column": 1, "kind": "text", "bytes": 1, "sourcePage": 999] as Object
          ]
        }
        return response
      }
    }
    let condition = ColumnFilter(column: 0, name: "n", condition: .notNull, value: .null)
    let result = try ResultFilter.scan(
      base, search: "", condition: condition, progress: token, fetch: read)
    XCTAssertTrue(result.index.deferred)
    XCTAssertEqual(result.index.pages, 1)
    let rows = try result.index.rows(at: 0, progress: token, fetch: read)
    XCTAssertEqual((rows[1][1] as? BinaryCell)?.bytes, Data([0, 255]))
    let projected = ColumnFilter.page(rows, search: "", condition: nil, order: 0, ascending: false)
    var requested = [Int]()
    var budget = 4096
    let materialized = try source.resolve(projected, remaining: &budget, overflow: "limit") {
      args in
      XCTAssertEqual(args.str("job"), self.source.job)
      XCTAssertEqual(args.num("set"), 1)
      XCTAssertEqual(args.num("row"), 0)
      XCTAssertEqual(args.num("column"), 1)
      requested.append(args.num("page"))
      return [
        "bytes": 1, "offset": 0, "data": Data(String(args.num("page")).utf8).base64EncodedString(),
      ] as Object
    }
    XCTAssertEqual(requested, [2, 0])
    XCTAssertEqual(materialized[0][1] as? String, "2")
    let unloaded = ColumnFilter(column: 1, name: "value", condition: .empty, value: .null)
    XCTAssertThrowsError(
      try ResultFilter.scan(base, search: "", condition: unloaded, progress: token, fetch: read))
  }

  func testCancelledAndStaleReadsNeverPublishAPartialIndex() throws {
    let stop = token
    stop.cancel()
    XCTAssertThrowsError(
      try ResultFilter.scan(snapshot, search: "no", condition: nil, progress: stop) { _, _, _ in
        XCTFail("cancelled before read")
        return []
      })
    let mid = token
    XCTAssertThrowsError(
      try ResultFilter.scan(snapshot, search: "no", condition: nil, progress: mid) {
        _, indices, p in
        if indices.first != 0 { p.cancel() }
        return [self.page(indices[0])]
      }
    ) { XCTAssertTrue($0 is CancellationError) }
    for (key, value) in [
      "columns": ["other", "name"], "page": 7, "done": false, "sets": 1, "pages": 3,
      "count": 3499, "truncated": true, "error": "expired", "rows": [], "binaryCells": [[0, 7]],
    ] as Object {
      XCTAssertThrowsError(
        try ResultFilter.scan(snapshot, search: "no", condition: nil, progress: token) { _, _, _ in
          var late = self.page(1)
          late[key] = value
          return [self.page(0), late]
        }, key)
    }
    XCTAssertThrowsError(
      try ResultFilter.scan(snapshot, search: "no", condition: nil, progress: token) { _, _, _ in []
      })
    let short = ResultFilter.Snapshot(
      source: source, names: snapshot.names, pages: 14, count: 3501, lite: true, typed: true,
      truncated: false)
    XCTAssertThrowsError(
      try ResultFilter.scan(short, search: "no", condition: nil, progress: token) { _, indices, _ in
        indices.map { i in
          var p = self.page(i)
          p["count"] = 3501
          return p
        }
      })
  }

  func testSparsePagesAndByteBudget() throws {
    let base = ResultFilter.Snapshot(
      source: source, names: snapshot.names, pages: 5, count: 5, lite: true, typed: true,
      truncated: true)
    var calls = [[Int]]()
    let read: ResultFilter.Fetch = { _, pages, _ in
      calls.append(pages)
      return pages.map { n in
        var item = self.page(n)
        item["count"] = 5
        item["pages"] = 5
        item["rows"] = [
          [
            String(n),
            n == 0
              ? "yes" + String(repeating: "x", count: 262144) : n.isMultiple(of: 2) ? "yes" : "no",
          ]
        ]
        item["sqliteTypes"] = ["it"]
        item["truncated"] = true
        return item
      }
    }
    let result = try ResultFilter.scan(
      base, search: "yes", condition: nil, progress: token, fetch: read)
    XCTAssertEqual(result.index.pages, 2)
    XCTAssertEqual(result.first.count, 1)
    XCTAssertTrue(result.index.snapshot.truncated)
    calls = []
    let second = try result.index.rows(at: 1, progress: token, fetch: read)
    XCTAssertEqual(calls, [[2, 4]])
    XCTAssertEqual(second.map { cellText($0[0]) }, ["2", "4"])
  }
}
