import SQLite3
import XCTest

@testable import SQLPier

final class ComparisonTests: XCTestCase {
  let mysql = TableShape(database: "shop", table: "orders", lite: false, view: false)
  let sqlite = TableShape(database: "main", table: "orders", lite: true, view: false)

  func testColumnIdentityAndRelativeOrder() throws {
    func schema(_ names: [String]) throws -> SchemaSnapshot {
      try SchemaSnapshot(
        .columns, shape: sqlite, columns: [],
        rows: names.map { [$0, "INTEGER", "YES", "", NSNull()] })
    }
    let a = try schema(["id", "name", "region"])
    let b = try schema(["type", "id", "name", "region"])
    XCTAssertEqual(SchemaDelta.align(a, b).map(\.status), [.same, .same, .same, .added])
    XCTAssertEqual(SchemaDelta.align(b, a).map(\.status), [.removed, .same, .same, .same])
    XCTAssertEqual(
      try SchemaDelta.align(a, schema(["id", "region", "name"])).map(\.status),
      [.same, .moved, .moved])
    XCTAssertThrowsError(try schema(["a", "a"]))
    let wide = try schema((1...131).map { "c\($0)" })
    XCTAssertTrue(SchemaDelta.align(wide, wide).allSatisfy { $0.status == .same })
    XCTAssertEqual(SchemaDelta.align(a, wide).last?.name, "c131")
    XCTAssertThrowsError(try SchemaSnapshot(.columns, shape: mysql, columns: [], rows: [["x"]]))
  }

  func testPropertiesPreserveNullAndIgnorePrivileges() throws {
    func schema(_ privilege: String, _ value: Any, _ type: String = "varchar(10)") throws
      -> SchemaSnapshot
    {
      try SchemaSnapshot(
        .columns, shape: mysql, columns: [],
        rows: [["x", type, "utf8mb4_bin", "YES", "", value, "", privilege, "notes"]])
    }
    let a = try schema("select", NSNull())
    let b = try schema("update", NSNull())
    let c = try schema("select", "NULL")
    let d = try schema("select", "", "varchar(12)")
    XCTAssertEqual(SchemaDelta.align(a, b).first?.status, .same)
    let diff = SchemaDelta.align(a, c)
    XCTAssertEqual(diff.first?.status, .changed)
    XCTAssertEqual(diff.first?.details.filter(\.changed).count, 1)
    XCTAssertEqual(diff.first?.details.first(where: \.changed)?.right?.display, "'NULL'")
    XCTAssertEqual(SchemaDelta.align(c, d).first?.details.filter(\.changed).count, 2)
    XCTAssertTrue(SchemaDelta.align(c, d)[0].matches("VARCHAR(12)"))
    let report = SchemaDelta.report(diff, left: "A", right: "B")
    XCTAssertTrue(report.contains("NULL\t'NULL'"))
    XCTAssertFalse(report.contains("[\""))
  }

  func testLegacyColumnsAndUnknownGeneratedExpressions() throws {
    let section = SchemaSection.columns
    let missing = PierError("MySqlError { ERROR 1054 (42S22): Unknown column 'GENERATION_EXPRESSION' in 'field list' }")
    XCTAssertTrue(section.canOmitExpression(missing, shape: mysql))
    XCTAssertFalse(section.canOmitExpression(missing, shape: sqlite))
    XCTAssertFalse(SchemaSection.indexes.canOmitExpression(missing, shape: mysql))
    for text in ["ERROR 1054 (42S22): Unknown column 'other'", "ERROR 1142 (42000): 'GENERATION_EXPRESSION'", "offline"] {
      XCTAssertFalse(section.canOmitExpression(PierError(text), shape: mysql))
    }
    let full = try XCTUnwrap(section.query(mysql))
    XCTAssertEqual(section.query(mysql, includeExpression: false),
      full.replacingOccurrences(of: ",GENERATION_EXPRESSION", with: ""))
    func columns(_ extra: String, formula: [Any] = []) throws -> SchemaSnapshot {
      let row: [Any] = ["n", "int", NSNull(), "YES", "", NSNull(), extra, "1", ""]
      return try SchemaSnapshot(section, shape: mysql, columns: [], rows: [row + formula])
    }
    let normal = try columns("DEFAULT_GENERATED")
    XCTAssertEqual(SchemaDelta.align(normal, normal).first?.status, .same)
    let unknown = try columns("VIRTUAL GENERATED")
    let known = try columns("VIRTUAL GENERATED", formula: ["a+1"])
    for pair in [(unknown, unknown), (unknown, known), (known, unknown)] {
      let changes = SchemaDelta.align(pair.0, pair.1)
      XCTAssertEqual(changes.first?.status, .unverified)
      XCTAssertTrue(SchemaDelta.report(changes, left: "A", right: "B").contains(L("diff.unknownExpression")))
      XCTAssertFalse(SchemaSync.accepts(.columns, changes: changes, lite: false))
    }
    let absent = try SchemaSnapshot(entries: [])
    XCTAssertFalse(SchemaSync.accepts(.columns, changes: SchemaDelta.align(unknown, absent), lite: false))
  }

