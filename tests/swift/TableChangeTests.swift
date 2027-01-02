import Foundation
import XCTest

@testable import SQLPier

final class TableChangeTests: XCTestCase {
  let mysql = TableShape(database: "sales", table: "orders", lite: false, view: false)
  let lite = TableShape(database: "main", table: "orders", lite: true, view: false)
  let profile: Object = ["id": "local", "revision": 7, "database": "other"]
  let fields: Cells = [
    ["id", "INTEGER", "NO", "PRI", NSNull(), "", "CREATE TABLE orders (id INTEGER PRIMARY KEY);"]
  ]

  func testGeneratedCommandsAndQuotedNames() throws {
    for shape in [mysql, lite] {
      let sql = try ColumnDraft.create(
        database: shape.database, name: shape.table,
        columns: [
          ColumnDraft(name: "item", type: "TEXT", value: "a'; DELETE FROM t; --")
        ], lite: shape.lite)
      let create = try TableChange.create(shape, sql: sql)
      XCTAssertEqual(create.statements, 1)
      XCTAssertNil(create.confirmation)
      let rename = try TableChange.rename(shape, to: "odd\u{60}; DROP TABLE t;")
      XCTAssertEqual(SQLScript(rename.sql, lite: shape.lite).statements.count, 1)
      XCTAssertEqual(rename.destination, "odd\u{60}; DROP TABLE t;")
      XCTAssertNil(rename.confirmation)
      XCTAssertEqual(rename.affectedShapes.map(\.target), [shape.target, rename.destinationShape.target])
      let column = try TableChange.alter(shape, sql: shape.rename("item", to: "label"))
      XCTAssertNil(column.confirmation)
      let draft = IndexDraft(shape: shape, columns: [IndexColumn(name: "item", type: "VARCHAR(64)")],
        name: "idx", kind: .unique)
      let index = try TableChange.alter(shape, sql: draft.sql())
      XCTAssertEqual(index.statements, 1)
      let drop = try TableChange.removeTable(shape, empty: false)
      XCTAssertNotNil(drop.confirmation)
      XCTAssertEqual(drop.sql, "DROP TABLE " + shape.target + ";")
      let clear = try TableChange.removeTable(shape, empty: true)
      XCTAssertNotNil(clear.confirmation)
      XCTAssertTrue(clear.sql.hasPrefix(shape.lite ? "DELETE FROM " : "TRUNCATE TABLE "))
      for part in [TableChange.Part.column, .index] {
        let removal = try TableChange.remove(shape, part, name: "item")
        XCTAssertNotNil(removal.confirmation)
        XCTAssertEqual(removal.sqliteIndex, shape.lite && part == .index ? "item" : nil)
      }
    }
    XCTAssertNotNil(try TableChange.remove(mysql, .foreignKey, name: "fk").confirmation)
    XCTAssertThrowsError(try TableChange.remove(lite, .foreignKey, name: "fk"))
    XCTAssertThrowsError(try TableChange.remove(mysql, .index, name: "PRIMARY"))
    XCTAssertThrowsError(try TableChange.remove(lite, .index, name: "sqlite_autoindex_orders_1"))
  }

  func testNoRawOrMisboundStatement() throws {
    for sql in [
      "DROP TABLE " + mysql.target, "ALTER TABLE other ADD x INT;",
      "ALTER TABLE " + mysql.target + "\n  DROP COLUMN id;",
      "ALTER TABLE " + mysql.target + " ADD COLUMN x INT, DROP COLUMN id;",
      "ALTER TABLE " + mysql.target + " ADD COLUMN x INT,\n DROP COLUMN id;",
      "CREATE INDEX i ON other (x) COMMENT ' ON " + mysql.target + " (';",
      "ALTER TABLE " + mysql.target + " ADD z INT; SELECT 1;",
      "ALTER TABLE " + mysql.target + " ADD z INT /*! , DROP id */;",
      "ALTER TABLE " + mysql.target + " ADD z TEXT DEFAULT 'a\\'b';",
    ] {
      XCTAssertThrowsError(try TableChange.alter(mysql, sql: sql))
    }
    XCTAssertThrowsError(try TableChange.create(mysql, sql: "CREATE TABLE other (id int);"))
    XCTAssertThrowsError(
      try TableChange.removeTable(
        .init(database: "sales", table: "view", lite: false, view: true), empty: false))
    let change = try TableChange.rename(lite, to: "new")
    XCTAssertNil(SchemaExecution(profile: profile, change: change) { _ in XCTFail() })
    XCTAssertNil(SchemaExecution(profile: ["id": "demo"], change: change) { _ in XCTFail() })
    XCTAssertNil(
      SchemaExecution(profile: ["id": "s", "sqlite": "local", "readonly": true], change: change) {
        _ in XCTFail()
      })
    XCTAssertNil(
      SchemaExecution(
        profile: ["id": "s", "sqlite": "local"], change: change,
        example: ("user-query", "lease")
      ) { _ in XCTFail() })
  }

