import Foundation
import XCTest

@testable import SQLPier

final class TableInfoTests: XCTestCase {
  private let mysql = TableShape(database: "db`a", table: "t'1", lite: false, view: false)
  private let sqlite = TableShape(database: "main", table: "t'1", lite: true, view: false)
  private let keys = ["Non_unique", "Column_name", "Key_name", "Seq_in_index", "Index_type", "Sub_part", "Collation", "Expression"]
  private let liteKeys = ["name", "unique", "seqno", "name", "origin", "partial", "sql", "desc", "coll"]

  func testInformationQueriesAreReadOnlyAndObjectScoped() throws {
    XCTAssertEqual(InfoSection.fields.query(mysql), "SHOW FULL COLUMNS FROM `db``a`.`t'1`")
    XCTAssertEqual(InfoSection.indexes.query(mysql), "SHOW INDEX FROM `db``a`.`t'1`")
    XCTAssertTrue(try XCTUnwrap(InfoSection.comment.query(mysql)).contains("TABLE_NAME='t''1'"))
    XCTAssertTrue(try XCTUnwrap(InfoSection.references.query(sqlite)).contains("'t''1'"))
    XCTAssertNil(InfoSection.comment.query(sqlite))
    for lite in [true, false] {
      let view = TableShape(database: "main", table: "v", lite: lite, view: true)
      XCTAssertEqual(InfoSection.allCases.filter { $0.query(view) != nil }, [.fields, .ddl])
    }
    let id = InfoTarget(connection: "one", revision: 1, refresh: 2, shape: mysql)
    XCTAssertNotEqual(id, InfoTarget(connection: "two", revision: 1, refresh: 2, shape: mysql))
    XCTAssertNotEqual(id, InfoTarget(connection: "one", revision: 2, refresh: 2, shape: mysql))
    XCTAssertNotEqual(id, InfoTarget(connection: "one", revision: 1, refresh: 3, shape: mysql))
    let view = TableShape(database: mysql.database, table: mysql.table, lite: false, view: true)
    XCTAssertNotEqual(id, InfoTarget(connection: "one", revision: 1, refresh: 2, shape: view))
  }

  func testIndexOrderNamesPrefixesExpressionsAndDirection() throws {
    var info = TableInfo(shape: mysql)
    let empty = NSNull()
    let rows: Cells = [
      ["1", "added", "ix", "2", "BTREE", empty, "D", empty],
      ["0", "id", "PRIMARY", "1", "BTREE", empty, "A", empty],
      ["1", "a`b", "ix", "1", "BTREE", "12", "A", empty],
      ["1", empty, "é", "1", "BTREE", empty, "A", "lower(`city`)"],
      ["0", "code", "e\u{301}", "1", "HASH", empty, empty, empty],
    ]
    try info.accept(["columns": keys, "rows": rows] as Object, for: .indexes)
    XCTAssertEqual(info.indexes.count, 4)
    XCTAssertEqual(info.indexes[0].list, "`a``b`(12), `added` DESC")
    XCTAssertEqual(info.indexes[0].columnList, "`a``b`, `added`")
    XCTAssertEqual(info.indexes[1].kind, L("index.primary"))
    XCTAssertNil(info.indexes[2].columnList)
    XCTAssertEqual(info.indexes[2].list, "lower(`city`)")
    XCTAssertEqual(info.indexes[3].method, "HASH")
    XCTAssertEqual(info.indexes[3].kind, L("index.unique"))
  }

  func testTruncatedAndMalformedAreNotEmpty() throws {
    let row: [Any] = ["1", "n", "idx", "1", "BTREE", NSNull(), "A", NSNull()]
    for value in [["columns": keys, "rows": [row], "truncated": true] as Object,
                  ["columns": keys, "rows": [row, row]], ["columns": keys, "rows": [["short"]]],
                  ["columns": ["wrong"], "rows": Cells()], ["columns": keys, "rows": [Array(row.prefix(3)) + ["2"] + row.dropFirst(4)]]] {
      var info = TableInfo(shape: mysql)
      XCTAssertThrowsError(try info.accept(value, for: .indexes))
      XCTAssertFalse(info.loaded.contains(.indexes))
    }
    var info = TableInfo(shape: mysql)
    try info.accept(["columns": keys, "rows": Cells()] as Object, for: .indexes)
    XCTAssertTrue(info.loaded.contains(.indexes))
    XCTAssertTrue(info.indexes.isEmpty)
  }

