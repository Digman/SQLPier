import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class DesignerPlanTests: XCTestCase {
  private let lite = TableShape(database: "main", table: "orders", lite: true, view: false)
  private let mysql = TableShape(database: "shop", table: "orders", lite: false, view: false)

  private func withSQLite(_ test: (OpaquePointer) throws -> Void) throws {
    var handle: OpaquePointer?
    guard sqlite3_open(":memory:", &handle) == SQLITE_OK, let db = handle else {
      XCTFail("SQLite in-memory fixture unavailable")
      return
    }
    defer { sqlite3_close(db) }
    try test(db)
  }

  private func execute(_ db: OpaquePointer, _ sql: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK,
      String(cString: sqlite3_errmsg(db)), file: file, line: line)
  }

  func testThreeTableJoinUsesTheRequestedSourceAndNumericHaving() throws {
    var plan = QueryPlan(shape: lite, columns: ["id", "client", "amount"])
    plan.links = [
      .init(table: "clients", columns: ["id", "region"], kind: .inner, source: 1, destination: 0),
      .init(table: "regions", columns: ["id", "display"], kind: .left, source: 4, destination: 0),
    ]
    plan.predicates = [
      .init(column: 6, operation: "=", value: "O'Neil"),
      .init(column: 2, operation: "IS NOT NULL", value: "ignored"),
    ]
    plan.groups = [
      .init(function: .key, column: 6, alias: "Region"),
      .init(function: .sum, column: 2, alias: "Total", having: ">=", threshold: "10", descending: true),
      .init(function: .count, column: nil, alias: "Rows"),
    ]
    plan.limit = 30
    let sql = try plan.statement()
    XCTAssertTrue(sql.contains("LEFT JOIN"))
    XCTAssertTrue(sql.contains("O''Neil"))
    XCTAssertFalse(sql.contains("ignored"))
    XCTAssertTrue(sql.contains("HAVING SUM("))
    XCTAssertTrue(sql.contains(">= 10\nORDER BY SUM("))
    XCTAssertTrue(sql.hasSuffix(" DESC\nLIMIT 30;"))
    try withSQLite { db in
      execute(db, """
        CREATE TABLE orders (id INTEGER, client INTEGER, amount REAL);
        CREATE TABLE clients (id INTEGER, region INTEGER);
        CREATE TABLE regions (id INTEGER, display TEXT);
        INSERT INTO orders VALUES (1, 9, 12.5), (2, 9, 1.5), (3, 4, 30);
        INSERT INTO clients VALUES (9, 1), (4, 2);
        INSERT INTO regions VALUES (1, 'O''Neil'), (2, 'Elsewhere');
        """)
      var statement: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
      guard let statement else { return }
      defer { sqlite3_finalize(statement) }
      XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
      XCTAssertEqual(sqlite3_column_double(statement, 1), 14)
      XCTAssertEqual(sqlite3_column_int(statement, 2), 2)
      XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }
  }

  func testBuilderRejectsStaleFieldsAndOperatorText() throws {
    var plan = QueryPlan(shape: mysql, columns: ["id"])
    plan.links = [.init(table: "clients", columns: ["id"], kind: .inner, source: 2, destination: 0)]
    XCTAssertThrowsError(try plan.statement())
    plan.links = []
    plan.predicates = [.init(column: 0, operation: "= 1; SELECT", value: "x")]
    XCTAssertThrowsError(try plan.statement())
    plan.predicates = []
    plan.groups = [.init(function: .count, column: nil, alias: "", having: ">", threshold: "2 OR 1")]
    XCTAssertThrowsError(try plan.statement())
    plan.groups = []
    plan.orders = [.init(column: 0, descending: false), .init(column: 9, descending: true)]
    XCTAssertThrowsError(try plan.statement())
    plan.orders = []
    plan.limit = 0
    XCTAssertThrowsError(try plan.statement())
  }

  func testColumnIdentityAndJoinedKeysStayBoundAcrossRenameAndReorder() throws {
    var fields = [
      ColumnDraft(name: "id", type: "INTEGER", primary: true, automatic: true),
      ColumnDraft(name: "customer", type: "INTEGER"),
      ColumnDraft(name: "region", type: "VARCHAR(80)"),
    ]
    var keys = TableKeys()
    let index = IndexDraft(shape: mysql,
      columns: [IndexColumn(name: "region", type: "VARCHAR(80)", prefix: "12", order: "DESC"),
                IndexColumn(name: "customer", type: "INTEGER")], name: "ix_region", kind: .unique)
    keys.indexes = [try TableKeys.Index(index, fields: fields)]
    let foreign = ForeignKeyDraft(name: "fk_customer", parent: "clients",
      pairs: [.init(local: "customer", remote: "id"), .init(local: "region", remote: "region")],
      delete: .null, update: .cascade)
    keys.relations = [try TableKeys.Relation(foreign, fields: fields, shape: mysql)]
    XCTAssertTrue(keys.references(fields[1].id))
    fields[1].name = "client_id"
    fields.swapAt(1, 2)
    let change = try TableChange.create(mysql, columns: fields, options: .init(), server: nil, keys: keys)
    XCTAssertEqual(change.statements, 1)
    XCTAssertTrue(change.sql.contains("UNIQUE INDEX " + SQL.ident("ix_region")))
    XCTAssertTrue(change.sql.contains(SQL.ident("region") + "(12) DESC, " + SQL.ident("client_id")))
    XCTAssertTrue(change.sql.contains("FOREIGN KEY (" + SQL.ident("client_id") + ", " + SQL.ident("region")))
    XCTAssertTrue(change.sql.contains("ON DELETE SET NULL ON UPDATE CASCADE"))
    fields[2].required = true
    XCTAssertThrowsError(try TableChange.create(mysql, columns: fields, options: .init(), server: nil, keys: keys))
    fields[2] = ColumnDraft(name: "client_id", type: "INTEGER")
    XCTAssertThrowsError(try TableChange.create(mysql, columns: fields, options: .init(), server: nil, keys: keys))
  }

  func testSQLiteSelfReferenceSurvivesCaseDifferencesAndRename() throws {
    var fields = [ColumnDraft(name: "id", type: "INTEGER", primary: true),
                  ColumnDraft(name: "parent", type: "INTEGER")]
    let fk = ForeignKeyDraft(name: "fk", parent: "ORDERS", pairs: [.init(local: "parent", remote: "ID")])
    var keys = TableKeys()
    keys.relations = [try .init(fk, fields: fields, shape: lite)]
    fields[0].name = "node_id"
    let tree = TableShape(database: "main", table: "tree", lite: true, view: false)
    let sql = try TableChange.create(tree, columns: fields, options: .init(), server: nil, keys: keys).sql
    XCTAssertTrue(sql.contains("REFERENCES `tree` (`node_id`)"), sql)
    try withSQLite { db in
      execute(db, "PRAGMA foreign_keys=ON; CREATE TABLE orders (id INTEGER PRIMARY KEY); INSERT INTO orders VALUES (9);")
      execute(db, sql)
      execute(db, "INSERT INTO tree VALUES (1,NULL), (2,1)")
      XCTAssertEqual(sqlite3_exec(db, "INSERT INTO tree VALUES (3,9)", nil, nil, nil), SQLITE_CONSTRAINT)
    }
    let external = try TableKeys.Relation(fk, fields: fields, shape: tree)
    XCTAssertThrowsError(try external.binding(fields, table: lite.table))
    let exact = try TableKeys.Relation(fk, fields: fields, shape: mysql)
    XCTAssertEqual(try exact.binding(fields, table: tree.table).parent, "ORDERS")
  }

  func testSQLiteTableAndIndexShareOneTransaction() throws {
    let fields = [ColumnDraft(name: "id", type: "INTEGER", primary: true),
                  ColumnDraft(name: "client_id", type: "INTEGER")]
    let index = IndexDraft(shape: lite, columns: [.init(name: "client_id", type: "INTEGER")],
      name: "ix_client", kind: .unique)
    let fk = ForeignKeyDraft(name: "fk_client", parent: "clients",
      pairs: [.init(local: "client_id", remote: "id")], delete: .cascade)
    var keys = TableKeys()
    keys.indexes.append(try .init(index, fields: fields))
    keys.relations.append(try .init(fk, fields: fields, shape: lite))
    let change = try TableChange.create(lite, columns: fields, options: .init(), server: nil, keys: keys)
    XCTAssertEqual(change.statements, 4)
    XCTAssertTrue(change.sql.hasPrefix("BEGIN IMMEDIATE;\nCREATE TABLE"))
    XCTAssertTrue(change.sql.hasSuffix("\nCOMMIT;"))
    try withSQLite { db in
      execute(db, "PRAGMA foreign_keys = ON; CREATE TABLE clients (id INTEGER PRIMARY KEY);")
      execute(db, change.sql)
      execute(db, "INSERT INTO clients VALUES (9); INSERT INTO orders VALUES (1,9);")
      XCTAssertEqual(sqlite3_exec(db, "INSERT INTO orders VALUES (2,9)", nil, nil, nil), SQLITE_CONSTRAINT)
      XCTAssertEqual(sqlite3_exec(db, "INSERT INTO orders VALUES (2,8)", nil, nil, nil), SQLITE_CONSTRAINT)
      execute(db, "DELETE FROM clients WHERE id=9; INSERT INTO clients VALUES (9); INSERT INTO orders VALUES (1,9);")
    }
    try withSQLite { db in
      execute(db, "CREATE TABLE clients (id INTEGER PRIMARY KEY); CREATE INDEX ix_client ON clients(id);")
      XCTAssertNotEqual(sqlite3_exec(db, change.sql, nil, nil, nil), SQLITE_OK)
      XCTAssertEqual(sqlite3_get_autocommit(db), 0)
      execute(db, "ROLLBACK; CREATE TABLE orders (id INTEGER);")
    }
  }

  func testNewTriggerIsAnEditableScriptWithAnExplicitTable() throws {
    var object = NewObjectDraft(kind: .trigger, database: "main", lite: true, name: "orders_log",
      body: "INSERT INTO logs VALUES (NEW.id);", signature: "", table: "orders")
    let sql = try object.statement()
    XCTAssertTrue(sql.contains("AFTER INSERT ON " + SQL.ident("orders")))
    try withSQLite { db in
      execute(db, "CREATE TABLE orders(id INTEGER); CREATE TABLE logs(id INTEGER);")
      execute(db, sql)
      execute(db, "INSERT INTO orders VALUES (7);")
      XCTAssertEqual(sqlite3_total_changes(db), 2)
    }
    object.event = "INSERT OR DELETE"
    XCTAssertThrowsError(try object.statement())
  }

  func testCurrentStatementInsideStoredProgramRunsTheWholeDefinition() throws {
    let programs: [(StoredObject.Kind, String)] = [
      (.procedure, "()"), (.function, "() RETURNS INT DETERMINISTIC"),
      (.event, "EVERY 1 DAY DISABLE"), (.trigger, ""),
    ]
    for (kind, signature) in programs {
      let final = kind == .function ? "\n  RETURN 2;" : ""
      var draft = NewObjectDraft(kind: kind, database: "shop", lite: false, name: "",
        body: "BEGIN\n  SET @a = '$$';\n  SET @b = 2;" + final + "\nEND;",
        signature: signature, table: "orders")
      XCTAssertThrowsError(try draft.statement())
      draft.name = "record_change"
      let script = try draft.statement()
      XCTAssertTrue(script.hasPrefix("DELIMITER //\n"))
      let parser = SQLScript(script, lite: false)
      XCTAssertEqual(parser.statements.count, 1)
      let caret = (script as NSString).range(of: "SET @b").location
      let statement = try parser.executable(NSRange(location: caret, length: 0))
      XCTAssertTrue(statement.contains("CREATE " + kind.rawValue))
      XCTAssertTrue(statement.contains("SET @a = '$$';"))
      XCTAssertTrue(statement.contains("SET @b = 2;"))
      XCTAssertTrue(statement.contains("END"))
      XCTAssertFalse(statement.contains("DELIMITER"))
      draft.body = "BEGIN SELECT '$$ // ;; $_END_$ __SQLPIER_END__'; END;"
      XCTAssertThrowsError(try draft.statement())
    }
    let view = NewObjectDraft(kind: .view, database: "shop", lite: false, name: "summary",
      body: "SELECT 1 AS total", signature: "")
    XCTAssertTrue(try view.statement().hasPrefix("CREATE VIEW"))
  }

  func testRelationshipQueriesUseTheSelectedDatabaseAndBothLinkDirections() throws {
    let table = "t'ick`s"
    let queries = SchemaMap.queries(database: "main", lite: true, focus: table)
    try withSQLite { db in
      let quoted = SQL.ident(table)
      execute(db, """
        CREATE TABLE parent(id INTEGER PRIMARY KEY);
        CREATE TABLE \(quoted)(id INTEGER PRIMARY KEY, owner INTEGER REFERENCES parent(id));
        CREATE TABLE child(id INTEGER PRIMARY KEY, item INTEGER REFERENCES \(quoted)(id));
        CREATE TABLE unrelated(id INTEGER REFERENCES parent(id));
        """)
      func rows(_ sql: String) throws -> Cells {
        var result: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &result, nil), SQLITE_OK)
        let stmt = try XCTUnwrap(result)
        defer { sqlite3_finalize(stmt) }
        var cells = Cells()
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
          var row = [Any]()
          for column: Int32 in 0..<sqlite3_column_count(stmt) {
            row.append(String(cString: try XCTUnwrap(sqlite3_column_text(stmt, column))))
          }
          cells.append(row)
          status = sqlite3_step(stmt)
        }
        XCTAssertEqual(status, SQLITE_DONE)
        return cells
      }
      let map = try SchemaMap(columns: rows(queries.columns), foreignKeys: rows(queries.links))
      XCTAssertEqual(map.names, [table])
      XCTAssertEqual(map.fields[table]?.map(\.name), ["id", "owner"])
      XCTAssertEqual(map.edges.count, 2)
      XCTAssertTrue(map.edges.contains { $0.source == table && $0.target == "parent" })
      XCTAssertTrue(map.edges.contains { $0.source == "child" && $0.target == table })
      execute(db, """
        CREATE TABLE users(tenant INT, id INT, PRIMARY KEY(tenant,id));
        CREATE TABLE orders(tenant INT, uid INT, FOREIGN KEY(tenant,uid) REFERENCES users(tenant,id));
        """)
      let users = SQLBinding(database: nil, table: "users", alias: "u")
      let orders = SQLBinding(database: nil, table: "orders", alias: "o")
      let join = try XCTUnwrap(SQLJoin(sources: [users, orders]))
      let links = try rows(XCTUnwrap(join.query(database: "main", lite: true)))
      XCTAssertEqual(join.conditions(links).map(\.name), ["`u`.`tenant` = `o`.`tenant` AND `u`.`id` = `o`.`uid`"])
      let quotedJoin = try XCTUnwrap(SQLJoin(sources: [
        .init(database: nil, table: table, alias: "o`ne"), .init(database: nil, table: "parent", alias: nil),
      ]))
      let quotedLinks = try rows(XCTUnwrap(quotedJoin.query(database: "main", lite: true)))
      XCTAssertEqual(quotedJoin.conditions(quotedLinks).map(\.name), ["`o``ne`.`owner` = `parent`.`id`"])
      XCTAssertTrue(try rows("SELECT 1 FROM \(quoted) AS `o``ne` JOIN parent ON " + XCTUnwrap(quotedJoin.conditions(quotedLinks).first?.name)).isEmpty)
    }
  }
}
