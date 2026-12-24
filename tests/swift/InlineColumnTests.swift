import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class InlineColumnTests: XCTestCase {
  let mysql = TableShape(database: "sales", table: "x`y", lite: false, view: false)
  let sqlite = TableShape(database: "main", table: "orders", lite: true, view: false)
  let listing = """
    CREATE TABLE `x``y` (
      `id` bigint(20) unsigned NOT NULL AUTO_INCREMENT,
      `n``ame` varchar(80) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT 'a''b' COMMENT 'hi',
      `price` decimal(12,2) unsigned zerofill NOT NULL DEFAULT 0.00,
      `added` datetime(6) DEFAULT CURRENT_TIMESTAMP(6) ON UPDATE CURRENT_TIMESTAMP(6),
      `note` text DEFAULT NULL,
      `calc` int GENERATED ALWAYS AS ((`id` + 1)) STORED,
      PRIMARY KEY (`id`)
    ) ENGINE=InnoDB AUTO_INCREMENT=80;
    """
  var rows: Cells {
    [
      ["id", "bigint(20) unsigned", NSNull(), "NO", "PRI", NSNull(), "auto_increment", "", ""],
      ["n`ame", "varchar(80)", "utf8mb4_bin", "YES", "", "a'b", "", "", "hi"],
      ["price", "decimal(12,2) unsigned zerofill", NSNull(), "NO", "", "0.00", "", "", ""],
      [
        "added", "datetime(6)", NSNull(), "YES", "", "current_timestamp(6)",
        "on update current_timestamp(6)", "", "",
      ],
      ["note", "text", "utf8mb4_bin", "YES", "", NSNull(), "", "", ""],
      ["calc", "int", NSNull(), "YES", "", NSNull(), "STORED GENERATED", "", ""],
    ]
  }

  var liteRows: Cells {
    [
      ["id", "INTEGER", "NO", "PRI", NSNull(), ""],
      ["region", "TEXT", "YES", "", NSNull(), ""],
      ["customer", "TEXT", "NO", "", NSNull(), ""],
      ["copy", "TEXT", "YES", "", NSNull(), "VIRTUAL GENERATED"],
    ]
  }
  let liteDDL =
    "CREATE TABLE orders(id INTEGER PRIMARY KEY, region TEXT, customer TEXT NOT NULL, copy TEXT AS (region))"

  func testMultipleEditsPreserveTypesOptionsAndUntouchedAttributes() throws {
    let batch = try XCTUnwrap(InlineColumns(mysql, rows: rows, ddl: listing))
    XCTAssertFalse(batch.supports(0, .nullable))
    XCTAssertFalse(batch.supports(0, .defaultValue))
    XCTAssertTrue(batch.set(1, .name, "buyer`label"))
    XCTAssertTrue(batch.set(1, .type, "varchar(155)"))
    XCTAssertTrue(batch.set(1, .comment, "客户's name"))
    XCTAssertTrue(batch.set(2, .type, "DECIMAL(16,2)"))
    XCTAssertTrue(batch.set(3, .comment, "created"))
    XCTAssertTrue(batch.set(0, .name, "new_id"))
    XCTAssertEqual(batch.count, 4)
    XCTAssertEqual(
      try batch.sql(),
      """
      ALTER TABLE `sales`.`x``y`
        CHANGE COLUMN `id` `new_id` bigint(20) unsigned NOT NULL AUTO_INCREMENT,
        CHANGE COLUMN `n``ame` `buyer``label` VARCHAR(155) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin DEFAULT 'a''b' COMMENT '客户''s name',
        MODIFY COLUMN `price` DECIMAL(16,2) unsigned zerofill NOT NULL DEFAULT 0.00,
        MODIFY COLUMN `added` datetime(6) DEFAULT CURRENT_TIMESTAMP(6) ON UPDATE CURRENT_TIMESTAMP(6) COMMENT 'created';
      """)
    XCTAssertTrue(batch.display(2, .type).contains("unsigned zerofill"))
    let snapshot = batch.generation
    batch.revertCell(1, .type)
    XCTAssertGreaterThan(batch.generation, snapshot)
    XCTAssertTrue(batch.changed(1))
    XCTAssertFalse(batch.changed(1, .type))
    batch.revert(1)
    XCTAssertFalse(batch.changed(1))
    XCTAssertFalse(try batch.sql().contains("buyer"))
    batch.revert()
    XCTAssertFalse(batch.hasChanges)
    XCTAssertThrowsError(try batch.sql())
  }

  func testNoDefaultNullEmptyStringAndTextAreDistinct() throws {
    let batch = try XCTUnwrap(InlineColumns(mysql, rows: rows, ddl: listing))
    XCTAssertEqual(batch.display(4, .defaultValue), "NULL")
    for (input, output) in [
      ("", ""), ("NULL", " DEFAULT NULL"), ("''", " DEFAULT ''"),
      ("'NULL'", " DEFAULT 'NULL'"), ("It's", " DEFAULT 'It''s'"),
    ] {
      batch.set(1, .defaultValue, input)
      XCTAssertTrue(try batch.sql().hasSuffix("utf8mb4_bin" + output + " COMMENT 'hi';"))
    }
    batch.revert()
    batch.set(4, .nullable, "NO")
    XCTAssertThrowsError(try batch.sql())
    batch.set(4, .defaultValue, "")
    XCTAssertTrue(try batch.sql().hasSuffix("`note` text NOT NULL;"))
    batch.set(4, .defaultValue, "'oops")
    XCTAssertThrowsError(try batch.sql())
    batch.set(4, .defaultValue, "CURRENT_TIMESTAMP")
    XCTAssertThrowsError(try batch.sql())
    batch.set(4, .defaultValue, "O'Brien\\x")
    XCTAssertThrowsError(try batch.sql())
  }

  func testCollisionInvalidTypeAndUnsafeChanges() throws {
    let batch = try XCTUnwrap(InlineColumns(mysql, rows: rows, ddl: listing))
    for name in [
      "  ", "ID", "added", "nul\0", "line\nbreak", "trailing ", String(repeating: "列", count: 65),
    ] {
      batch.set(1, .name, name)
      XCTAssertThrowsError(try batch.sql())
    }
    batch.set(1, .name, "price")
    batch.set(2, .name, "n`ame")
    XCTAssertThrowsError(try batch.sql())
    batch.set(1, .name, "same")
    batch.set(2, .name, "SAME")
    XCTAssertThrowsError(try batch.sql())
    batch.revert()
    for input in ["INT, DROP COLUMN `added`", "TEXT; DELETE FROM t", "JSON", "DECIMAL(88,1)"] {
      batch.set(2, .type, input)
      XCTAssertThrowsError(try batch.sql())
    }
    batch.set(2, .type, "decimal(12,2)")
    XCTAssertFalse(batch.hasChanges)
    batch.set(1, .type, "INT")
    XCTAssertThrowsError(try batch.sql())
    XCTAssertFalse(batch.set(1, .nullable, "other"))
    XCTAssertFalse(batch.set(5, .type, "INT"))
    XCTAssertFalse(batch.set(5, .comment, "new"))
    batch.revert()
    batch.set(5, .name, "computed")
    XCTAssertTrue(try batch.sql().contains("RENAME COLUMN `calc` TO `computed`"))
    XCTAssertFalse(batch.set(999, .name, "missing"))
  }

  func testSQLiteGatesAndUnsupportedObjects() throws {
    for version in ["", "3.52.99", "3.53", "unknown", "3.5.4"] {
      let b = try XCTUnwrap(
        InlineColumns(sqlite, rows: liteRows, ddl: liteDDL, sqliteVersion: version))
      XCTAssertTrue(b.supports(1, .name))
      XCTAssertFalse(b.supports(1, .nullable))
      XCTAssertFalse(b.supports(1, .defaultValue))
      XCTAssertFalse(b.supports(1, .type))
    }
    let v = TableShape(database: "main", table: "orders", lite: true, view: true)
    XCTAssertNil(InlineColumns(v, rows: liteRows, ddl: "CREATE VIEW orders AS SELECT 1"))
    XCTAssertNil(
      InlineColumns(sqlite, rows: liteRows, ddl: "CREATE VIRTUAL TABLE orders USING fts5(a)"))
    XCTAssertNil(InlineColumns(sqlite, rows: [["short"]], ddl: liteDDL))
    XCTAssertNil(InlineColumns(mysql, rows: [rows[1], rows[1]], ddl: listing))
    XCTAssertEqual(InlineColumns.Field.forColumn(3, lite: false), .nullable)
    XCTAssertNil(InlineColumns.Field.forColumn(4, lite: false))
    XCTAssertEqual(InlineColumns.Field.forColumn(2, lite: true), .nullable)
    XCTAssertNil(InlineColumns.Field.forColumn(3, lite: true))
  }

  func testSQLiteRoundTripInMemory() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    func run(_ statement: String, file: StaticString = #filePath, line: UInt = #line) {
      let rc = sqlite3_exec(db, statement, nil, nil, nil)
      XCTAssertEqual(rc, SQLITE_OK, String(cString: sqlite3_errmsg(db)), file: file, line: line)
    }
    func first(_ sql: String) throws -> [String] {
      var stmt: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
        throw PierError(String(cString: sqlite3_errmsg(db)))
      }
      defer { sqlite3_finalize(stmt) }
      XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
      return (0..<sqlite3_column_count(stmt)).map { String(cString: sqlite3_column_text(stmt, $0)) }
    }
    run(liteDDL)
    run("INSERT INTO orders(region,customer) VALUES ('HK','Kelly')")
    let header = try first(sqlite.query(4))
    let b = try XCTUnwrap(
      InlineColumns(sqlite, rows: liteRows, ddl: header[0], sqliteVersion: header[1]))
    XCTAssertFalse(b.supports(0, .nullable))
    XCTAssertFalse(b.supports(3, .nullable))
    b.set(1, .name, "地`区")
    let supported = sqlite3_libversion_number() >= 3_053_000
    XCTAssertEqual(b.set(1, .nullable, "NO"), supported)
    XCTAssertEqual(b.set(2, .nullable, "YES"), supported)
    let sql = try b.sql()
    XCTAssertEqual(try first("SELECT region FROM orders"), ["HK"])
    run(sql)
    XCTAssertEqual(try first("SELECT `地``区`, customer, copy FROM orders"), ["HK", "Kelly", "HK"])
    if supported {
      XCTAssertEqual(
        try first("SELECT `notnull` FROM pragma_table_xinfo('orders') WHERE name='地`区'"), ["1"])
      XCTAssertEqual(
        try first("SELECT `notnull` FROM pragma_table_xinfo('orders') WHERE name='customer'"), ["0"]
      )
    }
  }
}

