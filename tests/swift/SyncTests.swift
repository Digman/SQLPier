import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class SyncTests: XCTestCase {
  let fields: Cells = [
    ["id", "INTEGER", "1", "PRI", NSNull(), ""],
    ["value", "TEXT", "0", "", NSNull(), ""],
    ["calc", "INTEGER", "0", "", NSNull(), "VIRTUAL GENERATED"],
  ]
  let lite = TableShape(database: "main", table: "items", lite: true, view: false)
  let mysql = TableShape(database: "db", table: "items", lite: false, view: false)

  private func delta() throws -> ResultDifference {
    let names = ["id", "value", "calc"]
    let left = try ResultSlice(name: "a", columns: names, rows: [
      [SQLiteNumber.integer(1), "O'Neil", SQLiteNumber.integer(2)],
      [SQLiteNumber.integer(3), NSNull(), SQLiteNumber.integer(4)],
    ], primary: [0])
    let right = try ResultSlice(name: "b", columns: names, rows: [
      [SQLiteNumber.integer(1), "old", SQLiteNumber.integer(2)],
      [SQLiteNumber.integer(2), "unmatched", SQLiteNumber.integer(3)],
    ], primary: [0])
    return ResultDifference(a: left, b: right)
  }

  func testPreviewDoesNotMirrorMissingRowsOrChangeGeneratedColumns() throws {
    let diff = try delta()
    let pairs = try diff.pairs(key: [0])
    let sync = DataSync(target: lite.target, fields: fields, primary: [0], lite: true)
    XCTAssertFalse(sync.canMatch(diff, key: []))
    XCTAssertFalse(sync.canMatch(diff, key: [1]))
    XCTAssertThrowsError(try sync.plan(diff, key: [0], selected: pairs, deleting: false))
    XCTAssertThrowsError(try sync.plan(diff, key: [0], selected: pairs, deleting: true))
    let up = try sync.plan(diff, key: [0], selected: Array(pairs.prefix(2)), deleting: false)
    XCTAssertEqual(up.inserted, 1)
    XCTAssertEqual(up.updated, 1)
    XCTAssertFalse(up.sql.contains("DELETE FROM"))
    XCTAssertFalse(up.sql.contains("calc"))
    let del = try sync.plan(diff, key: [0], selected: [pairs[2]], deleting: true)
    XCTAssertEqual(del.deleted, 1)
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    func run(_ sql: String) throws {
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw PierError(String(cString: sqlite3_errmsg(db)))
      }
    }
    try run("CREATE TABLE items(id INTEGER PRIMARY KEY, value TEXT, calc INT AS (id+1))")
    try run("INSERT INTO items VALUES (1,'old'), (2,'unmatched')")
    try run(up.sql)
    XCTAssertEqual(sqlite3_changes(db), 1)
    // The original row was already replaced. Its optimistic predicate must fail.
    try run(String(up.sql.prefix { $0 != ";" }))
    XCTAssertEqual(sqlite3_changes(db), 0)
    try run("UPDATE items SET value='new' WHERE id=2")
    try run(del.sql)
    XCTAssertEqual(sqlite3_changes(db), 0)
    try run("CREATE TABLE check_values(ok INT CHECK(ok=1))")
    try run("INSERT INTO check_values SELECT count(*)=3 AND max(id)=3 FROM items")
    try run("INSERT INTO check_values SELECT count(*)=1 FROM items WHERE value='O''Neil' AND id=1")
    try run("INSERT INTO check_values SELECT count(*)=1 FROM items WHERE value IS NULL AND calc=4")
  }

  func testMySQLSyncComparesDecimalsAtTheTargetAndKeepsTextDifferences() throws {
    let names = ["id", "amount", "note"]
    let target = DataSync(target: mysql.target, fields: [
      ["id", "bigint", "NO", "PRI", NSNull(), ""], ["amount", "decimal(18,2)", "NO", "", NSNull(), ""],
      ["note", "varchar(50)", "YES", "", NSNull(), ""],
    ], primary: [0], lite: false)
    let left = try ResultSlice(name: "a", columns: names, rows: [
      ["1", "12.0", "same"], ["2", "12", "12"], ["3", "12.01", "same"],
    ], primary: [0])
    let right = try ResultSlice(name: "b", columns: names, rows: [
      ["1", "12.00", "same"], ["2", "12.00", "12.00"], ["3", "12.00", "same"],
    ], primary: [0])
    let diff = ResultDifference(a: left, b: right)
    let pairs = try diff.pairs(key: [0])
    XCTAssertEqual(pairs.map(\.changed), [[1], [1, 2], [1]])
    XCTAssertThrowsError(try target.plan(diff, key: [0], selected: [pairs[0]], deleting: false)) {
      XCTAssertEqual($0.localizedDescription, L("row.noChange"))
    }
    let plan = try target.plan(diff, key: [0], selected: pairs, deleting: false)
    XCTAssertEqual(plan.updated, 2)
    let statements = plan.sql.components(separatedBy: "\n\n")
    XCTAssertEqual(statements.count, 2)
    XCTAssertFalse(statements[0].contains("`amount`"))
    XCTAssertTrue(statements[0].contains("SET `note` = '12'"))
    XCTAssertTrue(statements[1].contains("SET `amount` = 12.01"))
  }

  func testSyncIgnoresOnlyTrailingZerosBeyondTargetScale() throws {
    let names = ["id", "amount"]
    let target = DataSync(target: mysql.target, fields: [
      ["id", "int", "NO", "PRI", NSNull(), ""], ["amount", "decimal(18,1)", "NO", "", NSNull(), ""],
    ], primary: [0], lite: false)
    let left = try ResultSlice(name: "a", columns: names, rows: [["1", "12.00"], ["2", "12.01"]], primary: [0])
    let right = try ResultSlice(name: "b", columns: names, rows: [["1", "12.0"], ["2", "12.0"]], primary: [0])
    let diff = ResultDifference(a: left, b: right)
    let pairs = try diff.pairs(key: [0])
    let plan = try target.plan(diff, key: [0], selected: pairs, deleting: false)
    XCTAssertEqual(plan.updated, 1)
    XCTAssertTrue(plan.sql.contains("WHERE (`id` = 2"))
    XCTAssertTrue(plan.sql.contains("SET `amount` = '12.01'"))
    XCTAssertFalse(plan.sql.contains("`id` = 1"))
  }

  func testSyncDraftKeepsTheExactTextKey() throws {
    let id = "\u{feff}a"
    func slice(_ value: String) throws -> ResultSlice {
      try ResultSlice(name: "items", columns: ["id", "value"], rows: [[id, value]], primary: [0])
    }
    let delta = try ResultDifference(a: slice("new"), b: slice("old"))
    let target = DataSync(target: lite.target, fields: [["id", "TEXT", "1", "PRI", NSNull(), ""], fields[1]],
      primary: [0], lite: true)
    let plan = try target.plan(delta, key: [0], selected: delta.pairs(key: [0]), deleting: false)
    XCTAssertTrue(plan.sql.contains("`id` = '\(id)'"))
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let setup = "CREATE TABLE items(id TEXT PRIMARY KEY, value TEXT); INSERT INTO items VALUES ('a','old'),('\(id)','old');"
    XCTAssertEqual(sqlite3_exec(db, setup + plan.sql, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 1)
    XCTAssertEqual(sqlite3_exec(db, "DELETE FROM items WHERE id='\(id)' AND value='new'", nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 1)
  }

  func testSchemaPreviewQuotesNamesAndUsesVerifiedDeclarations() throws {
    let a = try SchemaSnapshot(entries: [SchemaEntry("id", "", [], ordinal: 1),
      SchemaEntry("new col", "", [], ordinal: 2)])
    let b = try SchemaSnapshot(entries: [a.entries[0]])
    let changes = SchemaDelta.align(a,b).filter { $0.status != .same }
    func preview(_ column: String) throws -> SyncPreview {
      try SchemaSync.plan(section: .columns, changes: changes, target: lite, from: a, to: b,
        ddl: "CREATE TABLE src(id INT, \(column))")
    }
    let insert = try preview("\"new col\" TEXT DEFAULT 'x,y'")
    XCTAssertEqual(insert.inserted, 1)
    XCTAssertTrue(insert.sql.contains("TEXT DEFAULT 'x,y'"))
    XCTAssertThrowsError(try preview("new col TEXT"))
    for invalid in ["UNIQUE", "NOT NULL", "NOT NULL DEFAULT NULL", "CHECK(1)",
                    "TEXT UNIQUE", "TEXT NOT  NULL", "TEXT NOT\tNULL DEFAULT NULL", "TEXT; DROP TABLE items"] {
      XCTAssertThrowsError(try preview("\"new col\" \(invalid)"), invalid)
    }
    for valid in ["TEXT NOT NULL\tDEFAULT 0", "TEXT not  null default 'NULL'", "TEXT NULL DEFAULT NULL",
                  "UNIQUE_ID", "NULL", "NOT NULL DEFAULT 1", "DEFAULT 'NOT NULL'", "TEXT DEFAULT 'a\\'"] {
      let plan = try preview("\"new col\" \(valid)")
      XCTAssertTrue(plan.sql.contains(valid), valid)
      var db: OpaquePointer?
      XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
      defer { sqlite3_close(db) }
      let setup = "CREATE TABLE items(id INT); INSERT INTO items VALUES (1);"
      XCTAssertEqual(sqlite3_exec(db, setup + plan.sql, nil, nil, nil), SQLITE_OK, valid)
    }
    let mysqlDDL = "CREATE TABLE src (\n  `id` int,\n  `new col` varchar(45) DEFAULT 'one,two'\n);"
    let alter = try SchemaSync.plan(section: .columns, changes: changes, target: mysql, from: a, to: b,
      ddl: mysqlDDL)
    XCTAssertEqual(alter.sql, "ALTER TABLE `db`.`items` ADD COLUMN `new col` varchar(45) DEFAULT 'one,two' AFTER `id`;")
    XCTAssertThrowsError(try SchemaSync.plan(section: .columns, changes: changes, target: mysql,
      from: a, to: b, ddl: mysqlDDL.replacingOccurrences(of: " DEFAULT 'one,two'", with: ", DROP INDEX x")))
    XCTAssertFalse(SchemaSync.accepts(.columns, changes: SchemaDelta.align(b, a), lite: false))
  }

  func testSchemaMatchesByteExactNamesInsteadOfUnicodeEquivalence() throws {
    let one = SchemaEntry("\u{e9}", "INT", [])
    let two = SchemaEntry("e\u{301}", "INT", [])
    let both = try SchemaSnapshot(entries: [one, two])
    let right = try SchemaSnapshot(entries: [two])
    XCTAssertEqual(SchemaDelta.align(both, right).map(\.status), [.removed, .same])
    let indexes = try SchemaSnapshot(.indexes, shape: lite, columns: [], rows: [
      [one.name, "0", "0", "a", "c", "0"], [two.name, "0", "0", "b", "c", "0"],
    ])
    XCTAssertEqual(indexes.entries.count, 2)
  }

  func testReportsRespectEngineAndStopOnlyNumericProcessID() {
    XCTAssertNil(ServerReport.grants.query(lite: true))
    XCTAssertNil(ServerReport.options.query(lite: false))
    XCTAssertEqual(ServerReport.processes.query(lite: false), "SHOW FULL PROCESSLIST")
    XCTAssertEqual(ServerReport.stopStatement(headers: ["User", "Id"], row: ["reader", "351"]), "KILL QUERY 351;")
    XCTAssertNil(ServerReport.stopStatement(headers: ["Id"], row: ["17; SELECT 2"]))
    XCTAssertNil(ServerReport.stopStatement(headers: ["Id"], row: [NSNull()]))
  }

  func testIndexPreviewAndDatabaseCopy() throws {
    let names = ["name","unique","seqno","name","origin","partial","sql","desc","coll"]
    let parts: Cells = [["ix", "0", "0", "value", "c", "0", "", "1", "NOCASE"]]
    let a = try SchemaSnapshot(.indexes, shape: lite, columns: names, rows: parts)
    let b = try SchemaSnapshot(entries: [])
    let index = try SchemaSync.plan(section: .indexes, changes: SchemaDelta.align(a, b), target: lite,
      from: a, to: b, ddl: "")
    XCTAssertEqual(index.sql, "CREATE INDEX `main`.`ix` ON `items` (`value` COLLATE `NOCASE` DESC);")
    let copy = try TableChange.copy(mysql, to: "items", data: true, fields: fields, in: "two`db")
    XCTAssertEqual(copy.destinationDatabase, "two`db")
    XCTAssertTrue(copy.sql.contains("CREATE TABLE `two``db`.`items` LIKE `db`.`items`;"))
    XCTAssertFalse(copy.sql.contains("calc"))
    XCTAssertThrowsError(try TableChange.copy(lite, to: "other", data: true, fields: fields, in: "attached"))
    XCTAssertThrowsError(try TableChange.copy(mysql, to: "items", data: false, fields: [], in: "db"))
  }
}
