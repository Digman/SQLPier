import XCTest

@testable import SQLPier

final class TableCountTests: XCTestCase {
  let shape = TableShape(database: "d'b", table: "or`ders", lite: false, view: false)
  func page(_ offset: Int, _ size: Int, more: Bool = false) -> TablePreview {
    TablePreview(
      request: .init(shape: shape, revision: 7, refresh: 4, offset: offset, limit: 100),
      columns: ["id"], rows: Array(repeating: ["1"], count: size), more: more)
  }

  func testBoundsWithoutCounting() {
    XCTAssertEqual(TableCount.observed(page(0, 0)), .exact(0))
    XCTAssertEqual(TableCount.observed(page(0, 99)), .exact(99))
    XCTAssertEqual(TableCount.observed(page(0, 100)), .exact(100))
    XCTAssertEqual(TableCount.observed(page(0, 100, more: true)), .minimum(101))
    XCTAssertEqual(TableCount.observed(page(100, 100, more: true)), .minimum(201))
    XCTAssertEqual(TableCount.observed(page(200, 11)), .exact(211))
    XCTAssertNil(TableCount.observed(page(300, 0)))
  }
  func testWeakObservationCannotOverrideStrongerEvidence() {
    XCTAssertEqual(TableCount.estimate(30).replacing(.minimum(101)), .minimum(101))
    XCTAssertEqual(TableCount.estimate(130).replacing(.minimum(101)), .estimate(130))
    XCTAssertEqual(TableCount.minimum(201).replacing(.estimate(130)), .minimum(201))
    XCTAssertEqual(TableCount.minimum(101).replacing(.minimum(901)), .minimum(901))
    XCTAssertEqual(TableCount.estimate(560).replacing(.exact(500)), .exact(500))
    XCTAssertEqual(TableCount.minimum(101).replacing(.exact(500)), .exact(500))
    XCTAssertEqual(TableCount.minimum(601).replacing(.exact(500)), .minimum(601))
    XCTAssertEqual(TableCount.exact(0).replacing(.minimum(101)), .exact(0))
  }
  func testQualifiedReadAndEstimateScope() {
    XCTAssertEqual(TableCount.query(shape, exact: true), "SELECT COUNT(*) FROM `d'b`.`or``ders`")
    XCTAssertEqual(
      TableCount.query(shape, exact: false),
      "SELECT TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'd''b' AND TABLE_NAME = 'or`ders' AND TABLE_TYPE = 'BASE TABLE'"
    )
    for (lite, view) in [(false, true), (true, false), (true, true)] {
      let other = TableShape(database: "main", table: "v;--", lite: lite, view: view)
      XCTAssertNil(TableCount.query(other, exact: false))
      XCTAssertEqual(TableCount.query(other, exact: true), "SELECT COUNT(*) FROM `main`.`v;--`")
    }
  }
  func testStrictUnsignedCount() throws {
    XCTAssertEqual(try TableCount.scalar([["18446744073709551615"]], reported: 1), UInt64.max)
    XCTAssertEqual(try TableCount.scalar([["0"]], reported: 1), 0)
    for value: Any in [
      "-1", "12 rows", "1.0", "＋1", "+1", "٣", "1e4", "18446744073709551616", NSNull(), true,
    ] {
      XCTAssertThrowsError(try TableCount.scalar([[value]], reported: 1))
    }
    XCTAssertThrowsError(try TableCount.scalar([["4"]], reported: nil))
    XCTAssertThrowsError(try TableCount.scalar([["4"]], reported: 2))
    XCTAssertThrowsError(try TableCount.scalar([["4", "4"]], reported: 1))
    XCTAssertThrowsError(try TableCount.scalar([["4"], ["4"]], reported: 1))
  }
}
