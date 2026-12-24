import XCTest

@testable import SQLPier

final class ResultDifferenceTests: XCTestCase {
  func testWholeRowsKeepDuplicatesAndTags() throws {
    let blob = BinaryCell(description: "base64:MQ==")
    let a: Cells = [["1"], [SQLiteNumber.integer(1)], [blob], [NSNull()], [""], ["NULL"], ["1"]]
    let b: Cells = [[NSNull()], ["1"], ["NULL"], ["base64:MQ=="], [SQLiteNumber.real(1)]]
    let d = try ResultDifference(
      a: ResultSlice(name: "a", columns: ["data"], rows: a),
      b: ResultSlice(name: "b", columns: ["data"], rows: b))
    let rows = try d.pairs(key: [])
    XCTAssertEqual(
      rows.map(\.status), [.same, .left, .left, .same, .left, .same, .left, .right, .right])
    XCTAssertEqual(rows.first?.right, 1)
    XCTAssertEqual(try ComparedValue(blob).render(), "X'31'")
    XCTAssertEqual(try ComparedValue("🌊").render(limit: 2), "\"\"…")
    XCTAssertNotEqual(try ComparedValue("é"), try ComparedValue("e\u{301}"))
    XCTAssertNotEqual(try ComparedValue(blob), try ComparedValue("base64:MQ=="))
    XCTAssertEqual(
      try ComparedValue(BinaryCell(description: "base64:MQ==", textStorage: true)),
      try ComparedValue("1"))
    XCTAssertThrowsError(try ComparedValue(BinaryCell(description: "invalid")))
    XCTAssertThrowsError(try ComparedValue(SQLiteNumber.real(.nan)))
    XCTAssertThrowsError(try ComparedValue(["1", "2"]))
  }
  func testKeyedMatchingAndSwap() throws {
    let names = ["tenant", "id", "value"]
    let a = try ResultSlice(
      name: "A", columns: names,
      rows: [["a", "1", "港"], ["b", "1", "two"], ["a", "3", "extra"]], primary: [0, 1])
    let b = try ResultSlice(
      name: "B", columns: names, rows: [["b", "1", "two"], ["a", "1", "港口"], ["a", "2", "new"]],
      primary: [0, 1])
    let diff = ResultDifference(a: a, b: b)
    XCTAssertEqual(diff.keys, [[], [0, 1], [0], [1], [2]])
    XCTAssertThrowsError(try diff.pairs(key: [0]))
    XCTAssertThrowsError(try diff.pairs(key: [1]))
    let rows = try diff.pairs(key: [0, 1])
    XCTAssertEqual(rows.map(\.status), [.changed, .same, .left, .right])
    XCTAssertEqual(rows.first?.changed, [2])
    XCTAssertEqual(rows[0].right, 1)
    XCTAssertEqual(
      try ResultDifference(a: b, b: a).pairs(key: [0, 1]).map(\.status),
      [.same, .changed, .left, .right])
  }
  func testNullMismatchEmptyAndInvalidWidths() throws {
    let a = try ResultSlice(name: "a", columns: ["x"], rows: [[NSNull()]])
    let b = try ResultSlice(name: "b", columns: ["x", "y"], rows: [["1", "2"]])
    let delta = ResultDifference(a: a, b: b)
    XCTAssertEqual(delta.width, 2)
    XCTAssertFalse(delta.common(1))
    XCTAssertThrowsError(try delta.pairs(key: [0]))
    XCTAssertThrowsError(try delta.pairs(key: [1]))
    let rows = try delta.pairs(key: [])
    XCTAssertNil(delta.values(rows[0], column: 1).0)
    let empty = try ResultSlice(name: "empty", columns: ["x"], rows: [])
    XCTAssertTrue(try ResultDifference(a: empty, b: empty).pairs(key: [0]).isEmpty)
    XCTAssertThrowsError(try ResultSlice(name: "bad", columns: ["x"], rows: [[]]))
  }
}
