import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class DatabaseWorkflowTests: XCTestCase {
  private let profile: Object = ["id": "local", "revision": 7, "database": "old"]
  private let done: Object = ["done": true, "sets": 1, "affected": 1, "error": NSNull()]
  private let receipt: Object = ["job": "job-1", "lease": "lease-1"]
  private var server: MySQLCatalog {
    try! MySQLCatalog(rows: [
      ["engine", "InnoDB", "DEFAULT", NSNull()],
      ["encoding", "utf8mb4", "utf8mb4_general_ci", "Yes"],
      ["encoding", "utf8mb4", "utf8mb4_bin", ""],
      ["encoding", "latin1", "latin1_bin", ""],
      ["database", "latin1", "latin1_bin", NSNull()],
    ])
  }

  func testNamesAndActualDefaults() throws {
    let defaults = DatabaseSheet.serverDefaults([
      ["character_set_database", "latin1"], ["collation_database", "latin1_bin"],
      ["character_set_server", "utf8mb4"], ["collation_server", "utf8mb4_bin"],
      ["collation_server", "bad;value"],
    ])
    XCTAssertNotEqual(defaults, server.database)
    XCTAssertEqual(defaults, CharacterOptions(charset: "utf8mb4", collation: "utf8mb4_bin"))
    let target = SQL.ident("shop")
    XCTAssertEqual(
      try DatabaseAction.create.statement(name: "shop", server: server),
      "CREATE DATABASE \(target);")
    XCTAssertEqual(
      try DatabaseAction.alter.statement(name: "shop", encoding: defaults, server: server),
      "ALTER DATABASE \(target) DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_bin;")
    XCTAssertEqual(try DatabaseAction.drop.statement(name: "shop"), "DROP DATABASE \(target);")
    XCTAssertThrowsError(try DatabaseAction.alter.statement(name: "shop"))
    XCTAssertThrowsError(
      try DatabaseAction.create.statement(
        name: "shop",
        encoding: .init(charset: "latin1", collation: "utf8mb4_bin"), server: server))
    for name in ["", " ", "db\n", "d\0b", "db ", String(repeating: "界", count: 65)] {
      XCTAssertThrowsError(try DatabaseAction.create.statement(name: name))
    }
    XCTAssertNoThrow(try DatabaseAction.create.statement(name: String(repeating: "界", count: 64)))
    let name = "项目\u{60}; DROP DATABASE y; --"
    let ddl = try DatabaseAction.create.statement(name: name)
    XCTAssertTrue(ddl.contains("\u{60}\u{60}"))
    XCTAssertEqual(SQLScript(ddl, lite: false).statements.count, 1)
  }

  func testRefuseInvalidWrites() throws {
    for blocked: Object in [
      [:], ["id": "demo"], ["id": "a", "readonly": true], ["id": "a", "sqlite": "file"],
    ] {
      XCTAssertNil(
        SchemaExecution(profile: blocked, send: { _, _ in XCTFail() }) { _ in XCTFail() })
    }
    let operation = try XCTUnwrap(
      SchemaExecution(profile: profile, send: { _, _ in XCTFail() }) { _ in XCTFail() })
    XCTAssertThrowsError(try operation.create(name: "", encoding: .init(), server: server))
  }

  private var frames = [Object]()
  private var replies = [(Result<Any, Error>) -> Void]()
  private var events = [String]()
  private func submitted() throws -> SchemaExecution {
    let action = try XCTUnwrap(
      SchemaExecution(
        profile: profile,
        send: { frame, reply in
          self.frames.append(frame)
          self.replies.append(reply)
        }
      ) {
        switch $0 {
        case .missing: self.events.append("pending")
        case .applied: self.events.append("complete")
        case .rejected: self.events.append("denied")
        case .indeterminate: self.events.append("unknown")
        }
      })
    try action.create(name: "shop", encoding: .init(), server: server)
    return action
  }

  func testMissingReceiptNeverRepeatsCreate() throws {
    let session = try submitted()
    replies[0](.failure(PierError("disconnected")))
    replies[1](.failure(PierError("wait")))
    try session.create(name: "wrong", encoding: .init(), server: server)
    XCTAssertEqual(events, ["pending"])
    session.check()
    session.check()
    replies[2](.success(receipt))
    replies[3](.success(done))
    session.dismiss()
    XCTAssertEqual(events, ["pending", "complete"])
    XCTAssertEqual(frames.map { $0.str("op") }, ["start", "receipt", "receipt", "page", "close"])
    XCTAssertTrue(frames[0].flag("confirmed"))
    XCTAssertEqual(frames[0].num("revision"), 7)
    XCTAssertNotNil(UUID(uuidString: frames[0].str("session")))
    XCTAssertEqual(frames[0].str("sql"), "CREATE DATABASE " + SQL.ident("shop") + ";")
    XCTAssertTrue(frames.dropFirst().allSatisfy { $0["sql"] == nil && $0["confirmed"] == nil })
    for key in ["id", "session", "requestID"] {
      XCTAssertEqual(frames[0].str(key), frames[1].str(key))
      XCTAssertEqual(frames[1].str(key), frames[2].str(key))
    }
    XCTAssertEqual(frames[0].str("session"), frames[4].str("session"))
    XCTAssertEqual(frames[4].str("lease"), "lease-1")
    XCTAssertEqual(frames[3].str("job"), "job-1")
    XCTAssertTrue(frames[3].flag("typed"))
    XCTAssertEqual(frames[3].num("waitMs"), 350)
    XCTAssertEqual(frames[3]["observed"] as? Int, 0)
    replies[4](.success(true))
  }

  func testRepeatedClicksStaleReplyAndPageRecovery() throws {
    let action = try submitted()
    for _ in 0..<3 { try action.create(name: "new", encoding: .init(), server: nil) }
    XCTAssertEqual(frames.count, 1)
    replies[0](.success(receipt))
    replies[0](.success(receipt))
    replies[1](.failure(PierError("page timeout")))
    XCTAssertEqual(events, ["pending"])
    action.check()
    action.check()
    replies[1](.success(["done": true, "error": "stale"]))
    XCTAssertEqual(events, ["pending"])
    replies[2](.success(done))
    XCTAssertEqual(events, ["pending", "complete"])
    XCTAssertEqual(frames.map { $0.str("op") }, ["start", "page", "page", "close"])
    replies[3](.success(true))
  }

  func testRefusedAndLostConnections() throws {
    let duplicate = "MySqlError { ERROR 1007 (HY000): database exists }"
    for mode in ["refused", "server", "lost", "disconnect", "worker", "bad"] {
      frames = []
      replies = []
      events = []
      let action = try submitted()
      if mode == "refused" {
        replies[0](.failure(PierError("denied", serverReply: true)))
      } else {
        replies[0](.success(receipt))
        XCTAssertTrue(frames[1].flag("typed"))
        var page: Object = ["done": true]
        switch mode {
        case "server": page["error"] = duplicate
        case "lost":
          page["error"] = duplicate
          page["sessionLost"] = true
        case "disconnect": page["error"] = "IoError { Connection lost }"
        case "worker": page["error"] = "worker stopped"
        default: break
        }
        replies[1](.success(page))
      }
      action.dismiss()
      action.check()
      if mode == "bad" { replies[2](.success(done)) }
      let rejected = mode == "refused" || mode == "server"
      XCTAssertEqual(events, [rejected ? "denied" : mode == "bad" ? "pending" : "unknown"])
      let expected =
        mode == "bad" ? ["start", "page", "page", "close"] : ["start", "page", "close"]
      XCTAssertEqual(
        frames.map { $0.str("op") }, mode == "refused" ? ["start"] : expected)
      if mode != "refused" { replies.last?(.success(true)) }
    }
  }

  func testDismissWithoutLeaseKeepsOutcomeUnknown() throws {
    let action = try submitted()
    var closed = [Bool]()
    action.onClose = { closed.append($0) }
    replies[0](.failure(PierError("timeout")))
    replies[1](.failure(PierError("not available")))
    action.dismiss()
    action.dismiss()
    action.check()
    XCTAssertEqual(closed, [false])
    XCTAssertEqual(events, ["pending"])
    XCTAssertEqual(frames.map { $0.str("op") }, ["start", "receipt"])
  }

  func testDismissWaitsForJobAndReleasesOnlyItsLease() throws {
    let action = try submitted()
    var closes = 0
    var result = [Bool]()
    action.onClosing = { closes += 1 }
    action.onClose = { result.append($0) }
    replies[0](.success(receipt))
    replies[1](.failure(PierError("page timeout")))
    action.dismiss()
    action.dismiss()
    XCTAssertEqual(closes, 1)
    XCTAssertEqual(frames.map { $0.str("op") }, ["start", "page", "page"])
    replies[2](.success(done))
    XCTAssertEqual(frames[3].str("op"), "close")
    XCTAssertEqual(frames[3].str("session"), frames[0].str("session"))
    XCTAssertEqual(frames[3].str("lease"), "lease-1")
    replies[3](.failure(PierError("close failed")))
    replies[3](.success(true))
    XCTAssertEqual(result, [false])
    XCTAssertEqual(events, ["pending"])
  }

  func testCreatedAndCleanupOutcomesAreIndependent() throws {
    let action = try submitted()
    var closed = [Bool]()
    action.onClose = { closed.append($0) }
    replies[0](.success(receipt))
    replies[1](.success(done))
    XCTAssertTrue(closed.isEmpty)
    replies[2](.success(false))
    action.check()
    try action.create(name: "new", encoding: .init(), server: nil)
    XCTAssertEqual(events, ["complete"])
    XCTAssertEqual(closed, [false])
    XCTAssertEqual(frames.count, 3)
  }

  func testSQLiteCopyRedirectsOnlySelfReferences() throws {
    let table = TableShape(database: "main", table: "node", lite: true, view: false)
    let ddl = """
      CREATE TABLE node (id INTEGER PRIMARY KEY, parent REFERENCES /* parent */ [NoDe](id),
        a REFERENCES other(id), b REFERENCES node, c TEXT DEFAULT 'REFERENCES node',
        "REFERENCES" TEXT, -- REFERENCES node
        FOREIGN KEY (id) REFERENCES "node"(id) ON DELETE CASCADE)
      """
    let fields: Cells = [["id", "INTEGER", "NO", "PRI", NSNull(), "", ddl]]
    for data in [false, true] {
      let sql = try table.copyStatement(to: "new`node", data: data, fields: fields)
      XCTAssertTrue(sql.contains("REFERENCES /* parent */ `new``node`(id)"))
      XCTAssertTrue(sql.contains("REFERENCES other(id), b REFERENCES `new``node`,"))
      XCTAssertTrue(sql.contains("DEFAULT 'REFERENCES node'"))
      XCTAssertTrue(sql.contains("-- REFERENCES node\n"))
      XCTAssertTrue(sql.contains("REFERENCES `new``node`(id) ON DELETE CASCADE"))
    }
    let unicode = TableShape(database: "main", table: "a'🌊", lite: true, view: false)
    let quoted: Cells = [["id", "", "", "", NSNull(), "", "CREATE TABLE `a'🌊`(id REFERENCES 'a''🌊')"]]
    XCTAssertTrue(try unicode.copyStatement(to: "b", data: false, fields: quoted).contains("REFERENCES `b`"))
  }

  func testSQLiteCopiedTreeIsIndependent() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let ddl = "CREATE TABLE node(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES node(id) ON DELETE CASCADE)"
    let fields: Cells = [
      ["id", "INTEGER", "NO", "PRI", NSNull(), "", ddl],
      ["parent", "INTEGER", "YES", "", NSNull(), "", NSNull()],
    ]
    let table = TableShape(database: "main", table: "node", lite: true, view: false)
    let copy = try TableChange.copy(table, to: "tree", data: true, fields: fields)
    func execute(_ sql: String, line: UInt = #line) {
      let code = sqlite3_exec(db, sql, nil, nil, nil)
      XCTAssertEqual(code, SQLITE_OK, String(cString: sqlite3_errmsg(db)), line: line)
    }
    execute("PRAGMA foreign_keys=ON; \(ddl); INSERT INTO node VALUES (1,NULL),(2,1);")
    execute(copy.sql)
    let before = sqlite3_total_changes(db)
    execute("DELETE FROM node WHERE id=1;")
    XCTAssertEqual(sqlite3_total_changes(db) - before, 2)
    execute("DELETE FROM tree WHERE id=1;")
    XCTAssertEqual(sqlite3_total_changes(db) - before, 4)
  }

  func testCopyStructureAndWritableColumns() throws {
    let shape = TableShape(database: "db", table: "things", lite: false, view: false)
    let columns: Cells = [
      ["id", "bigint", "NO", "PRI", NSNull(), "auto_increment"],
      ["value", "int", "YES", "", NSNull(), "DEFAULT_GENERATED"],
      ["total", "int", "YES", "", NSNull(), "STORED GENERATED"],
    ]
    let create = try shape.copyStatement(to: "other", data: false, fields: [])
    XCTAssertTrue(create.contains(" LIKE "))
    XCTAssertFalse(create.contains("INSERT"))
    let copy = try shape.copyStatement(to: "other", data: true, fields: columns)
    XCTAssertTrue(copy.contains("INSERT INTO"))
    XCTAssertTrue(copy.contains(SQL.ident("value")))
    XCTAssertFalse(copy.contains("total"))
    XCTAssertThrowsError(try shape.copyStatement(to: "things", data: false, fields: []))
    XCTAssertThrowsError(try shape.copyStatement(to: "other", data: true, fields: []))
    let sqlite = TableShape(database: "main", table: "a(b", lite: true, view: false)
    let ddl =
      #"CREATE TABLE "a(b"(id INTEGER PRIMARY KEY, val TEXT DEFAULT 'a(b', gen INT AS (id+1)) STRICT"#
    let fields: Cells = [
      ["id", "", "NO", "PRI", NSNull(), "", ddl],
      ["val", "TEXT", "YES", "", "a(b", "", NSNull()],
      ["gen", "", "YES", "", NSNull(), "VIRTUAL GENERATED", NSNull()],
    ]
    let cloned = try sqlite.copyStatement(to: "copy", data: true, fields: fields)
    XCTAssertTrue(
      cloned.contains("INTEGER PRIMARY KEY, val TEXT DEFAULT 'a(b', gen INT AS (id+1)) STRICT;"))
    XCTAssertTrue(
      cloned.hasSuffix(
        "SELECT " + SQL.ident("id") + ", " + SQL.ident("val") + " FROM " + sqlite.target + ";"))
    XCTAssertFalse(
      try sqlite.copyStatement(to: "copy", data: false, fields: fields).contains("INSERT"))
    XCTAssertThrowsError(try sqlite.copyStatement(to: "A(B", data: false, fields: fields))
    for bad in ["CREATE VIRTUAL TABLE t USING fts5(x)", "CREATE TABLE t(x); DROP TABLE victim"] {
      XCTAssertThrowsError(
        try sqlite.copyStatement(
          to: "copy", data: false,
          fields: [["id", "", "", "", "", "", bad]]))
    }
  }
}
