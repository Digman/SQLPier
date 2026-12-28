import Foundation
import XCTest

@testable import SQLPier

final class TableOptionsTests: XCTestCase {
  private let table = TableShape(database: "shop", table: "order`s", lite: false, view: false)
  private var server: MySQLCatalog {
    try! MySQLCatalog(rows: [
      ["engine", "InnoDB", "DEFAULT", NSNull()], ["engine", "MyISAM", "YES", NSNull()],
      ["engine", "Bad;--", "YES", NSNull()], ["engine", "Skip", "NO", NSNull()],
      ["encoding", "utf8mb4", "utf8mb4_general_ci", "Yes"],
      ["encoding", "utf8mb4", "utf8mb4_bin", ""], ["encoding", "latin1", "latin1_bin", ""],
      ["encoding", "latin1", "latin1_swedish_ci", "YES"],
      ["encoding", "bad col", "invalid", "YES"],
      ["encoding", "bad", "collate;DROP", "YES"],
      ["encoding", "binary", "binary", "Yes"],
      ["database", "utf8mb4", "utf8mb4_general_ci", NSNull()],
    ])
  }
  private var fixture: Cells {
    [
      [
        "InnoDB", "utf8mb4", "utf8mb4_general_ci", "Dynamic", "38", "John's orders",
        "avg_row_length=304 max_rows=999 min_rows=55",
      ]
    ]
  }
  func testCatalogAndCurrentValues() throws {
    let c = server
    XCTAssertEqual(c.charsets, ["latin1", "utf8mb4"])
    XCTAssertEqual(c.engines, ["InnoDB", "MyISAM"])
    XCTAssertEqual(c.defaults["utf8mb4"], "utf8mb4_general_ci")
    XCTAssertEqual(c.charset(for: "utf8mb4_bin"), "utf8mb4")
    XCTAssertEqual(
      c.database, CharacterOptions(charset: "utf8mb4", collation: "utf8mb4_general_ci"))
    let old = try TableOptions.existing(fixture, server: c)
    XCTAssertEqual(old.nextID, "38")
    XCTAssertEqual(old.average, "304")
    XCTAssertEqual(old.maximum, "999")
    XCTAssertEqual(old.format, "DYNAMIC")
    XCTAssertEqual(old.comment, "John's orders")
    XCTAssertThrowsError(try TableOptions.existing(fixture + fixture, server: c))
    XCTAssertThrowsError(try MySQLCatalog(rows: []))
    XCTAssertTrue(MySQLCatalog.query("a'b").contains("'a''b'"))
    XCTAssertTrue(
      TableOptions.query(table).contains("TABLE_SCHEMA='shop' AND t.TABLE_NAME='order`s'"))
  }
  func testAlterDoesNotConvertImplicitly() throws {
    let c = server
    let old = try TableOptions.existing(fixture, server: c)
    var next = old
    XCTAssertThrowsError(try next.alter(table, server: c, original: old, convert: false))
    next.comment = ""
    let clear = try next.alter(table, server: c, original: old, convert: false)
    XCTAssertEqual(clear, "ALTER TABLE `shop`.`order``s`\n    COMMENT='';")
    next = old
    next.encoding = CharacterOptions(charset: "latin1", collation: "latin1_bin")
    let ordinary = try next.alter(table, server: c, original: old, convert: false)
    XCTAssertTrue(ordinary.hasSuffix("DEFAULT CHARACTER SET latin1 COLLATE latin1_bin;"))
    XCTAssertFalse(ordinary.contains("CONVERT"))
    let convert = try next.alter(table, server: c, original: old, convert: true)
    XCTAssertTrue(convert.hasSuffix("CONVERT TO CHARACTER SET latin1 COLLATE latin1_bin;"))
    XCTAssertFalse(convert.contains("AUTO_INCREMENT"))
    next.encoding.collation = "utf8mb4_bin"
    XCTAssertThrowsError(try next.alter(table, server: c, original: old, convert: false))
    next = old
    next.format = ""
    next.nextID = "150"
    next.comment = "O'Neil"
    XCTAssertEqual(
      try next.clauses(server: c, original: old),
      ["ROW_FORMAT=DEFAULT", "COMMENT='O''Neil'", "AUTO_INCREMENT=150"])
  }
  func testInvalidInputIsNotSQL() throws {
    let c = server
    var options = TableOptions()
    for invalid in ["0", "-5", "", "5+7", "1; DROP TABLE t", "18446744073709551616", " 8"]
    where !invalid.isEmpty {
      options.nextID = invalid
      XCTAssertThrowsError(try options.clauses(server: c))
    }
    options = TableOptions(engine: "InnoDB, DROP COLUMN `price`")
    XCTAssertThrowsError(try options.clauses(server: c))
    options = TableOptions(minimum: "51", maximum: "40")
    XCTAssertThrowsError(try options.clauses(server: c))
    options = TableOptions(engine: "InnoDB", format: "FIXED")
    XCTAssertThrowsError(try options.clauses(server: c))
    options = TableOptions(checksum: "1;SELECT")
    XCTAssertThrowsError(try options.clauses(server: c))
    options = TableOptions(comment: "\\'hi")
    XCTAssertEqual(try options.clauses(server: c), ["COMMENT='\\\\''hi'"])
    XCTAssertEqual(try ColumnDraft.literal("\\\u{301}'", lite: false), "'\\\\\u{301}'''")
    XCTAssertThrowsError(try ColumnDraft.literal("bad\0text", lite: false))
    XCTAssertTrue(SQL.literal("\\\u{301}'", lite: false).hasPrefix("CONVERT(X'"))
    XCTAssertEqual(SQL.literal("'\u{301}", lite: false), "'''\u{301}'")
  }
  func testCreateAndInherit() throws {
    let c = server
    let key = ColumnDraft(name: "id", type: "INT", primary: true, automatic: true, unsigned: true)
    let text = ColumnDraft(
      name: "title", type: "VARCHAR(90)",
      encoding: .init(charset: "utf8mb4", collation: "utf8mb4_bin"), comment: "a'b")
    let opt = TableOptions(
      engine: "InnoDB", encoding: c.database, comment: "Catalog", format: "DYNAMIC", nextID: "100")
    let sql = try ColumnDraft.create(
      database: "shop", name: "demo", columns: [key, text], lite: false, options: opt, server: c)
    XCTAssertTrue(sql.contains("`id` INT UNSIGNED NOT NULL AUTO_INCREMENT"))
    XCTAssertTrue(
      sql.contains("`title` VARCHAR(90) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin COMMENT 'a''b'"))
    XCTAssertTrue(
      sql.hasSuffix(
        "ENGINE=InnoDB DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci ROW_FORMAT=DYNAMIC COMMENT='Catalog' AUTO_INCREMENT=100;"
      ))
    let inherit = try ColumnDraft.create(
      database: "shop", name: "demo", columns: [key], lite: false)
    XCTAssertFalse(inherit.contains("CHARACTER SET"))
    XCTAssertFalse(inherit.contains("ENGINE="))
    var wrong = text
    wrong.type = "INT"
    XCTAssertThrowsError(
      try ColumnDraft.create(
        database: "shop", name: "demo", columns: [wrong], lite: false, server: c))
    XCTAssertThrowsError(
      try ColumnDraft.create(
        database: "shop", name: "demo", columns: [text], lite: false, options: opt, server: c))
    let lite = try ColumnDraft.create(
      database: "main", name: "demo", columns: [text], lite: true, options: opt, server: c)
    XCTAssertFalse(lite.contains("ENGINE"))
    XCTAssertFalse(lite.contains("COLLATE"))
  }
  func testModifyPreservesOtherAttributes() throws {
    let c = server
    let raw =
      "varchar(64) CHARACTER SET latin1 COLLATE latin1_bin NOT NULL DEFAULT 'a''b' COMMENT 'do not edit COLLATE; x'"
    let field = try XCTUnwrap(MySQLColumn(raw))
    XCTAssertTrue(MySQLColumn.singleDefinition(raw))
    let attrs = try XCTUnwrap(field.attributes)
    XCTAssertEqual(attrs.value, "a'b")
    XCTAssertTrue(attrs.required)
    XCTAssertEqual(attrs.comment, "do not edit COLLATE; x")
    XCTAssertEqual(
      try field.encoded(.init(), c),
      "varchar(64) NOT NULL DEFAULT 'a''b' COMMENT 'do not edit COLLATE; x'")
    XCTAssertEqual(
      try field.encoded(c.database, c),
      "varchar(64) CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci NOT NULL DEFAULT 'a''b' COMMENT 'do not edit COLLATE; x'"
    )
    XCTAssertEqual(
      try attrs.render(
        required: true, kind: 1, value: attrs.value, comment: attrs.comment, spec: field.type),
      field.tail)
    let timestamp = try XCTUnwrap(
      MySQLColumn(
        "timestamp(3) NOT NULL DEFAULT current_timestamp(3) ON UPDATE current_timestamp(3)")?
        .attributes)
    XCTAssertEqual(
      try timestamp.render(
        required: true, kind: 3, value: "", comment: "clock", spec: "timestamp(3)"),
      " NOT NULL DEFAULT current_timestamp(3) ON UPDATE current_timestamp(3) COMMENT 'clock'")
    let generated = try XCTUnwrap(
      MySQLColumn("varchar(30) GENERATED ALWAYS AS (concat(`a`,`b`)) STORED"))
    XCTAssertNil(generated.attributes)
    XCTAssertTrue(
      try generated.encoded(c.database, c).hasSuffix(
        " GENERATED ALWAYS AS (concat(`a`,`b`)) STORED"))
    let e = try XCTUnwrap(MySQLColumn("enum('A','B, C','a''b') DEFAULT 'A'"))
    XCTAssertEqual(e.type, "enum('A','B, C','a''b')")
    XCTAssertTrue(MySQLColumn.singleDefinition(e.type))
    for invalid in [
      "TEXT;SELECT 1", "TEXT, DROP COLUMN x", "TEXT # foo", "VARCHAR(12", "TEXT DEFAULT 'bad",
      "TEXT /* comment */",
    ] {
      XCTAssertFalse(MySQLColumn.singleDefinition(invalid))
    }
  }
}
