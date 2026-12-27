import XCTest

@testable import SQLPier

final class QueryOriginTests: XCTestCase {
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
      XCTAssertFalse(source.mayChangeSession(input, readOnly: false, lite: false), input)
    }
    for input in [
      "SELECT 1 /*!80000 FOR UPDATE */", "/*m! UPDATE t SET a=1 */ SELECT 1",
      "BEGIN", "COMMIT;", "ROLLBACK", "INSERT INTO t VALUES (6)", "SET @x=1",
      "SELECT 1; -- note\nDELETE FROM t", "EXPLAIN ANALYZE UPDATE t SET a=1",
      "WITH c AS (SELECT REPLACE('a','a','b')) REPLACE INTO t SELECT * FROM c",
      "WITH c AS (SELECT 1) UPDATE t SET a=1", "/*!80000 UPDATE t SET a=1 */",
      "CREATE TABLE t(x int)",
    ] {
      XCTAssertTrue(source.mayChangeSession(input, readOnly: false, lite: false), input)
      XCTAssertFalse(source.mayChangeSession(input, readOnly: true, lite: false), input)
      XCTAssertFalse(QueryOrigin.reader.mayChangeSession(input, readOnly: false, lite: false))
    }
  }

  func testManualCommitCanRestoreRiskButCannotClearIt() {
    var state = SessionCloseRisk()
    state.willSend(confirmed: false)
    state.accepted(job: "fn", sql: "SELECT db.write_fn()", confirmed: false)
    state.completed(job: "fn", success: true, manualCommit: true)
    XCTAssertTrue(state.mayRollback)
    state.willSend(confirmed: false)
    state.accepted(job: "more", sql: "SHOW PROCESSLIST", confirmed: false)
    state.completed(job: "more", success: true)
    XCTAssertTrue(state.mayRollback)
    state.willSend(confirmed: true)
    state.accepted(job: "done", sql: "COMMIT;", confirmed: true)
    state.completed(job: "done", success: true, manualCommit: true)
    XCTAssertFalse(state.mayRollback)
    state.completed(job: "fn", success: true, manualCommit: true)
    XCTAssertFalse(state.mayRollback)
  }
}