  func testDesignerSpecificAlterActions() throws {
    let start = "ALTER TABLE " + mysql.target
    let built = [
      start + "\n  DROP INDEX " + SQL.ident("old") + ",\n  ADD UNIQUE INDEX " + SQL.ident("new")
        + " (id, customer);",
      start + "\n    DEFAULT CHARACTER SET utf8mb4,\n    COMMENT='line,\nDROP COLUMN id';",
      start + "\n  MODIFY COLUMN amount DECIMAL(10,2) DEFAULT 0,\n  CHANGE COLUMN note label TEXT;",
      start + " ADD CONSTRAINT fk FOREIGN KEY (region) REFERENCES regions(id);",
    ]
    for statement in built {
      XCTAssertEqual(try TableChange.alter(mysql, sql: statement).sql, statement)
    }
    XCTAssertThrowsError(
      try TableChange.alter(mysql, sql: start + "\n  DROP INDEX " + SQL.ident("old") + ";"))
  }

  func testCopyAndAtomicSQLiteChanges() throws {
    for shape in [mysql, lite] {
      let schemaOnly = try TableChange.copy(shape, to: "clone", data: false, fields: fields)
      XCTAssertEqual(schemaOnly.affectedShapes.map(\.target), [SQL.qualified(shape.database, "clone")])
      XCTAssertEqual(schemaOnly.statements, 1)
      XCTAssertNil(schemaOnly.confirmation)
      let copy = try TableChange.copy(shape, to: "clone", data: true, fields: fields)
      XCTAssertEqual(copy.statements, shape.lite ? 4 : 3)
      XCTAssertEqual(copy.sql.hasPrefix("BEGIN IMMEDIATE;"), shape.lite)
      XCTAssertTrue(copy.sql.hasSuffix("COMMIT;"))
      XCTAssertEqual(copy.destination, "clone")
    }
    let alter =
      "BEGIN IMMEDIATE;\n" + lite.rename("a", to: "aa") + "\n"
      + lite.rename("b", to: "bb") + "\nCOMMIT;"
    XCTAssertEqual(try TableChange.alter(lite, sql: alter).statements, 4)
    let insert = "ALTER TABLE " + lite.target + " ADD COLUMN `email` TEXT;"
    let mixed = alter.replacingOccurrences(of: lite.rename("b", to: "bb"), with: insert)
    XCTAssertEqual(try TableChange.alter(lite, sql: mixed).statements, 4)
    let accent = TableShape(database: "main", table: "é", lite: true, view: false)
    let different = mixed.replacingOccurrences(of: lite.target, with: SQL.qualified("main", "e\u{301}"))
    XCTAssertThrowsError(try TableChange.alter(accent, sql: different))
    for invalid in [
      insert.replacingOccurrences(of: lite.target, with: "`main`.`other`"),
      insert.replacingOccurrences(of: "ADD COLUMN", with: "DROP COLUMN"),
      insert.replacingOccurrences(of: "TEXT;", with: "TEXT, DROP COLUMN id;"),
      insert + " DELETE FROM orders;",
    ] {
      XCTAssertThrowsError(try TableChange.alter(lite, sql: mixed.replacingOccurrences(of: insert, with: invalid)))
    }
    XCTAssertThrowsError(
      try TableChange.alter(
        lite,
        sql: alter.replacingOccurrences(
          of: "RENAME COLUMN", with: "DROP COLUMN")))
  }