  func testSQLiteColumnNamesAreSingleTokens() throws {
    var info = TableInfo(shape: sqlite)
    let ddl = #"CREATE TABLE t (a TEXT, "a TEXT" INT, "x""y", [a b] BLOB, 'it''s' REAL)"#
    try info.accept(["columns": ["sql"], "rows": [[ddl]]] as Object, for: .ddl)
    XCTAssertEqual(info.columnDefinition("a"), "a TEXT")
    XCTAssertEqual(info.columnDefinition("a TEXT"), #""a TEXT" INT"#)
    XCTAssertEqual(info.columnDefinition("x\"y"), #""x""y""#)
    XCTAssertEqual(info.columnDefinition("a b"), "[a b] BLOB")
    XCTAssertEqual(info.columnDefinition("it's"), "'it''s' REAL")
    XCTAssertNil(info.columnDefinition("a T"))
    let names = "CREATE TABLE t (a\u{a0}b TEXT, \u{a0}a INT, [col] [DOUBLE] PRECISION)"
    try info.accept(["columns": ["sql"], "rows": [[names]]] as Object, for: .ddl)
    XCTAssertEqual(info.columnDefinition("a\u{a0}b"), "a\u{a0}b TEXT")
    XCTAssertEqual(info.columnDefinition("\u{a0}a"), "\u{a0}a INT")
    XCTAssertNil(info.columnDefinition("a"))
    XCTAssertNil(info.columnDefinition("col] [DOUBLE"))
  }

  func testSQLiteDeclarationsAndCompositeReferences() throws {
    let sql = "CREATE INDEX idx ON t(lower(name), n DESC) WHERE active=1"
    let rows: Cells = [["idx", "0", "1", "n", "c", "1", sql, "1", "BINARY"],
                       ["idx", "0", "0", NSNull(), "c", "1", sql, "0", "BINARY"]]
    var info = TableInfo(shape: sqlite)
    try info.accept(["columns": liteKeys, "rows": rows] as Object, for: .indexes)
    XCTAssertEqual(info.indexes.first?.list, "lower(name), `n` DESC")
    XCTAssertEqual(info.indexes.first?.definition, sql)
    XCTAssertNil(info.indexes.first?.columnList)
    let ddl = "CREATE TABLE \"t'1\" (\"x y\" TEXT DEFAULT 'a,b', n INT, nn REAL)"
    try info.accept(["columns": ["sql"], "rows": [[ddl]]] as Object, for: .ddl)
    XCTAssertEqual(info.columnDefinition("x y"), "\"x y\" TEXT DEFAULT 'a,b'")
    XCTAssertEqual(info.columnDefinition("n"), "n INT")
    XCTAssertNil(info.columnDefinition("x"))
    let fk = [["0", "1", "parent", "b", "y", "RESTRICT", "CASCADE", "NONE"],
              ["0", "0", "parent", "a", "x", "RESTRICT", "CASCADE", "NONE"]]
    try info.accept(["columns": ["id", "seq", "table", "from", "to", "on_update", "on_delete", "match"], "rows": fk] as Object, for: .references)
    XCTAssertEqual(info.references.count, 1)
    XCTAssertEqual(info.references[0][0] as? String, "a, b")
    XCTAssertEqual(info.references[0][2] as? String, "x, y")
  }

  func testFieldsCommentAndVerifiableDefinition() throws {
    var info = TableInfo(shape: mysql)
    let columns = ["Field", "Type", "Collation", "Null", "Key", "Default", "Extra", "Privileges", "Comment"]
    let rows: Cells = [["id", "int", NSNull(), "NO", "PRI", NSNull(), "", "select", "Identifier"]]
    try info.accept(["columns": columns, "rows": rows] as Object, for: .fields)
    XCTAssertEqual(info.fields[0][6] as? String, "Identifier")
    XCTAssertTrue(info.fields[0][4] is NSNull)
    let ddl = "CREATE TABLE `t'1` (\n  `id` int NOT NULL,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB"
    XCTAssertThrowsError(try info.accept(["columns": ["Table", "Create Table"], "rows": [["wrong", ddl]]] as Object, for: .ddl))
    try info.accept(["columns": ["Table", "Create Table"], "rows": [[mysql.table, ddl]]] as Object, for: .ddl)
    XCTAssertEqual(info.columnDefinition("id"), "`id` int NOT NULL")
    XCTAssertEqual(mysql.indexDefinition("PRIMARY", ddl: info.ddl), "PRIMARY KEY (`id`)")
  }
}
