import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class TypedRowTests: XCTestCase {
  let sample: Object = [
    "columns": ["k", "v", "b", "n", "r", "empty", "txt"],
    "rows": [["1", "1", "base64:YQBi", "base64:YQBi", "1", NSNull(), "base64:YQBi"]],
    "binaryCells": [[0, 2], [0, 3]],
    "sqliteTypes": ["itbtrnt"],
  ]
  func testStorageAndExport() throws {
    let short = TypedRows(
      ["rows": [["x"]], "columns": ["x", "y"], "binaryCells": []], lite: false)
    XCTAssertFalse(short.validWidth)
    XCTAssertTrue(short.rows.isEmpty)
    XCTAssertThrowsError(
      try SQL.export("SQL", ["k"], [["1"], ["1"]], table: "t", lite: true, typed: false))
    let typed = TypedRows(sample, lite: true)
    XCTAssertTrue(typed.reliable)
    let row = typed.rows[0]
    XCTAssertEqual(
      row.map { SQL.literal($0, lite: true) },
      ["1", "'1'", "X'610062'", "CAST(X'610062' AS TEXT)", "1.0", "NULL", "'base64:YQBi'"])
    let sql = try SQL.export(
      "SQL", sample.columns, typed.rows, table: "test", lite: true, typed: true)
    XCTAssertTrue(
      sql.contains("1, '1', X'610062', CAST(X'610062' AS TEXT), 1.0, NULL, 'base64:YQBi'"))
    for bad in ["", "x", "itbtrnu", "itbtrni", "itbtrntn", "itbtrtt", "itbtrnb"] {
      var page = sample
      page["sqliteTypes"] = [bad]
      XCTAssertFalse(TypedRows(page, lite: true).reliable, bad)
    }
    for bad in [[[0, 3]], [[0, 2], [0, 3], [0, 3]], [[0, 2], [0, 3], [1, 1]]] {
      var page = sample
      page["binaryCells"] = bad
      XCTAssertFalse(TypedRows(page, lite: true).reliable)
    }
    var page = sample
    page["sqliteTypes"] = nil
    XCTAssertFalse(TypedRows(page, lite: true).reliable)
    page["binaryCells"] = nil
    XCTAssertFalse(TypedRows(page, lite: false).reliable)
    XCTAssertFalse(
      TypedRows(
        ["columns": ["k"], "rows": [["1;DELETE"]], "binaryCells": [], "sqliteTypes": ["i"]],
        lite: true
      ).reliable)
    XCTAssertEqual(
      FieldValue.number(.integer(1)).replacing(.text("1;DELETE")).literal(lite: true), "'1;DELETE'")
  }

  func testFieldEditChecksOldValueWhenColumnLooksLikePrimaryKey() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let key = "é", column = "e\u{301}"
    let setup = "CREATE TABLE t (`\(key)` INTEGER PRIMARY KEY, `\(column)` TEXT); INSERT INTO t VALUES(1,'old');"
    XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
    let edit = FieldEdit(target: "t", column: column, lite: true, original: .text("old"),
      keys: [(key, .number(.integer(1)))], nullable: true, type: .text)
    let sql = try XCTUnwrap(edit.statement(.text("new")))
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 1)
    XCTAssertEqual(sqlite3_exec(db, "UPDATE t SET `\(column)`='concurrent'", nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 0)
  }

  func testStrictSQLiteMutation() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    func run(_ sql: String, _ expected: Int32, file: StaticString = #filePath, line: UInt = #line) {
      let code = sqlite3_exec(db, sql, nil, nil, nil)
      XCTAssertEqual(code, SQLITE_OK, String(cString: sqlite3_errmsg(db)), file: file, line: line)
      XCTAssertEqual(sqlite3_changes(db), expected, sql, file: file, line: line)
    }
    run(
      "CREATE TABLE t(k PRIMARY KEY, v TEXT COLLATE NOCASE); INSERT INTO t VALUES(1,'a'), ('1','a'), (X'610062','a'), (CAST(X'610062' AS TEXT),'a'), (1.5,'a'), (9223372036854775807,'a')",
      6)
    let row = TypedRows(sample, lite: true).rows[0]
    let keys =
      row.prefix(4).map(FieldValue.init) + [.number(.real(1.5)), .number(.integer(Int64.max))]
    let types = ["integer", "text", "blob", "text", "real", "integer"]
    for (index, key) in keys.enumerated() {
      let edit = FieldEdit(
        target: "t", column: "v", lite: true, original: .text("a"), keys: [("k", key)],
        nullable: true, type: .text)
      let sql = try XCTUnwrap(edit.statement(.text("changed\(index)")))
      run(sql, 1)
      run("UPDATE t SET v='A' WHERE typeof(k) = '\(types[index])' AND v = 'changed\(index)'", 1)
      run(sql, 0)
    }
    for key in keys {
      run("DELETE FROM t WHERE " + key.predicate("k", lite: true, indexed: true), 1)
    }
  }

  func testGeneratedColumnsAndSize() throws {
    for extra in ["STORED GENERATED", "VIRTUAL GENERATED", "PERSISTENT GENERATED"] {
      let rule = try XCTUnwrap(
        FieldRule(
          ["total", "decimal(9,2)", "NO", "", NSNull(), extra], primary: false, lite: false))
      XCTAssertTrue(rule.generated)
      XCTAssertFalse(rule.nullable)
    }
    XCTAssertEqual(
      FieldRule(
        ["updated", "timestamp", "YES", "", NSNull(), "DEFAULT_GENERATED"], primary: false,
        lite: false)?.generated, false)
    let edit = FieldEdit(
      target: "t", column: "b", lite: true, original: .text("old"),
      keys: [("k", .number(.integer(1)))], nullable: false, type: .binary)
    XCTAssertFalse(edit.fits(.binary(Data(repeating: 0, count: 4 << 20))))
    XCTAssertFalse(edit.fits(.text(String(repeating: "'", count: 4 << 20))))
    XCTAssertFalse(edit.fits(.binary(Data(repeating: 0, count: (4 << 20) - 512))))
    let largestBlob = ((4 << 20) - "base64:".utf8.count) / 4 * 3
    XCTAssertTrue(edit.fits(.binary(Data(repeating: 0, count: largestBlob))))
    XCTAssertFalse(edit.fits(.binary(Data(repeating: 0, count: largestBlob + 1))))
    XCTAssertTrue(edit.fits(.text(String(repeating: "a", count: (4 << 20) - 512))))
    for value: FieldValue in [
      .text("O'Neil"), .text("中文\\'"), .encodedText(Data([0])), .text("\0"), .binary(Data()), .null,
      .number(.real(1.5)),
    ] {
      for lite in [true, false] {
        XCTAssertEqual(
          value.literal(lite: lite).utf8.count, value.literalSize(lite: lite), value.raw)
      }
    }
  }
}
