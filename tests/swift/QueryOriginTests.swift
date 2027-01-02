import XCTest

@testable import SQLPier

final class QueryOriginTests: XCTestCase {
  func testFirstTransactionBoundarySettlesEarlierGridChanges() {
    for lite in [true, false] {
      for sql in ["ROLLBACK", " -- note\n Rollback;", "/* COMMIT */ ROLLBACK /* ok */;"] {
        XCTAssertEqual(SQLScript(sql, lite: lite).transactionEnd, .rollback, sql)
      }
      for sql in ["COMMIT", "/* rollback */ COMMIT"] {
        XCTAssertEqual(SQLScript(sql, lite: lite).transactionEnd, .commit, sql)
      }
      for sql in ["SELECT 'ROLLBACK'", "ROLLBACK TO SAVEPOINT here",
        "ROLLBACK/* ok */TO a", "RELEASE x", "ROLLBACK TRANSACTION TO another"] {
        XCTAssertNil(SQLScript(sql, lite: lite).transactionEnd, sql)
      }
      XCTAssertEqual(SQLScript("COMMIT; BEGIN;", lite: lite).transactionEnd, .commit)
      XCTAssertEqual(SQLScript("ROLLBACK; BEGIN;", lite: lite).transactionEnd, .rollback)
      XCTAssertEqual(SQLScript("SELECT 'ROLLBACK'; COMMIT; ROLLBACK;", lite: lite).transactionEnd, .commit)
      XCTAssertEqual(SQLScript("ROLLBACK TO x; ROLLBACK; BEGIN;", lite: lite).transactionEnd, .rollback)
    }
    XCTAssertEqual(SQLScript("END TRANSACTION;", lite: true).transactionEnd, .commit)
    XCTAssertEqual(SQLScript("COMMIT WORK AND CHAIN;", lite: false).transactionEnd, .commit)
    XCTAssertEqual(SQLScript("ROLLBACK /* a */ AND CHAIN NO RELEASE;", lite: false).transactionEnd, .rollback)
    XCTAssertEqual(SQLScript("COMMIT/* 注释 */WORK AND NO CHAIN NO RELEASE; -- ignored", lite: false).transactionEnd, .commit)
    XCTAssertNil(SQLScript("ROLLBACK AND;", lite: false).transactionEnd)
    XCTAssertNil(SQLScript("ROLLBACK WORK TO x;", lite: false).transactionEnd)
    XCTAssertNil(SQLScript("COMMIT /*! AND CHAIN */;", lite: false).transactionEnd)
  }

  func testOnlyAnExplicitWritableCommandUsesTheEditorPath() {
    for readOnly in [false, true] {
      for measure in [false, true] {
        let editor = QueryOrigin.editor.flags(readOnly: readOnly, profile: measure)
        XCTAssertEqual(editor.flag("confirmed"), !readOnly)
        XCTAssertEqual(editor.flag("editorRun"), !readOnly)
        XCTAssertEqual(editor.flag("profileQuery"), measure)
        let automatic = QueryOrigin.reader.flags(readOnly: readOnly, profile: measure)
        XCTAssertFalse(automatic.flag("confirmed"))
        XCTAssertNil(automatic["editorRun"])
        XCTAssertNil(automatic["profileQuery"])
        let rows = QueryOrigin.rowEditor.flags(readOnly: readOnly, profile: measure)
        XCTAssertEqual(rows.flag("confirmed"), !readOnly)
        XCTAssertNil(rows["editorRun"])
        XCTAssertNil(rows["profileQuery"])
      }
    }
  }

  func testCloseHintUnderstandsQueryBatchesAndQuotedText() {
    let source = QueryOrigin.editor
    for input in [
      "show processlist;", "SHOW FULL PROCESSLIST", "SHOW SESSION VARIABLES", "SELECT @x",
      "-- a note\nshow grants; SELECT 1;  SELECT 2;", "/*test*/ DESC `d`.`t`",
      "WITH c AS (SELECT 'DELETE' AS `update`) SELECT * FROM c;",
      "WITH c AS (SELECT 'a' AS s) SELECT REPLACE(s,'a','b') FROM c",
      "WITH c(a) AS (SELECT REPLACE('a','a','b')), d AS (SELECT * FROM c) SELECT * FROM d",
      "SELECT 'abc; COMMIT'; -- note\nWITH c AS (SELECT 1 /* DELETE */) SELECT * FROM c",
      "EXPLAIN SELECT 'ANALYZE' AS `analyze`", "((SELECT 1))", "SELECT COUNT(*) FROM t",
    ] {
      XCTAssertFalse(source.mayChangeSession(SQLScript(input, lite: false), readOnly: false), input)
    }
    for input in [
      "SELECT 1 /*!80000 FOR UPDATE */", "/*m! UPDATE t SET a=1 */ SELECT 1",
      "BEGIN", "COMMIT;", "ROLLBACK", "INSERT INTO t VALUES (6)", "SET @x=1",
      "SELECT 1; -- note\nDELETE FROM t", "EXPLAIN ANALYZE UPDATE t SET a=1",
      "WITH c AS (SELECT REPLACE('a','a','b')) REPLACE INTO t SELECT * FROM c",
      "WITH c AS (SELECT 1) UPDATE t SET a=1", "/*!80000 UPDATE t SET a=1 */",
      "CREATE TABLE t(x int)",
    ] {
      XCTAssertTrue(source.mayChangeSession(SQLScript(input, lite: false), readOnly: false), input)
      XCTAssertFalse(source.mayChangeSession(SQLScript(input, lite: false), readOnly: true), input)
      XCTAssertFalse(QueryOrigin.reader.mayChangeSession(SQLScript(input, lite: false), readOnly: false))
    }
  }

  func testManualCommitCanRestoreRiskButCannotClearIt() {
    var state = SessionCloseRisk()
    state.willSend(confirmed: false)
    state.accepted(job: "fn")
    state.completed(job: "fn", success: true, manualCommit: true)
    XCTAssertTrue(state.mayRollback)
    state.willSend(confirmed: false)
    state.accepted(job: "more")
    state.completed(job: "more", success: true)
    XCTAssertTrue(state.mayRollback)
    state.willSend(confirmed: true)
    state.accepted(job: "done")
    state.completed(job: "done", success: true, transactionActive: false, manualCommit: true)
    XCTAssertFalse(state.mayRollback)
    state.completed(job: "fn", success: true, manualCommit: true)
    XCTAssertFalse(state.mayRollback)
  }
}
