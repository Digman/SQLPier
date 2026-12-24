import XCTest

@testable import SQLPier

final class SessionCloseTests: XCTestCase {
  func testUnknownReceiptDisconnectedAndLiveTransactionsStayDistinct() {
    let message = SessionCloseReview.risks(drafts: 2, unknown: true, lost: true, rollback: true)
    XCTAssertEqual(
      message,
      [L("close.receiptDraft"), L("perf.transaction"), L("close.otherTransactions")].joined(
        separator: "\n"))
    let lost = SessionCloseReview.risks(drafts: 0, unknown: true, lost: true, rollback: false)
    XCTAssertEqual(lost, L("close.receiptMissing") + "\n" + L("perf.transaction"))
    XCTAssertFalse(lost.contains(L("close.otherTransactions")))
    XCTAssertEqual(
      SessionCloseReview.risks(drafts: 0, unknown: false, lost: true, rollback: false),
      L("perf.transaction"))
  }

  func testNormalBrowseHasNoRiskOrSideEffects() {
    var state = SessionCloseRisk()
    for sql in ["SELECT 1", "SELECT * FROM t", "SHOW TABLES", "EXPLAIN SELECT 1"] {
      state.willSend(confirmed: false)
      state.accepted(job: "read", sql: sql, confirmed: false)
      state.completed(job: "read", success: true)
      XCTAssertFalse(state.mayRollback)
    }
  }

  func testUnknownWriteCannotBeClearedByReloadOrOldPage() {
    var state = SessionCloseRisk()
    state.willSend(confirmed: true)
    state.accepted(job: "old", sql: "ROLLBACK", confirmed: true)
    state.willSend(confirmed: true)
    XCTAssertTrue(state.mayRollback)
    state.completed(job: "old", success: true)
    state.willSend(confirmed: false)
    state.accepted(job: "reload", sql: "SELECT 1", confirmed: false)
    state.completed(job: "reload", success: true)
    XCTAssertTrue(state.mayRollback)
  }

  func testEngineStateOnlyAppliesToTheAcceptedJob() {
    var state = SessionCloseRisk()
    state.willSend(confirmed: true)
    state.accepted(job: "a", sql: "BEGIN; UPDATE a SET b = 2", confirmed: true)
    state.completed(job: "a", success: true, transactionActive: true)
    XCTAssertTrue(state.mayRollback)
    state.willSend(confirmed: false)
    state.accepted(job: "b", sql: "SELECT 1", confirmed: false)
    state.completed(job: "a", success: true, transactionActive: false)
    state.completed(job: "b", success: true, transactionActive: true)
    XCTAssertTrue(state.mayRollback)
    state.willSend(confirmed: true)
    state.accepted(job: "c", sql: "END", confirmed: true)
    state.completed(job: "c", success: false, transactionActive: false)
    XCTAssertTrue(state.mayRollback)
    state.willSend(confirmed: true)
    state.accepted(job: "d", sql: "END", confirmed: true)
    state.completed(job: "d", success: true, transactionActive: false)
    XCTAssertFalse(state.mayRollback)
  }

  func testSavepointsCompoundStatementsAndErrorsKeepProtection() {
    for sql in [
      "ROLLBACK TO s", "COMMIT AND CHAIN", "COMMIT; BEGIN", "BEGIN", "ROLLBACK;;",
      "SELECT 'COMMIT'",
    ] {
      var state = SessionCloseRisk()
      state.willSend(confirmed: true)
      state.accepted(job: "a", sql: sql, confirmed: true)
      state.completed(job: "a", success: true)
      XCTAssertTrue(state.mayRollback, sql)
    }
    for sql in ["commit", "RollBack ; ", " \n COMMIT; \n"] {
      var state = SessionCloseRisk()
      state.willSend(confirmed: true)
      state.accepted(job: "finish", sql: sql, confirmed: true)
      state.completed(job: "finish", success: false)
      XCTAssertTrue(state.mayRollback, sql)
      state.completed(job: "finish", success: true)
      XCTAssertTrue(state.mayRollback, sql)
      state.willSend(confirmed: true)
      state.accepted(job: "again", sql: sql, confirmed: true)
      state.completed(job: "other", success: true)
      XCTAssertTrue(state.mayRollback, sql)
      state.completed(job: "again", success: true)
      XCTAssertFalse(state.mayRollback, sql)
    }
  }
}