  func testIndexSequencePrefixAndDirection() throws {
    func schema(_ estimate: String, _ seq: String, _ prefix: Any, _ direction: String) throws
      -> SchemaSnapshot
    {
      let names = [
        "Table", "Non_unique", "Key_name", "Seq_in_index", "Column_name", "Collation",
        "Cardinality", "Sub_part", "Index_type",
      ]
      let first: [Any] = ["orders", "1", "idx", seq, "region", "A", estimate, prefix, "BTREE"]
      let second: [Any] = [
        "orders", "1", "idx", "2", "created_at", direction, "2", NSNull(), "BTREE",
      ]
      return try SchemaSnapshot(.indexes, shape: mysql, columns: names, rows: [second, first])
    }
    let a = try schema("0", "1", "12", "D")
    XCTAssertEqual(a.entries.first?.summary, "`region`(12), `created_at` DESC")
    XCTAssertEqual(try SchemaDelta.align(a, schema("200", "1", "12", "D"))[0].status, .same)
    for b in try [
      schema("0", "3", "12", "D"), schema("0", "1", "10", "D"), schema("0", "1", "12", "A"),
    ] {
      XCTAssertEqual(SchemaDelta.align(a, b).first?.status, .changed)
    }
    let lite = try SchemaSnapshot(
      .indexes, shape: sqlite, columns: [],
      rows: [["uk", "1", "0", "id", "c", "0", "CREATE UNIQUE INDEX uk ON orders(id)"]])
    XCTAssertTrue(lite.entries[0].summary.contains("UNIQUE"))
  }

  func testConstraintsTriggersAndDDL() throws {
    let first: [Any] = [
      "fk_order", "buyer", "customers", "id", "1", "shop", "CASCADE", "NO ACTION",
    ]
    let second: [Any] = [
      "fk_order", "region", "customers", "region", "2", "shop", "CASCADE", "NO ACTION",
    ]
    let key = try SchemaSnapshot(.references, shape: mysql, columns: [], rows: [second, first])
    XCTAssertEqual(key.entries.count, 1)
    XCTAssertEqual(key.entries.first?.summary, "buyer, region  →  `customers` (id, region)")
    let sql = try XCTUnwrap(SchemaSection.references.query(mysql))
    XCTAssertTrue(sql.contains("REFERENTIAL_CONSTRAINTS"))
    XCTAssertTrue(sql.contains("ORDER BY k.CONSTRAINT_NAME,k.ORDINAL_POSITION"))
    let a = try SchemaSnapshot(
      .triggers, shape: mysql, columns: [], rows: [["tr", "BEFORE", "INSERT", "SET NEW.x = 1"]])
    let b = try SchemaSnapshot(
      .triggers, shape: mysql, columns: [], rows: [["tr", "BEFORE", "INSERT", "SET NEW.x = 2"]])
    XCTAssertEqual(SchemaDelta.align(a, b)[0].status, .changed)
    let ddl = try SchemaSnapshot(
      .ddl, shape: sqlite, columns: [], rows: [["CREATE TABLE test(i INT)"]])
    XCTAssertEqual(ddl.ddl, "CREATE TABLE test(i INT);")
    XCTAssertThrowsError(try SchemaSnapshot(.ddl, shape: sqlite, columns: [], rows: []))
    let view = TableShape(database: "shop", table: "v", lite: false, view: true)
    XCTAssertNil(SchemaSection.indexes.query(view))
    XCTAssertEqual(SchemaSection.ddl.query(view), "SHOW CREATE VIEW `shop`.`v`")
  }
}