extension InlineColumnTests {
  func testEditedCopyAndExplicitTimestampPrecision() throws {
    let batch = try XCTUnwrap(InlineColumns(mysql, rows: rows, ddl: listing))
    XCTAssertTrue(batch.set(1, .name, "renamed"))
    XCTAssertEqual(batch.copyValue(1, index: 0, original: rows[1][0]) as? String, "renamed")
    batch.revertCell(1, .name)
    XCTAssertEqual(batch.copyValue(1, index: 0, original: rows[1][0]) as? String, "n`ame")
    XCTAssertTrue(batch.set(3, .defaultValue, "CURRENT_TIMESTAMP"))
    XCTAssertThrowsError(try batch.sql())
    XCTAssertTrue(batch.set(3, .defaultValue, "CURRENT_TIMESTAMP(3)"))
    XCTAssertThrowsError(try batch.sql())
    XCTAssertTrue(batch.set(3, .defaultValue, "current_timestamp(6)"))
    XCTAssertTrue(batch.set(3, .comment, "x"))
    XCTAssertTrue(
      try batch.sql().contains("DEFAULT CURRENT_TIMESTAMP(6) ON UPDATE CURRENT_TIMESTAMP(6)"))
  }

  func testLeadingCombiningMarkIsNotPartOfTheQuote() throws {
    let mark = "\u{301}abc"
    let source = listing.replacingOccurrences(of: "COMMENT 'hi'", with: "COMMENT '\(mark)'")
    var fields = rows
    fields[1][8] = mark
    let batch = try XCTUnwrap(InlineColumns(mysql, rows: fields, ddl: source))
    XCTAssertTrue(batch.set(1, .defaultValue, "'\(mark)'"))
    let updated = try batch.sql()
    XCTAssertTrue(updated.contains("DEFAULT '\(mark)' COMMENT '\(mark)'"), updated)
  }

