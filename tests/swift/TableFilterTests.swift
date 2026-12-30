import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class TableFilterTests: XCTestCase {
  private let columns = ["id", "a`b", "tag"]
  private func make(
    _ text: String = "", _ rules: [TableFilter.Rule] = [], any: Bool = false,
    lite: Bool = true
  ) throws -> TableFilter {
    try .make(text: text, rules: rules, matchAny: any, columns: columns, lite: lite)
  }

  /// Execute the generated predicate against literal rows without a file or schema changes.
  private func rows(_ filter: TableFilter) throws -> [Int] {
    let sql = """
      WITH fixture(k,v,t) AS (VALUES
        (1, NULL, 'A'), (2, '', 'B'), (3, 'a%_!b', 'A'),
        (4, 'aXY!b', 'C'), (5, 'O''Brien', 'B'), (6, 'dir\\sub', 'B'), (7, '中文', 'A'),
        (8, 'NULL', 'C'), (9, 'é', 'C'), (10, 'e\u{301}', 'C'), (11, '  ', 'A'))
        SELECT id FROM (SELECT CAST(k AS INTEGER) AS id, v AS `a``b`, t AS tag FROM fixture)
        \(filter.clause) ORDER BY id
      """
    return try ids(sql)
  }

  private func ids(_ sql: String) throws -> [Int] {
    var db: OpaquePointer?
    var statement: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      throw PierError(String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(statement) }
    XCTAssertEqual(sqlite3_stmt_readonly(statement), 1)
    var result = [Int]()
    var rc = sqlite3_step(statement)
    while rc == SQLITE_ROW {
      result.append(Int(sqlite3_column_int64(statement, 0)))
      rc = sqlite3_step(statement)
    }
    XCTAssertEqual(rc, SQLITE_DONE)
    return result
  }

  func testLiteralTextAcrossColumns() throws {
    XCTAssertEqual(try rows(make("%_!")), [3])
    XCTAssertEqual(try rows(make("dir\\sub")), [6])
    XCTAssertEqual(try rows(make("O'Brien")), [5])
    XCTAssertEqual(try rows(make("中文")), [7])
    XCTAssertEqual(try rows(make("10")), [10])
    XCTAssertEqual(try rows(make("  ")), [11])
    XCTAssertEqual(try rows(make("' OR 1=1 --")), [])
    XCTAssertEqual(try rows(make("", [.init("a`b", .equal, "x'; SELECT 1;--")])), [])
    XCTAssertEqual(try rows(make("", [.init("a`b", .prefix, "a%")])), [3])
    XCTAssertEqual(try rows(make("", [.init("a`b", .suffix, "!b")])), [3, 4])
    XCTAssertEqual(try rows(make("", [.init("a`b", .contains, "_")])), [3])
  }

  func testNullEmptyAndTextAreDistinct() throws {
    XCTAssertEqual(try rows(make("", [.init("a`b", .empty)])), [2])
    XCTAssertEqual(try rows(make("", [.init("a`b", .notEmpty)])), Array(3...11))
    XCTAssertEqual(try rows(make("", [.init("a`b", .isNull)])), [1])
    XCTAssertEqual(try rows(make("", [.init("a`b", .notNull)])), Array(2...11))
    XCTAssertEqual(try rows(make("", [.init("a`b", .equal, "NULL")])), [8])
    XCTAssertEqual(
      try rows(make("", [.init("a`b", .different, "NULL")])), [2, 3, 4, 5, 6, 7, 9, 10, 11])
  }

  func testCurrentCellKeepsSQLiteStorageTypeWithoutColumnAffinity() throws {
    func match(_ operand: FieldValue, _ op: RowCondition = .equal) throws -> [Int] {
      let filter = try make("", [.init("tag", op, operand: operand)])
      return try ids("""
        WITH fixture(id,tag) AS (VALUES
          (1,7), (2,'7'), (3,'007'), (4,7.5), (5,NULL), (6,-9223372036854775808))
        SELECT id FROM fixture \(filter.clause) ORDER BY id
        """)
    }
    XCTAssertEqual(try match(.number(.integer(7))), [1])
    XCTAssertEqual(try match(.text("7")), [2])
    XCTAssertEqual(try match(.text("007")), [3])
    XCTAssertEqual(try match(.number(.real(7.5))), [4])
    XCTAssertEqual(try match(.number(.integer(.min))), [6])
    XCTAssertEqual(try match(.number(.real(7.5)), .less), [1, 6])
    XCTAssertEqual(try match(.null, .isNull), [5])
    let number = TableFilter.Rule("tag", .equal, operand: .number(.integer(7)))
    XCTAssertNotEqual(try make("", [number]), try make("", [.init("tag", .equal, "7")]))
    XCTAssertEqual(try make("", [number], lite: false).clause, " WHERE (`tag` = '7')")
  }

  func testJoinModeOnlyChangesAGroupOfMultipleRules() throws {
    let single = [TableFilter.Rule("tag", .equal, "A")]
    XCTAssertEqual(try make("A", any: true), try make("A"))
    XCTAssertEqual(try make("", single, any: true), try make("", single))
    let pair = single + [.init("id", .greater, "4")]
    XCTAssertNotEqual(try make("", pair, any: true), try make("", pair))
  }

  func testGroupsAndNumericComparisons() throws {
    let group = [TableFilter.Rule("id", .greater, "4"), .init("id", .atMost, "7")]
    XCTAssertEqual(try rows(make("", group)), [5, 6, 7])
    let any = [TableFilter.Rule("id", .less, "4"), .init("id", .atLeast, "9")]
    XCTAssertEqual(try rows(make("", any, any: true)), [1, 2, 3, 9, 10, 11])
    XCTAssertEqual(try rows(make("A", any, any: true)), [1, 3, 11])
    XCTAssertEqual(try rows(make("A", any)), [])
  }

  func testCacheIdentityAndReadOnlyPaging() throws {
    let shape = TableShape(database: "d", table: "or`ders", lite: false, view: true)
    var request = TablePreviewRequest(
      shape: shape, revision: 8, refresh: 1, offset: 500, limit: 250)
    let original = request
    request.filter = try make(
      "", [.init("a`b", .equal, "O'Brien"), .init("id", .notNull)], lite: false)
    XCTAssertNotEqual(request, original)
    XCTAssertEqual(
      request.sql,
      "SELECT * FROM `d`.`or``ders` WHERE (`a``b` = 'O''Brien' AND `id` IS NOT NULL) LIMIT 251 OFFSET 500"
    )
    let mysql = try make("dir\\sub", lite: false)
    XCTAssertTrue(mysql.clause.contains("CAST(`a``b` AS CHAR) LIKE CAST(X'"))
    XCTAssertFalse(mysql.clause.contains("\\"))
    XCTAssertTrue(try make("!%_", lite: false).clause.contains("LIKE '%!!!%!_%' ESCAPE '!'"))
    XCTAssertEqual(try make(), .none)
    XCTAssertNotEqual(try make("é"), try make("e\u{301}"))
    XCTAssertEqual(try rows(make("é")), [9])
    XCTAssertEqual(try rows(make("e\u{301}")), [10])
  }

  func testChangingOrClearingFilterDiscardsPreviousPageCursor() throws {
    let fields: Cells = [
      ["id", "INTEGER", "1", "PRI", NSNull()],
      ["tag", "TEXT", "0", "", NSNull()],
    ]
    let shape = TableShape(database: "main", table: "items", lite: true, view: false)
    let active = try make("", [.init("tag", .equal, "A")])
    var second = TablePreviewRequest(
      shape: shape, revision: 1, refresh: 0, offset: 100, limit: 100, filter: active)
    second.navigation = TableNavigation.make(second, fields: fields, from: nil)
    let page = try second.page([
      "columns": ["id", "tag"], "rows": [[SQLiteNumber.integer(101), "A"]] as Cells,
      "typed": true,
    ])

    // Going back and applying a new filter both request offset zero.
    var first = TablePreviewRequest(
      shape: shape, revision: 1, refresh: 0, offset: 0, limit: 100, filter: active)
    let back = try XCTUnwrap(TableNavigation.make(first, fields: fields, from: page))
    XCTAssertTrue(back.backwards)
    XCTAssertNotNil(back.predicate)

    for filter in [try make("", [.init("tag", .equal, "B")]), TableFilter.none] {
      first.filter = filter
      first.navigation = TableNavigation.make(first, fields: fields, from: page)
      let navigation = try XCTUnwrap(first.navigation)
      XCTAssertNil(navigation.predicate)
      XCTAssertFalse(navigation.backwards)
      XCTAssertEqual(first.sql, "SELECT * FROM `main`.`items`" + filter.clause
        + " ORDER BY `id` ASC LIMIT 101 OFFSET 0")
    }
  }

  func testUnknownColumnsAndUnsafePatternsAreRejected() throws {
    XCTAssertThrowsError(try make("", [.init("other", .equal, "1")]))
    XCTAssertThrowsError(try make("a\0b"))
    XCTAssertThrowsError(try make("", [.init("id", .contains, "")]))
    XCTAssertThrowsError(
      try TableFilter.make(text: "x", rules: [], matchAny: false, columns: [], lite: true))
    XCTAssertThrowsError(
      try TableFilter.make(
        text: String(repeating: "x", count: 8192), rules: [],
        matchAny: false, columns: (1...1100).map { "c\($0)" }, lite: false))
  }

  func testWideTablePredicateStaysWithinSQLiteExpressionDepth() throws {
    let filter = try TableFilter.make(
      text: "中文", rules: [], matchAny: false,
      columns: Array(repeating: "tag", count: 1200) + ["a`b"], lite: true)
    XCTAssertEqual(try rows(filter), [7])
  }
}