extension ComparisonTests {
  func testOrderChangeWithSameAbsolutePosition() throws {
    let a = try SchemaSnapshot(
      .columns, shape: sqlite, columns: [],
      rows: ["a", "b"].map { [$0, "int", "YES", "", NSNull()] })
    let b = try SchemaSnapshot(
      .columns, shape: sqlite, columns: [],
      rows: ["x", "b", "a"].map { [$0, "int", "YES", "", NSNull()] })
    let changes = SchemaDelta.align(a, b)
    XCTAssertEqual(changes[1].status, .moved)
    XCTAssertTrue(changes[1].details.contains(where: \.changed))
    XCTAssertTrue(SchemaDelta.report(changes, left: "A", right: "B").contains("\tb\t"))
  }

  func testGeneratedExpressionsAndQuotedLists() throws {
    let create =
      #"CREATE TABLE "a,b" (x INTEGER DEFAULT(printf('ab,%d)', 3)), y INT AS (x+1) VIRTUAL, /* , */ "a)(""b" TEXT GENERATED ALWAYS AS (printf('(''hi,%d)',x)) STORED, PRIMARY KEY (x))"#
    XCTAssertEqual(SQLiteDeclaration.list(create).count, 4)
    XCTAssertTrue(SQLiteDeclaration.list(create)[2].contains("STORED"))
    func load(_ text: String) throws -> SchemaSnapshot {
      try SchemaSnapshot(
        .columns, shape: sqlite, columns: [],
        rows: [
          ["x", "INTEGER", "NO", "PRI", NSNull(), "", text],
          ["y", "INT", "YES", "", NSNull(), "VIRTUAL GENERATED", NSNull()],
          ["a)(\"b", "TEXT", "YES", "", NSNull(), "STORED GENERATED", NSNull()],
        ])
    }
    let a = try load(create)
    let b = try load(create.replacingOccurrences(of: "x+1", with: "x+2"))
    XCTAssertEqual(SchemaDelta.align(a, b).map(\.status), [.same, .changed, .same])
    XCTAssertThrowsError(try load("CREATE TABLE x (a,"))
    func mysqlFormula(_ expression: String) throws -> SchemaSnapshot {
      try SchemaSnapshot(
        .columns, shape: mysql, columns: [],
        rows: [
          ["y", "int", NSNull(), "YES", "", NSNull(), "STORED GENERATED", "1", "", expression]
        ])
    }
    XCTAssertEqual(
      try SchemaDelta.align(mysqlFormula("x+1"), mysqlFormula("x+2"))[0].status, .changed)
    let rule = FieldRule(
      ["y", "INT", "0", "", NSNull(), "VIRTUAL GENERATED"], primary: false, lite: true)
    XCTAssertEqual(rule?.generated, true)
  }

  func testSQLiteReferenceIdentity() throws {
    func keys(_ forward: Bool, _ action: String = "RESTRICT") throws -> SchemaSnapshot {
      let rows: Cells = [
        [forward ? "0" : "1", "1", "people", "region", "region", "CASCADE", action, "NONE"],
        [forward ? "0" : "1", "0", "people", "customer", "id", "CASCADE", action, "NONE"],
        [forward ? "1" : "0", "0", "items", "product", "id", "NO ACTION", "CASCADE", "NONE"],
      ]
      return try SchemaSnapshot(.references, shape: sqlite, columns: [], rows: rows)
    }
    let a = try keys(true)
    XCTAssertEqual(try SchemaDelta.align(a, keys(false)).map(\.status), [.same, .same])
    XCTAssertEqual(
      try SchemaDelta.align(a, keys(false, "CASCADE")).map(\.status), [.changed, .same])
  }
}

