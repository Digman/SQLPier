import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class WorkbenchGridTests: XCTestCase {
  let fields: Cells = [
    ["id", "INTEGER", "1", "PRI", NSNull(), ""],
    ["region", "TEXT", "0", "", NSNull(), ""],
    ["name", "TEXT", "0", "", NSNull(), ""],
    ["n", "INTEGER", "0", "", NSNull(), "VIRTUAL GENERATED"],
  ]

  private func request(_ start: Int, ascending: Bool = true) -> TablePreviewRequest {
    let order = TableSort.none.selecting(1, from: ["id", "region"], extending: false, ascending: ascending)
    return TablePreviewRequest(shape: .init(database: "main", table: "items", lite: true, view: false),
      revision: 2, refresh: 4, offset: start, limit: 2, sort: order)
  }

  private func run(_ db: OpaquePointer, _ sql: String) throws -> Cells {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let statement = stmt else {
      throw PierError(String(cString: sqlite3_errmsg(db)))
    }
    defer { sqlite3_finalize(statement) }
    var rows: Cells = []
    while true {
      let rc = sqlite3_step(statement)
      if rc == SQLITE_DONE { return rows }
      guard rc == SQLITE_ROW else { throw PierError(String(cString: sqlite3_errmsg(db))) }
      let row: [Any] = (0..<sqlite3_column_count(statement)).map { i -> Any in
        switch sqlite3_column_type(statement, i) {
        case SQLITE_INTEGER: return SQLiteNumber.integer(sqlite3_column_int64(statement, i))
        case SQLITE_NULL: return NSNull()
        default: return String(cString: sqlite3_column_text(statement, i))
        }
      }
      rows.append(row)
    }
  }
  private func fixture() throws -> OpaquePointer {
    var db: OpaquePointer?
    guard sqlite3_open(":memory:", &db) == SQLITE_OK, let db else { throw PierError("SQLite") }
    do {
      _ = try run(db, "CREATE TABLE items(id INTEGER PRIMARY KEY, region TEXT, name TEXT, n INT AS (id+1))")
      _ = try run(db, "INSERT INTO items VALUES(1,NULL,'A'),(2,NULL,'B'),(3,'abc','C'),(4,'abc','D'),(5,'abc','E')")
      return db
    } catch {
      sqlite3_close(db)
      throw error
    }
  }

  func testProjectedSortUsesTheLongValueNotTheNullPlaceholder() throws {
    let db = try fixture()
    defer { sqlite3_close(db) }
    _ = try run(db, "UPDATE items SET region = 'zz' || printf('%0150000d',id) WHERE id=1")
    var query = request(0, ascending: false)
    query.navigation = TableNavigation.make(query, fields: fields, from: nil)
    query.projection = try XCTUnwrap(TableFieldProjection(shape: query.shape, fields: fields, alias: 0, unique: []))
    let rows = try run(db, query.sql)
    XCTAssertEqual(FieldValue(rows[0][0]).raw, "1")
    XCTAssertTrue(rows[0][1] is NSNull)
    XCTAssertEqual(cellText(rows[1][1]), "abc")
  }

  func testSQLiteProjectionWithWideCompositeKey() throws {
    let db = try fixture()
    defer { sqlite3_close(db) }
    let keys = (0..<500).map { "k\($0)" }
    let columns = keys.map { $0 + " TEXT NOT NULL" }.joined(separator: ",")
    _ = try run(db, "CREATE TABLE wide(\(columns),body TEXT,PRIMARY KEY(\(keys.joined(separator: ","))))")
    let values = Array(repeating: "'k'", count: keys.count).joined(separator: ",")
    _ = try run(db, "INSERT INTO wide VALUES(\(values),printf('%0150000d',42))")
    let fields: Cells = keys.map { [$0, "TEXT", "1", "PRI", NSNull(), ""] }
      + [["body", "TEXT", "0", "", NSNull(), ""]]
    let shape = TableShape(database: "main", table: "wide", lite: true, view: false)
    var query = TablePreviewRequest(shape: shape, revision: 1, refresh: 0, offset: 0, limit: 100)
    query.projection = try XCTUnwrap(TableFieldProjection(shape: shape, fields: fields, alias: nil, unique: []))
    let row = try XCTUnwrap(run(db, query.sql).first)
    XCTAssertTrue(row[keys.count] is NSNull)
    XCTAssertTrue(cellText(row[keys.count + 1]).hasPrefix("t150000:"))
  }

  func testFieldMetadataUsesExplicitDatabaseAndRawSQLiteFlags() {
    let name = "a`b"
    for db in ["", "other`db"] {
      let shape = TableShape(database: db, table: name, lite: false, view: false)
      XCTAssertEqual(shape.editFieldsSQL, "SHOW COLUMNS FROM " + SQL.qualified(db, name))
    }
    let lite = TableShape(database: "main", table: name, lite: true, view: false)
    XCTAssertEqual(lite.editFieldsSQL, TableShape.sqliteFields(table: name, raw: true))
  }

  func testCompositeNonNullUniqueKeyRecheckedOnTheWritingConnection() throws {
    let db = try fixture()
    defer { sqlite3_close(db) }
    let shape = TableShape(database: "main", table: "k", lite: true, view: false)
    _ = try run(db, "CREATE TABLE k(a TEXT NOT NULL, b INTEGER NOT NULL, note TEXT)")
    _ = try run(db, "CREATE UNIQUE INDEX partial ON k(a) WHERE b>0")
    _ = try run(db, "CREATE UNIQUE INDEX nullable ON k(note)")
    _ = try run(db, "CREATE UNIQUE INDEX expression ON k(lower(a))")
    let columns = try run(db, shape.editFieldsSQL)
    XCTAssertTrue(RowKey.unique(columns, indexes: try run(db, shape.query(1)), shape: shape).isEmpty)
    _ = try run(db, "DROP INDEX partial")
    _ = try run(db, "DROP INDEX expression")
    _ = try run(db, "CREATE UNIQUE INDEX pair ON k(b,a)")
    let indexes = try run(db, shape.query(1))
    let key = RowKey.unique(columns, indexes: indexes, shape: shape)
    XCTAssertEqual(key, [1, 0])
    let verification = RowVerification(shape: shape, fields: columns, keys: key)
    XCTAssertTrue(verification.matches(columns, step: 0))
    XCTAssertTrue(verification.matches(indexes, step: 1))
    XCTAssertNil(verification.query(2))
    _ = try run(db, "INSERT INTO k VALUES('a', 1, 'old'), ('b', 1, 'other')")
    let rows = try run(db, "SELECT * FROM k WHERE a='a'").map { $0.map(FieldValue.init) }
    let plan = RowStatements(target: shape.target, names: ["a","b","note"], keys: key, lite: true)
    let sql = try plan.update([(2,.literal(.text("new")))], records: rows)
    _ = try run(db, sql)
    XCTAssertEqual(sqlite3_changes(db), 1)
    _ = try run(db, "DROP INDEX pair")
    XCTAssertFalse(verification.matches(try run(db, shape.query(1)), step: 1))
    _ = try run(db, "UPDATE k SET note='old' WHERE a='a'")
    _ = try run(db, "INSERT INTO k VALUES('a', 1, 'duplicate')")
    _ = try run(db, sql)
    XCTAssertEqual(sqlite3_changes(db), 0)
  }

  func testMySQLUniqueNeedsCompleteIndexRegardlessOfColumnHint() {
    let shape = TableShape(database: "d", table: "t", lite: false, view: false)
    var fields: Cells = [["a","int","NO","UNI",NSNull(),""], ["b","int","NO","MUL",NSNull(),""]]
    func part(_ name: String, _ ordinal: String) -> [Any] {
      ["t", "0", "k", ordinal, name, "A", "123", NSNull(), NSNull(), "", "BTREE"]
    }
    func key(_ rows: Cells) -> [Int] { RowKey.unique(fields, indexes: rows, shape: shape) }
    let a = part("a", "2"), b = part("b", "1")
    XCTAssertEqual(key([a,b]), [1,0])
    for broken in [[], [a], [b,b], [part("b","3"),a], [part("missing","1"),a]] {
      XCTAssertTrue(key(broken).isEmpty)
    }
    for (index, value) in [(1, "1"), (7, "4"), (10, "FULLTEXT")] {
      var bad = b
      bad[index] = value
      XCTAssertTrue(key([a,bad]).isEmpty)
    }
    fields[0][2] = "YES"
    XCTAssertTrue(key([a,b]).isEmpty)
    fields[0][3] = "PRI"
    XCTAssertFalse(RowKey.needsIndexes(fields, lite: false))
  }

  func testAdjacentPagesTieBreakersAndNullsInBothDirections() throws {
    let db = try fixture()
    defer { sqlite3_close(db) }
    let names = ["id", "region", "name", "n"]
    for asc in [true, false] {
      var previous: TablePreview?
      for offset in [0, 2, 4, 2, 0] {
        var query = request(offset, ascending: asc)
        query.navigation = TableNavigation.make(query, fields: fields, from: previous)
        let navigation = try XCTUnwrap(query.navigation)
        XCTAssertEqual(navigation.predicate != nil, previous != nil)
        let page = try query.page(["columns": names, "rows": run(db, query.sql), "typed": true])
        let order = asc ? [1, 2, 3, 4, 5] : [3, 4, 5, 1, 2]
        XCTAssertEqual(page.rows.map { FieldValue($0[0]).raw }, order.dropFirst(offset).prefix(2).map(String.init))
        XCTAssertEqual(page.more, offset < 4)
        if navigation.predicate != nil { XCTAssertNil(TableCount.observed(page)) }
        previous = page
      }
      XCTAssertNil(TableNavigation.make(request(4, ascending: asc), fields: fields, from: previous)?.predicate)
    }
    let meta = try run(db, request(0).shape.columnMetadataQuery)
    XCTAssertEqual(meta.map { FieldValue($0[6]).raw }, ["1", "0", "0", "0"])
    XCTAssertEqual(try run(db, request(0).shape.editFieldsSQL).map { $0.map(FieldValue.init) },
      meta.map { $0.prefix(6).map(FieldValue.init) })
    XCTAssertNil(TableNavigation.make(request(0), fields: Array(fields.dropFirst()), from: nil))
  }

  func testMySQLDecimalCursorKeepsPrecisionAndFallsBackForApproximateNumbers() throws {
    let shape = TableShape(database: "db", table: "orders", lite: false, view: false)
    let names = ["id", "price"]
    let order = TableSort.none.selecting(1, from: names, extending: false, ascending: true)
    let amount = "9007199254740993.12345678901234567890"
    func next(_ type: String, _ text: String) throws -> TablePreviewRequest {
      let fields: Cells = [["id", "bigint unsigned", "NO", "PRI", NSNull(), ""],
        ["price", type, "NO", "", NSNull(), ""]]
      var q = TablePreviewRequest(shape: shape, revision: 1, refresh: 0, offset: 0, limit: 1, sort: order)
      q.navigation = TableNavigation.make(q, fields: fields, from: nil)
      let page = try q.page(["typed": true, "columns": names,
        "rows": [["18446744073709551615", text], ["3", "5.00"]]])
      var result = TablePreviewRequest(shape: shape, revision: 1, refresh: 0, offset: 1, limit: 1, sort: order)
      result.navigation = TableNavigation.make(result, fields: fields, from: page)
      return result
    }
    let cursor = try next("decimal(65,20)", amount)
    XCTAssertTrue(cursor.sql.contains("`price` > " + amount))
    XCTAssertTrue(cursor.sql.contains("`id` > 18446744073709551615"))
    XCTAssertFalse(cursor.sql.contains("OFFSET"))
    for (type, text) in [("double", "1.5"), ("decimal(8,2)", "1e3"), ("decimal(8,2)", "1 OR 1")] {
      XCTAssertNil(try next(type, text).navigation?.predicate)
    }
  }

  func testGuardedPasteByDisplayedOrderAndConflict() throws {
    let db = try fixture()
    defer { sqlite3_close(db) }
    let writer = RowStatements(target: "items", names: ["id","region","name","n"], keys: [0], lite: true)
    let records = try run(db, "SELECT * FROM items WHERE id IN (1,2) ORDER BY id")
    let data = GridTransfer(names: [], rows: [[.text("x' AND 0"),.text("east")], [.text("y"),.text("west")]])
    let plan = try writer.rectangle(data, positions: [2,1], records: records, fields: fields)
    XCTAssertEqual(plan.expected, 2)
    _ = try run(db, "UPDATE items SET name='elsewhere' WHERE id=2")
    _ = try run(db, plan.sql)
    XCTAssertEqual(sqlite3_changes(db), 1)
    let result = try run(db, "SELECT name,region FROM items WHERE id<=2 ORDER BY id").map { $0.map(FieldValue.init) }
    XCTAssertEqual(result, [data.rows[0], [.text("elsewhere"),.null]])
    for range in [[0,1], [2,3], [1,1], [-1,1], [1], [2,4]] {
      XCTAssertThrowsError(try writer.rectangle(data, positions: range, records: records, fields: fields))
    }
    XCTAssertThrowsError(try writer.rectangle(data, positions: [1,2], records: [records[0],records[0]], fields: fields))
  }

  func testPasteIgnoresUntouchedColumnsButProtectsAllAssignments() throws {
    let db = try fixture()
    defer { sqlite3_close(db) }
    let writer = RowStatements(target: "items", names: ["id","region","name","n"], keys: [0], lite: true)
    let records = try run(db, "SELECT * FROM items WHERE id <= 2 ORDER BY id")
    let block = GridTransfer(names: [], rows: [[.null, .text("edited")], [.null, .text("B")]])
    let plan = try writer.rectangle(block, positions: [1, 2], records: records, fields: fields)
    XCTAssertEqual(plan.expected, 1)
    XCTAssertFalse(plan.sql.contains("`region`"))
    XCTAssertFalse(plan.sql.contains("CASE"))
    _ = try run(db, "UPDATE items SET region='new' WHERE id=1")
    _ = try run(db, plan.sql)
    XCTAssertEqual(sqlite3_changes(db), 1)
    let result = try run(db, "SELECT region, name FROM items WHERE id=1")
    XCTAssertEqual(result.first as? [String], ["new", "edited"])
    _ = try run(db, plan.sql)
    XCTAssertEqual(sqlite3_changes(db), 0)
    let same = GridTransfer(names: [], rows: [[.text("same")], [.text("same")]])
    let common = try writer.rectangle(same, positions: [2], records: records, fields: fields)
    XCTAssertFalse(common.sql.contains("CASE"))
    _ = try run(db, common.sql)
    XCTAssertEqual(sqlite3_changes(db), 1)
  }

  func testMySQLPasteRetainsBinaryAndJSONRulesAndChecksOnlyWrittenColumns() throws {
    let meta: Cells = [["id", "int", "NO", "PRI", NSNull(), ""], ["tag", "varchar(20)", "NO", "", NSNull(), ""],
      ["payload", "json", "YES", "", NSNull(), ""], ["b", "blob", "YES", "", NSNull(), ""]]
    let writer = RowStatements(target: "t", names: ["id", "tag", "payload", "b"], keys: [0], lite: false,
      types: meta.map { cellText($0[1]) })
    let rows: Cells = [["1", "a", "{}", NSNull()], ["2", "b", "{}", NSNull()]]
    let data = GridTransfer(names: [], rows: [[.text("a"), .text("[1]")], [.text("b"), .text("[2]")]])
    let plan = try writer.rectangle(data, positions: [1, 2], records: rows, fields: meta)
    XCTAssertEqual(plan.expected, 2)
    XCTAssertFalse(plan.sql.contains("`tag`"))
    XCTAssertTrue(plan.sql.contains("CASE"))
    XCTAssertTrue(plan.sql.contains("CONVERT(`payload` USING utf8mb4)"))
    func paste(_ value: FieldValue, _ column: Int) throws -> String {
      try writer.rectangle(.init(names: ["v"], rows: [[value]]), positions: [column],
        records: [rows[0]], fields: meta).sql
    }
    XCTAssertThrowsError(try paste(.null, 1))
    XCTAssertThrowsError(try paste(.text("{"), 2))
    XCTAssertThrowsError(try paste(.encodedText(Data([0])), 3))
    XCTAssertThrowsError(try paste(.binary(Data([0])), 1))
    XCTAssertTrue(try paste(.binary(Data([0, 255])), 3).contains("SET `b` = X'00FF'"))
  }

  func testLayoutAndChoiceParsing() {
    var layout = TableColumnLayout(order: [2,0,1], widths: [56,80,72], hidden: [0], pinned: 2)
    XCTAssertTrue(layout.valid(3))
    layout.hidden = [2]
    XCTAssertFalse(layout.valid(3))
    layout.hidden = []
    layout.order = [2,0,0]
    XCTAssertFalse(layout.valid(3))
    let key = TableColumnLayout.key(profile: "a", target: "t", names: ["label"])
    XCTAssertNotEqual(key, TableColumnLayout.key(profile: "b", target: "t", names: ["label"]))
    XCTAssertNotEqual(key, TableColumnLayout.key(profile: "a", target: "t", names: ["changed"]))
    XCTAssertEqual(FieldChoices.parse("enum('One','two,three','O''Neil')"),
      .list(["One","two,three","O'Neil"], multiple: false))
    XCTAssertEqual(FieldChoices.parse("set('one', 'two')"), .list(["one","two"], multiple: true))
    XCTAssertEqual(FieldChoices.parse("DATETIME(6)"), .date(.dateTime))
    XCTAssertEqual(FieldChoices.parse("tinyint(1) unsigned"), .list(["0","1"], multiple: false))
    XCTAssertNil(FieldChoices.parse("enum('one','two"))
    XCTAssertNil(FieldChoices.parse("year(4)"))
  }

  func testTypedRectanglePreservesSQLiteStorageClassesOverNull() throws {
    let db = try fixture()
    defer { sqlite3_close(db) }
    _ = try run(db, "CREATE TABLE typed (id INTEGER PRIMARY KEY, v)")
    _ = try run(db, "INSERT INTO typed VALUES (1,NULL),(2,12),(3,20)")
    let block = GridTransfer(names: ["v"], rows: [[.number(.integer(42))], [.text("12")], [.number(.real(2.5))]])
    let plan = try RowStatements(target: "typed", names: ["id","v"], keys: [0], lite: true)
      .rectangle(block, positions: [1], records: run(db, "SELECT * FROM typed ORDER BY id"),
        fields: [fields[0], ["v", "", "0", "", NSNull(), ""]])
    XCTAssertEqual(plan.expected, 3)
    _ = try run(db, plan.sql)
    XCTAssertEqual(try run(db, "SELECT typeof(v) FROM typed ORDER BY id").map { cellText($0[0]) },
      ["integer", "text", "real"])
  }

  func testProbeOverridesAreEphemeralAndClassified() {
    let saved: Object = ["id": "p"]
    let session = ConnectionProbe(["catalogTicket": "one-use", "serverVersion": "8.0"])
      .workspaceProfile(saved)
    XCTAssertNil(saved["catalogTicket"])
    XCTAssertEqual(session.str("catalogTicket"), "one-use")
    XCTAssertNil(ConnectionProbe(true).workspaceProfile(session)["catalogTicket"])
    XCTAssertEqual(ConnectionIssue.diagnose("Access denied for user"), .authentication)
    XCTAssertEqual(ConnectionIssue.diagnose("1049 Unknown database"), .database)
    XCTAssertEqual(ConnectionIssue.diagnose("getaddrinfo"), .dns)
    XCTAssertEqual(ConnectionIssue.diagnose("ssh: port forwarding timed out"), .ssh)
    XCTAssertEqual(ConnectionIssue.diagnose("TLS handshake failed"), .tls)
    XCTAssertEqual(ConnectionIssue.diagnose("connection reset by peer"), .transport)
    XCTAssertNil(ConnectionIssue.diagnose("no such table"))
  }
}