  func testBatchSizeIsCheckedBeforeOpeningTheSQLiteDraft() throws {
    let fields: Cells = (0...126).map { ["f\($0)", "TEXT", "YES", "", NSNull(), ""] }
    let batch = try XCTUnwrap(
      InlineColumns(
        sqlite, rows: fields,
        ddl: "CREATE TABLE orders("
          + fields.map { cellText($0[0]) + " TEXT" }.joined(separator: ",") + ")"))
    for i in 0..<126 { XCTAssertTrue(batch.set(i, .name, "r\(i)")) }
    let text = try batch.sql()
    XCTAssertTrue(text.contains("BEGIN IMMEDIATE;"))
    XCTAssertTrue(text.hasSuffix("COMMIT;"))
    XCTAssertEqual(SQLScript(text, lite: true).statements.count, 128)
    XCTAssertTrue(batch.set(126, .name, "r126"))
    XCTAssertThrowsError(try batch.sql())
  }

  func testFailedSecondAlterCanRollBackFirstRename() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let draft = try XCTUnwrap(InlineColumns(sqlite, rows: liteRows, ddl: liteDDL))
    XCTAssertTrue(draft.set(1, .name, "new_region"))
    XCTAssertTrue(draft.set(2, .name, "new_customer"))
    // The second column has disappeared since the preview.
    XCTAssertEqual(
      sqlite3_exec(db, "CREATE TABLE orders(id INTEGER, region TEXT)", nil, nil, nil), SQLITE_OK)
    XCTAssertNotEqual(sqlite3_exec(db, try draft.sql(), nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_get_autocommit(db), 0)
    XCTAssertEqual(sqlite3_exec(db, "SELECT new_region FROM orders", nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_exec(db, "ROLLBACK", nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_exec(db, "SELECT region FROM orders", nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_get_autocommit(db), 1)
  }
}
