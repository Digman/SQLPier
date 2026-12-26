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

  func testFieldMetadataUsesExplicitDatabaseAndRawSQLiteFlags() {
    let name = "a`b"
    for db in ["", "other`db"] {
      let shape = TableShape(database: db, table: name, lite: false, view: false)
      XCTAssertEqual(shape.editFieldsSQL, "SHOW COLUMNS FROM " + SQL.qualified(db, name))
    }
    let lite = TableShape(database: "main", table: name, lite: true, view: false)
    XCTAssertEqual(lite.editFieldsSQL, TableShape.sqliteFields(table: name, raw: true))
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
    let meta = try run(db, request(0).columnMetadataQuery)
    XCTAssertEqual(meta.map { FieldValue($0[6]).raw }, ["1", "0", "0", "0"])
    XCTAssertEqual(try run(db, request(0).shape.editFieldsSQL).map { $0.map(FieldValue.init) },
      meta.map { $0.prefix(6).map(FieldValue.init) })
    XCTAssertNil(TableNavigation.make(request(0), fields: Array(fields.dropFirst()), from: nil))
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