  func testDesignerMarksOnlyEscapedMySQLValues() throws {
    let column = ColumnDraft(name: "note", type: "VARCHAR(64)", value: #"C:\临时\'x; DROP TABLE t; -- "#)
    for shape in [mysql, lite] {
      let change = try TableChange.create(shape, columns: [column], options: TableOptions(),
        server: nil, keys: TableKeys())
      XCTAssertEqual(change.ddlEscapes, !shape.lite)
      XCTAssertEqual(change.statements, 1)
      XCTAssertFalse(change.sql.contains("CONVERT("))
    }
    let sql = "ALTER TABLE " + mysql.target + " ADD COLUMN note TEXT DEFAULT 'x\\'y';"
    XCTAssertThrowsError(try TableChange.alter(mysql, sql: sql, generatedLiterals: true))
  }

  func testCopyPartialUnknownAndNoReplay() throws {
    let copy = try TableChange.copy(mysql, to: "clone", data: true, fields: fields)
    var frames = [Object]()
    var outcomes = [String]()
    let operation = try XCTUnwrap(
      SchemaExecution(
        profile: profile, change: copy,
        send: { request, reply in
          frames.append(request)
          switch request.str("op") {
          case "start": reply(.failure(PierError("timeout")))
          case "receipt": reply(.success(["job": "copy", "lease": "operation"]))
          case "page":
            reply(
              .success([
                "done": true, "sets": 1, "affected": 0,
                "error": "MySqlError { ERROR 1062 (23000): existing id }",
              ]))
          case "close": reply(.success(true))
          default: XCTFail()
          }
        },
        report: { result in
          if case .indeterminate(let text) = result { outcomes.append(text) } else { XCTFail() }
        }))
    try operation.apply()
    try operation.apply()
    operation.check()
    XCTAssertEqual(frames.map { $0.str("op") }, ["start", "receipt", "page", "close"])
    XCTAssertEqual(frames[0].str("database"), "sales")
    XCTAssertEqual(frames[0].str("sql"), copy.sql)
    XCTAssertEqual(frames[0].str("requestID"), frames[1].str("requestID"))
    XCTAssertTrue(frames[0].flag("confirmed"))
    XCTAssertTrue(frames[0].str("lease").isEmpty)
    XCTAssertEqual(frames[0].str("session"), frames[3].str("session"))
    XCTAssertTrue(outcomes.first?.contains(L("tableChange.partial")) == true)
  }

  func testSampleReleasesResultButNeverTab() throws {
    var calls: [String] = []
    let change = try TableChange.rename(lite, to: "new")
    let operation = try XCTUnwrap(
      SchemaExecution(
        profile: ["id": "demo"], change: change,
        example: ("sample-tab", "sample-lease"),
        send: { frame, done in
          calls.append(frame.str("op"))
          switch frame.str("op") {
          case "start":
            XCTAssertEqual(frame.str("session"), "sample-tab")
            XCTAssertEqual(frame.str("lease"), "sample-lease")
            done(.success(["job": "ddl", "lease": "sample-lease"]))
          case "page": done(.success(["done": true, "sets": 1, "affected": 0, "error": NSNull()]))
          case "release":
            XCTAssertEqual(frame.str("job"), "ddl")
            done(.success(true))
          default: XCTFail()
          }
        },
        report: { result in
          if case .applied = result { calls.append("success") } else { XCTFail() }
        }))
    try operation.apply()
    XCTAssertEqual(calls, ["start", "page", "release", "success"])
  }

  func testSampleFailureRollsBackOnlyItsOwnTransactionAndDoesNotReplay() throws {
    let change = try TableChange.copy(lite, to: "clone", data: true, fields: fields)
    for rollbackFailed in [false, true] {
      var requests = [Object]()
      var releases = [String]()
      var outcome: SchemaExecution.Outcome?
      let operation = try XCTUnwrap(
        SchemaExecution(
          profile: ["id": "demo"], change: change, example: ("example", ""),
          send: { request, reply in
            switch request.str("op") {
            case "start":
              XCTAssertEqual(request.str("session"), "example")
              XCTAssertEqual(request.str("lease"), requests.isEmpty ? "" : "current")
              requests.append(request)
              reply(.success(["job": "job\(requests.count)", "lease": "current"]))
            case "page":
              if request.str("job") == "job1" {
                reply(.success(["done": true, "sets": 1, "error": "table clone already exists"]))
              } else {
                reply(
                  .success(
                    [
                      "done": true, "sets": 1, "affected": 0, "error": NSNull(),
                      "transactionActive": rollbackFailed,
                    ] as Object))
              }
            case "release":
              releases.append(request.str("job"))
              reply(.success(true))
            default: XCTFail()
            }
          }, report: { outcome = $0 }))
      try operation.apply()
      try operation.apply()
      XCTAssertEqual(requests.map { $0.str("sql") }, [change.sql, "ROLLBACK;"])
      XCTAssertEqual(Set(requests.map { $0.str("requestID") }).count, 2)
      XCTAssertEqual(releases, ["job2", "job1"])
      switch outcome {
      case .rejected(let reason):
        XCTAssertFalse(rollbackFailed)
        XCTAssertTrue(reason.contains("clone"))
      case .indeterminate: XCTAssertTrue(rollbackFailed)
      default: XCTFail()
      }
    }
  }

  func testExplicitRejectionCanBeCorrectedAndUnknownIsNotSuccess() throws {
    let change = try TableChange.rename(mysql, to: "new")
    for status in ["duplicate", "malformed", "lost", "active"] {
      var calls = [String]()
      let operation = try XCTUnwrap(
        SchemaExecution(
          profile: profile, change: change,
          send: { frame, done in
            calls.append(frame.str("op"))
            switch frame.str("op") {
            case "start": done(.success(["job": "ddl", "lease": "private"]))
            case "page":
              var data: Object = ["done": true, "sets": 1, "affected": 0, "error": NSNull()]
              switch status {
              case "duplicate":
                data["sets"] = 0
                data["error"] = "MySqlError { ERROR 1050 (42S01): duplicate }"
              case "malformed": data.removeValue(forKey: "affected")
              case "lost": data["sessionLost"] = true
              default: data["transactionActive"] = true
              }
              done(.success(data))
            case "close": done(.success(true))
            default: XCTFail()
            }
          },
          report: { result in
            switch result {
            case .rejected: XCTAssertEqual(status, "duplicate")
            case .missing: XCTAssertEqual(status, "malformed")
            case .indeterminate: XCTAssertTrue(["lost", "active"].contains(status))
            case .applied: XCTFail()
            }
          }))
      try operation.apply()
      try operation.apply()
      operation.dismiss()
      XCTAssertEqual(calls.filter { $0 == "start" }.count, 1)
      XCTAssertEqual(calls.last, "close")
    }
  }
}