extension ComparisonTests {
  func testRealSQLiteNullabilityAndGeneratedFields() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let ddl = """
      CREATE TABLE a(k TEXT PRIMARY KEY);
      CREATE TABLE b(k TEXT PRIMARY KEY NOT NULL);
      CREATE TABLE c(k INTEGER PRIMARY KEY);
      CREATE TABLE d(k INTEGER PRIMARY KEY DESC);
      CREATE TABLE e(k INTEGER, t TEXT, PRIMARY KEY(k,t));
      CREATE TABLE f(k INTEGER PRIMARY KEY, g INT AS(k+1), h TEXT AS(printf('a,%d',k)) STORED);
      CREATE TABLE g(k TEXT PRIMARY KEY) WITHOUT ROWID;
      """
    XCTAssertEqual(sqlite3_exec(db, ddl, nil, nil, nil), SQLITE_OK)
    func read(_ table: String) throws -> Cells {
      let shape = TableShape(database: "main", table: table, lite: true, view: false)
      let query = try XCTUnwrap(SchemaSection.columns.query(shape))
      var stmt: OpaquePointer?
      XCTAssertEqual(
        sqlite3_prepare_v2(db, query, -1, &stmt, nil), SQLITE_OK,
        String(cString: sqlite3_errmsg(db)))
      defer { sqlite3_finalize(stmt) }
      var rows = Cells()
      while sqlite3_step(stmt) == SQLITE_ROW {
        let row: [Any] = (0..<sqlite3_column_count(stmt)).map { i in
          if let text = sqlite3_column_text(stmt, i) { return String(cString: text) as Any }
          return NSNull() as Any
        }
        rows.append(row)
      }
      return rows
    }
    for (table, nullable) in [
      ("a", "YES"), ("b", "NO"), ("c", "NO"), ("d", "YES"), ("e", "YES"), ("g", "NO"),
    ] {
      let field = try XCTUnwrap(read(table).first)
      XCTAssertEqual(cellText(field[2]), nullable, table)
    }
    let data = try read("f")
    XCTAssertEqual(data.count, 3)
    let generated = try SchemaSnapshot(.columns, shape: sqlite, columns: [], rows: data)
    XCTAssertTrue(
      generated.entries[2].properties.contains { $0.display.contains("printf('a,%d',k)") })
  }

  func testTwoForeignKeysWithSameEndpoints() throws {
    func snapshot(_ one: String, _ two: String) throws -> SchemaSnapshot {
      try SchemaSnapshot(
        .references, shape: sqlite, columns: [],
        rows: [
          [one, "0", "person", "owner", "id", "CASCADE", "NO ACTION", "NONE"],
          [two, "0", "person", "owner", "id", "NO ACTION", "CASCADE", "NONE"],
        ])
    }
    let a = try snapshot("0", "1")
    let b = try snapshot("1", "0")
    XCTAssertEqual(SchemaDelta.align(a, b).map(\.status), [.same, .same])
    let cascade: Cells = [["7", "0", "person", "owner", "id", "NO ACTION", "CASCADE", "NONE"]]
    let single = try SchemaSnapshot(.references, shape: sqlite, columns: [], rows: cascade)
    let added = SchemaDelta.align(single, a)
    XCTAssertEqual(added.map(\.status), [.same, .added])
    XCTAssertEqual(added.last?.right?.properties[3].value, "CASCADE")
    XCTAssertEqual(SchemaDelta.align(a, single).map(\.status), [.removed, .same])
    let changed = try SchemaSnapshot(
      .references, shape: sqlite, columns: [],
      rows: cascade + [["4", "0", "person", "owner", "id", "RESTRICT", "NO ACTION", "NONE"]])
    XCTAssertEqual(SchemaDelta.align(a, changed).map(\.status), [.changed, .same])
    let duplicate = try SchemaSnapshot(
      .references, shape: sqlite, columns: [],
      rows: cascade + [["4", "0", "person", "owner", "id", "NO ACTION", "CASCADE", "NONE"]])
    XCTAssertEqual(SchemaDelta.align(duplicate, single).map(\.status), [.same, .removed])
    XCTAssertEqual(SchemaDelta.align(duplicate, duplicate).map(\.status), [.same, .same])
  }
}
