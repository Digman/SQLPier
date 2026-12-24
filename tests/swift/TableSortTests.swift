import XCTest

@testable import SQLPier

final class TableSortTests: XCTestCase {
  let columns = ["id", "order", "a`b", "a.b", "Café", "Cafe\u{301}"]

  func testCycleAndPriority() {
    var sort = TableSort.none
    XCTAssertEqual(sort.clause, "")
    XCTAssertEqual(sort.selecting(-1, from: columns, extending: false), sort)
    sort = sort.selecting(2, from: columns, extending: false)
    XCTAssertEqual(sort.clause, " ORDER BY `a``b` ASC")
    sort = sort.selecting(0, from: columns, extending: true)
    sort = sort.selecting(2, from: columns, extending: false)
    XCTAssertEqual(sort.clause, " ORDER BY `a``b` DESC, `id` ASC")
    XCTAssertEqual(sort.selecting(2, from: columns, extending: true, ascending: false), sort)
    sort = sort.selecting(2, from: columns, extending: true)
    XCTAssertEqual(sort.position("id"), 0)
    XCTAssertNil(sort.position("a`b"))
    XCTAssertEqual(sort.selecting(columns.count, from: columns, extending: false), sort)
    sort = sort.selecting(3, from: columns, extending: false, ascending: false)
    XCTAssertEqual(sort.clause, " ORDER BY `a.b` DESC")
    XCTAssertEqual(sort.removing("id"), sort)
    XCTAssertEqual(sort.removing("a.b"), .none)
  }

  func testExactNamesAndLimit() {
    let latin = TableSort.none.selecting(4, from: columns, extending: false)
    let combining = TableSort.none.selecting(5, from: columns, extending: false)
    XCTAssertNotEqual(latin, combining)
    let both = latin.selecting(5, from: columns, extending: true)
    XCTAssertEqual(both.position(columns[4]), 0)
    XCTAssertEqual(both.position(columns[5]), 1)
    XCTAssertEqual(both.removing(columns[4]), combining)
    let six = columns.indices.reduce(TableSort.none) {
      $0.selecting($1, from: columns, extending: true)
    }
    XCTAssertEqual(six.terms.count, 5)
    XCTAssertNil(six.position(columns[4]))
    XCTAssertEqual(six.position(columns[5]), 4)
    XCTAssertEqual(six.position("id"), 0)
  }

  func testOrderBeforeWindowAndAfterFilter() throws {
    let names = ["id", "x` DESC, bad --"]
    for lite in [true, false] {
      let shape = TableShape(database: "main", table: "order", lite: lite, view: !lite)
      let filter = try TableFilter.make(
        text: "", rules: [.init("id", .atLeast, "7")],
        matchAny: false, columns: names, lite: lite)
      let plain = TablePreviewRequest(
        shape: shape, revision: 1, refresh: 1, offset: 200, limit: 100, filter: filter)
      var sorted = plain
      sorted.sort = TableSort.none.selecting(1, from: names, extending: false)
        .selecting(0, from: names, extending: true, ascending: false)
      XCTAssertNotEqual(plain, sorted)
      XCTAssertEqual(
        sorted.sql,
        "SELECT * FROM `main`.`order`" + filter.clause
          + " ORDER BY `x`` DESC, bad --` ASC, `id` DESC LIMIT 101 OFFSET 200")
      XCTAssertEqual(try sorted.page(["columns": names, "rows": Cells()]).request, sorted)
      sorted.sort = .none
      XCTAssertEqual(plain, sorted)
    }
  }
}
