import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class ScriptTests: XCTestCase {
  let zero = NSRange(location: 0, length: 0)

  private func format(_ sql: String, lite: Bool) -> String {
    SQLScript(sql, lite: lite).formatted(NSRange(location: 0, length: sql.utf16.count))
  }

  func testAmbiguousMySQLBoundaryRequiresExplicitRange() throws {
    let first = #"SELECT 'path\';"#
    let sql = first + "\nSELECT 2;"
    let script = SQLScript(sql, lite: false)
    XCTAssertThrowsError(try script.executable(zero))
    XCTAssertThrowsError(try script.executable(NSRange(location: sql.utf16.count - 2, length: 0)))
    XCTAssertEqual(try script.executable(script.text.range(of: first)), first)
    XCTAssertEqual(try script.executable(zero, all: true), sql)
    XCTAssertEqual(try SQLScript(sql, lite: true).executable(zero), first)
    let safe = #"SELECT 'path\\';"#
    XCTAssertEqual(try SQLScript(safe + " SELECT 2;", lite: false).executable(zero), safe)
    XCTAssertEqual(try SQLScript("SELECT 0; " + sql, lite: false).executable(zero), "SELECT 0;")
    let quoted = #"SELECT 'a\';b\'c'; SELECT 2;"#
    XCTAssertThrowsError(try SQLScript(quoted, lite: false).executable(zero))
  }

  func testSQLiteEditorLimitUsesOnlyExecutedText() throws {
    let one = "SELECT ';';\n"
    let valid = String(repeating: one, count: 128)
    let script = SQLScript(valid + "SELECT 129", lite: true)
    XCTAssertThrowsError(try script.executable(zero, all: true))
    XCTAssertThrowsError(try script.executable(NSRange(location: 0, length: script.text.length)))
    XCTAssertEqual(try script.executable(zero), "SELECT ';';")
    XCTAssertEqual(try script.executable(NSRange(location: 0, length: valid.utf16.count)), valid)
    XCTAssertEqual(try SQLScript(valid, lite: true).executable(zero, all: true), valid)
  }

  func testProcedureAndDelimiterAtCaret() throws {
    for terminator in ["$$", "//", ";;", "||", "!!"] {
      let command = """
        CREATE PROCEDURE `采购🌊`()
        BEGIN
          SELECT 'A\(terminator)B;C', 'it''s;', 1; -- \(terminator)
          /* \(terminator) */ SELECT "a""b;", `c;d`;
        END
        """
      let sql =
        "SELECT 0;\r\n delimiter \(terminator)\r\n\(command)\(terminator)\r\nDELIMITER ;\nSELECT 9;"
      let script = SQLScript(sql, lite: false)
      XCTAssertEqual(script.statements.count, 3)
      let caret = NSRange(location: script.text.range(of: "采购").location, length: 0)
      let stmt = try script.executable(caret).trimmingCharacters(in: .whitespacesAndNewlines)
      XCTAssertEqual(stmt, command + ";")
      let full = try script.executable(zero, all: true)
      XCTAssertFalse(full.uppercased().contains("DELIMITER"))
      XCTAssertTrue(full.contains(command + ";"))
      XCTAssertTrue(full.hasPrefix("SELECT 0;"))
      XCTAssertTrue(full.hasSuffix("SELECT 9;"))
      let selection = script.text.range(of: command + terminator)
      XCTAssertEqual(try script.executable(selection), command + ";")
      let escaped = command.replacingOccurrences(of: "\"\"", with: "\\\"")
      let ambiguous = SQLScript(sql.replacingOccurrences(of: command, with: escaped), lite: false)
      XCTAssertThrowsError(try ambiguous.executable(caret))
      XCTAssertEqual(try ambiguous.executable(selection), escaped + ";")
      XCTAssertTrue(try ambiguous.executable(zero, all: true).contains(escaped + ";"))
      XCTAssertThrowsError(
        try script.executable(NSRange(location: selection.location, length: selection.length - 1)))
    }
  }

  func testBoundariesAndComments() throws {
    let source = "SELECT '🌊;a';\n/* comment ; */ SELECT 2; -- trailing ;"
    let script = SQLScript(source, lite: false)
    XCTAssertEqual(script.statements.count, 2)
    XCTAssertEqual(try script.executable(zero), "SELECT '🌊;a';")
    let last = NSRange(location: source.utf16.count, length: 0)
    XCTAssertEqual(try script.executable(last), "")
    XCTAssertNil(script.range(zero, scope: .selection))
    XCTAssertNil(script.range(NSRange(location: NSNotFound, length: 0), scope: .automatic))
    XCTAssertEqual(SQLScript("#hi\n-- hello\n/* X */", lite: false).statements.count, 0)
    XCTAssertEqual(SQLScript("/*!80000 SELECT 1 */;", lite: false).statements.count, 1)
    XCTAssertEqual(SQLScript("/*M! SELECT 1 */;", lite: false).statements.count, 1)
    let quoted = "SELECT 'DELIMITER $$', `a;b`; -- DELIMITER ;"
    XCTAssertEqual(try SQLScript(quoted, lite: false).executable(zero, all: true), quoted)
    XCTAssertEqual(try SQLScript("\u{feff}SELECT 1;", lite: false).executable(zero), "SELECT 1;")
    for bad in ["DELIMITER ", "DELIMITER $$ x", "DELIMITER \\", "DELIMITER '"] {
      let s = SQLScript(bad + "\nSELECT 2;", lite: false)
      XCTAssertThrowsError(try s.executable(zero, all: true))
      XCTAssertThrowsError(try s.executable(zero))
    }
  }

  func testSQLiteTriggerIsOneStatementAndExecutes() throws {
    let ddl = """
      CREATE TRIGGER log_write AFTER INSERT ON source
      BEGIN
        INSERT INTO records VALUES(CASE WHEN NEW.id=1 THEN 'one;🌊' ELSE 'n' END);
        INSERT INTO records VALUES('two;');
      END;
      """
    let script = SQLScript(ddl + "\nSELECT [x;y] FROM target; --end", lite: true)
    XCTAssertEqual(script.statements.count, 2)
    let command = try script.executable(
      NSRange(location: script.text.range(of: "two").location, length: 0))
    XCTAssertEqual(command, ddl)
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    XCTAssertEqual(
      sqlite3_exec(db, "CREATE TABLE source(id); CREATE TABLE records(value);", nil, nil, nil),
      SQLITE_OK)
    XCTAssertEqual(sqlite3_exec(db, command, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_exec(db, "INSERT INTO source VALUES(1)", nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_total_changes(db), 3)
    let dialect = "SELECT 'x\\';--no-space;\n SELECT [x;y];"
    XCTAssertEqual(SQLScript(dialect, lite: true).statements.count, 2)
    XCTAssertEqual(SQLScript(dialect, lite: false).statements.count, 1)
  }

  func testDelimiterHistorySurvivesReopening() throws {
    let original =
      "DELIMITER $$\nCREATE PROCEDURE p() BEGIN SELECT '🌊;'; DELETE FROM drafts; END$$\nDELIMITER ;\nSELECT 9;"
    let script = SQLScript(original, lite: false)
    let point = NSRange(location: script.text.range(of: "DELETE").location, length: 0)
    let saved = try XCTUnwrap(script.historySource(point, all: false))
    let next = SQLScript(saved, lite: false)
    XCTAssertEqual(next.statements.count, 1)
    let result = try next.executable(
      NSRange(location: next.text.range(of: "DELETE").location, length: 0))
    XCTAssertEqual(
      result.trimmingCharacters(in: .whitespacesAndNewlines),
      try script.executable(point).trimmingCharacters(in: .whitespacesAndNewlines))
    XCTAssertEqual(script.historySource(point, all: true), original)
    XCTAssertEqual(try script.executable(zero), "")
    let after = script.historySource(
      NSRange(location: script.text.range(of: "SELECT 9").location, length: 0), all: false)
    XCTAssertEqual(after?.trimmingCharacters(in: .whitespacesAndNewlines), "SELECT 9;")
  }

  func testCaretOnCommentOnlyLineNeverRunsFollowingStatement() throws {
    for lite in [false, true] {
      for comment in ["/*a*/", "  /*🌊*/ /*b*/", "/* first\r\n  end */", "-- comment"] {
        for newline in ["\n", "\r\n"] {
          let line = comment + " \t "
          let script = SQLScript(line + newline + "SELECT 2;", lite: lite)
          for caret in comment.utf16.count...line.utf16.count {
            XCTAssertEqual(try script.executable(NSRange(location: caret, length: 0)), "")
          }
          let selection = script.text.range(of: "SELECT 2;")
          XCTAssertEqual(try script.executable(selection), "SELECT 2;")
          XCTAssertEqual(try script.executable(zero, all: true), script.text as String)
        }
      }
      let sql = "/*a*/SELECT 2;"
      let adjacent = SQLScript(sql, lite: lite)
      XCTAssertEqual(try adjacent.executable(NSRange(location: 5, length: 0)), sql)
      XCTAssertEqual(try adjacent.executable(NSRange(location: 4, length: 0)), "")
      let empty = SQLScript("/*a*/;\nSELECT 2;", lite: lite)
      XCTAssertEqual(try empty.executable(NSRange(location: 5, length: 0)), "")
    }
  }

  func testNoWrongStatementAtBoundary() throws {
    for lite in [false, true] {
      let adjacent = SQLScript("DELETE FROM t;SELECT 1;", lite: lite)
      XCTAssertEqual(try adjacent.executable(NSRange(location: 14, length: 0)), "SELECT 1;")
      let padded = SQLScript("SELECT 1;   \nDELETE FROM t;", lite: lite)
      for position in 9...12 {
        XCTAssertEqual(try padded.executable(NSRange(location: position, length: 0)), "SELECT 1;")
      }
      let script = SQLScript("SELECT 1;\nDELETE FROM t;\n  -- trailing\n", lite: lite)
      XCTAssertEqual(try script.executable(NSRange(location: 9, length: 0)), "SELECT 1;")
      XCTAssertEqual(try script.executable(NSRange(location: 10, length: 0)), "\nDELETE FROM t;")
      for pos in [
        script.text.range(of: "  --").location, script.text.range(of: "trailing").location,
        script.text.length,
      ] {
        XCTAssertEqual(try script.executable(NSRange(location: pos, length: 0)), "")
      }
      for sql in [
        "SELECT 1; DELETE FROM t", "DROP TABLE t", "WITH t AS (SELECT 1) SELECT * FROM t;SELECT 2",
        "SELECTIVITY", "EXPLAIN ANALYZE SELECT 1",
      ] {
        XCTAssertThrowsError(try SQLScript.plan(sql, dialect: .init(lite: lite)))
      }
    }
    XCTAssertEqual(
      try SQLScript.plan("-- header\n /* comment */\n SELECT 1", dialect: .init(lite: false)),
      "EXPLAIN -- header\n /* comment */\n SELECT 1")
    XCTAssertThrowsError(try SQLScript.plan("/*! DELETE FROM t; */ SELECT 1", dialect: .init(lite: false)))
    XCTAssertEqual(try SQLScript.plan("/*+ hint */ SELECT 1", dialect: .init(lite: false)), "EXPLAIN /*+ hint */ SELECT 1")
    XCTAssertThrowsError(try SQLScript.plan("/*m! SELECT 1 */ SELECT 1", dialect: .init(lite: false)))
    XCTAssertEqual(try SQLScript.plan("SELECT ';';", dialect: .init(lite: true)), "EXPLAIN QUERY PLAN SELECT ';';")
    XCTAssertEqual(
      format("update sum set avg = min where count = 2", lite: false),
      "UPDATE sum\nSET avg = min\nWHERE count = 2")
  }

  func testExplainAutomaticallyUsesConnectionDialect() throws {
    let sql = "/*route=main*/ SELECT 1;"
    let source = SQLScript("SELECT 0;" + sql, lite: false)
    for (version, command) in [
      ("5.6.51", "EXPLAIN EXTENDED"), ("5.7.2", "EXPLAIN EXTENDED"),
      ("5.7.3", "EXPLAIN"), ("5.7.44-log", "EXPLAIN"), ("8.4.13", "EXPLAIN"),
      ("", "EXPLAIN"), ("unknown", "EXPLAIN"),
      ("5.5.5-10.11.8-MariaDB", "EXPLAIN EXTENDED"), ("11.4.2-MariaDB", "EXPLAIN EXTENDED"),
    ] {
      let dialect = SQLDialect(lite: false, serverVersion: version)
      XCTAssertEqual(try SQLScript.plan(sql, dialect: dialect, source: source), command + " " + sql, version)
      XCTAssertThrowsError(try SQLScript.plan("SELECT 1; SELECT 2", dialect: dialect))
    }
    let sqlite = SQLDialect(lite: true, serverVersion: "3.45.1")
    XCTAssertEqual(try SQLScript.plan(sql, dialect: sqlite), "EXPLAIN QUERY PLAN " + sql)
  }

  func testCommentsArePreservedInCurrentSelectionScriptAndPlan() throws {
    for lite in [false, true] {
      let query = "/*route=main*/ SELECT /*+ QUERY_TIMEOUT(2000000) */ '文字; --' -- 说明\n;"
      let prefix = "SELECT 0;"
      let source = prefix + query + "\nSELECT 2;"
      let script = SQLScript(source, lite: lite)
      let caret = (source as NSString).range(of: "SELECT /*+").location + 2
      XCTAssertEqual(try script.executable(.init(location: caret, length: 0)), query)
      XCTAssertEqual(try script.executable((source as NSString).range(of: query)), query)
      XCTAssertEqual(try script.executable(zero, all: true), source)
      XCTAssertEqual(try SQLScript.plan(query, dialect: .init(lite: lite)), (lite ? "EXPLAIN QUERY PLAN " : "EXPLAIN ") + query)
    }
  }

  func testAnalyticsPreservesRoutingAndSeparatesExecutableComments() throws {
    let sql = "/*route=one*/ WITH c(id) AS (SELECT id FROM t FORCE INDEX (idx_t)) "
      + "SELECT /*+ QUERY_TIMEOUT(1000000) */ COUNT(*) FROM c"
    let source = "SELECT 0;" + sql + ";SELECT 2;"
    let cursor = (source as NSString).range(of: "FORCE INDEX")
    let script = SQLScript(source, lite: false)
    XCTAssertEqual(try script.executable(NSRange(location: cursor.location, length: 0)), sql + ";")
    XCTAssertEqual(try SQLScript.plan(sql, dialect: .init(lite: false)), "EXPLAIN " + sql)
    XCTAssertFalse(QueryOrigin.editor.mayChangeSession(SQLScript(sql, lite: false), readOnly: false))
    for marker in ["!", "M!", "m!"] {
      let input = "SELECT 1 /*\(marker) FOR UPDATE */"
      XCTAssertThrowsError(try SQLScript.plan(input, dialect: .init(lite: false)))
      let quoted = "SELECT '/*\(marker) FOR UPDATE */'"
      XCTAssertEqual(try SQLScript.plan(quoted, dialect: .init(lite: false)), "EXPLAIN " + quoted)
    }
  }

  func testFormatPreservesParameterNamesEvenWhenOnlyTheNameIsSelected() throws {
    let parameters = ":Key, :KEY, :order, :limit, :from, @Key, $Key, ':where' /* :by */"
    let script = SQLScript("select " + parameters + " from t;", lite: true)
    for scope in [SQLScript.Scope.all, .current] {
      let range = try XCTUnwrap(script.range(zero, scope: scope))
      XCTAssertEqual(script.formatted(range), "SELECT " + parameters + "\nFROM t;")
    }
    XCTAssertEqual(script.formatted(script.text.range(of: "Key")), "Key")
  }

  func testFormatAndNormalizeProtectSQL() throws {
    XCTAssertEqual(format("select 'from there' from t", lite: false), "SELECT 'from there'\nFROM t")
    let sql = "select   'α   from  🌊', `from`, @select, x.where from  t --  hi\n where id = 2;"
    let script = SQLScript(sql, lite: false)
    let full = try XCTUnwrap(script.range(zero, scope: .all))
    let flat = script.formatted(full, normalize: true)
    XCTAssertEqual(
      flat, "select 'α   from  🌊', `from`, @select, x.where from t --  hi\nwhere id = 2;")
    XCTAssertEqual(
      script.formatted(full),
      "SELECT   'α   from  🌊', `from`, @select, x.where\nFROM  t --  hi\n WHERE id = 2;")
    XCTAssertEqual(script.formatted(script.text.range(of: "from  🌊")), "from  🌊")
    XCTAssertEqual(
      format("select [from where] from  jobs", lite: true), "SELECT [from where]\nFROM  jobs")
    let compound =
      "DELIMITER //\ncreate procedure p() begin select  1; end//\nDELIMITER ;\nSELECT 1;"
    let routine = SQLScript(compound, lite: false)
    let normalized = routine.formatted(
      NSRange(location: 0, length: routine.text.length), normalize: true)
    XCTAssertEqual(SQLScript(normalized, lite: false).statements.count, 2)
    XCTAssertTrue(normalized.contains("select 1; end//\nDELIMITER ;\nSELECT 1;"))
  }
}
