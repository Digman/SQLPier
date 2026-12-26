import XCTest

@testable import SQLPier

final class SessionCloseTests: XCTestCase {
  func testQuitBeforeAnyServiceLaunchNeedsNoClient() {
    let done = expectation(description: "No child or leases to release")
    DesktopService().stop(DesktopLeases()) { result in
      defer { done.fulfill() }
      guard case .success(.stopped) = result else { return XCTFail("Unexpected shutdown: \(result)") }
    }
    wait(for: [done], timeout: 2)
  }

  func testTemporarySessionsKeepOnlyUnreleasedIdentities() throws {
    var book = DesktopLeases()
    let start: Object = [
      "op": "start", "id": "demo", "session": "tool", "requestID": "first",
      "sql": "SELECT 123", "lease": "",
    ]
    let admission: Object = ["job": "work", "lease": "approved"]
    book.received(start, .success(admission))
    let target = try XCTUnwrap(DesktopSession(start, lease: "approved"))
    XCTAssertEqual(book.sessions, [target])
    book.received(target.close, .failure(PierError("busy", serverReply: true)))
    XCTAssertEqual(book.reviewed { _ in XCTFail("Known lease requires no lookup"); return [:] }, [target])
    book.received(target.close, .success(true))
    XCTAssertTrue(book.sessions.isEmpty)
    book.received(start, .failure(PierError("refused", serverReply: true)))
    XCTAssertTrue(book.reviewed { _ in XCTFail("Do not look up refused requests"); return [:] }.isEmpty)
    book.received(start, .failure(PierError("lost")))
    XCTAssertTrue(book.reviewed { _ in throw PierError("offline") }.isEmpty)
    XCTAssertEqual(book.reviewed { lookup in
      XCTAssertEqual(lookup.str("op"), "receipt")
      XCTAssertEqual(lookup.str("requestID"), "first")
      XCTAssertNil(lookup["sql"])
      return admission
    }, [target])
  }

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

  func testMixedDraftsAreCountedWithoutInventingSQLOrRollback() {
    var drafts = CloseDrafts()
    XCTAssertNil(SessionCloseReview(tabs: [], subset: false, connection: nil, extra: drafts))
    drafts.rows = 2
    drafts.structures = 1
    drafts.forms = 3
    drafts.connections = 1
    let review = SessionCloseReview(tabs: [], subset: false, connection: nil, extra: drafts, quitting: true)
    XCTAssertEqual(review?.title, L("close.quit"))
    XCTAssertEqual(review?.action, L("close.discardQuit"))
    XCTAssertEqual(review?.message, [
      L("close.rows", ["count": "2"]), L("close.structures", ["count": "1"]),
      L("close.forms", ["count": "3"]), L("close.connections", ["count": "1"]),
    ].joined(separator: "\n"))
    drafts = CloseDrafts()
    drafts.receipt = true
    let receipt = SessionCloseReview(tabs: [], subset: true, connection: nil, extra: drafts, toolCount: 1)
    XCTAssertEqual(receipt?.message, L("close.toolReceipt"))
    XCTAssertEqual(receipt?.title, L("close.tabs", ["count": "1"]))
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

  func testMySQLFinalModeSupersedesPreflightAndStatementHeuristics() {
    var risk = SessionCloseRisk()
    func perform(_ sql: String, _ active: Bool, _ auto: Bool, _ expected: SessionCloseRisk.Status) {
      risk.willSend(confirmed: true)
      risk.accepted(job: sql, sql: sql, confirmed: true)
      let page: Object = [
        "error": NSNull(), "done": true, "transactionActive": active, "autoCommit": auto,
        "manualCommit": true,
      ]
      risk.completed(job: sql, page: page, lite: false)
      XCTAssertEqual(risk.mayRollback, active, sql)
      XCTAssertEqual(risk.status, expected, sql)
    }
    perform("UPDATE t SET n=4", false, true, .automatic)
    perform("START TRANSACTION", true, true, .active)
    perform("COMMIT", true, true, .active)
    perform("CREATE TABLE t (n INT)", false, true, .automatic)
    perform("SET autocommit=0", false, false, .manual)
    perform("UPDATE t SET n=5", true, false, .active)
    perform("ROLLBACK", false, false, .manual)
  }

  func testMissingLostPartialAndStaleRepliesCannotClearActiveJob() {
    for values: Object in [
      ["sessionLost": true], ["error": "broken"], ["autoCommit": NSNull()],
      ["transactionActive": NSNull()], ["transactionActive": NSNumber(value: 0)],
      ["autoCommit": NSNumber(value: 1)],
    ] {
      var risk = SessionCloseRisk()
      risk.willSend(confirmed: true)
      risk.accepted(job: "new", sql: "UPDATE t SET x=5", confirmed: true)
      let valid: Object = ["done": true, "error": NSNull(), "autoCommit": true, "transactionActive": false]
      risk.completed(job: "stale", page: valid, lite: false)
      risk.completed(job: "new", page: ["done": false, "error": NSNull()], lite: false)
      XCTAssertTrue(risk.mayRollback)
      risk.completed(job: "new", page: valid.merging(values) { _, new in new }, lite: false)
      XCTAssertTrue(risk.mayRollback)
      XCTAssertEqual(risk.status, .unknown)
      risk.completed(job: "new", page: valid, lite: false)
      XCTAssertTrue(risk.mayRollback)
    }
  }

  func testExpiredCommitCannotReuseThePreviousActiveStatus() {
    var risk = SessionCloseRisk()
    risk.willSend(confirmed: true)
    risk.accepted(job: "begin", sql: "BEGIN", confirmed: true)
    risk.completed(job: "begin", success: true, transactionActive: true)
    risk.willSend(confirmed: true)
    risk.accepted(job: "end", sql: "COMMIT", confirmed: true)
    risk.completed(job: "end", success: false)
    XCTAssertEqual(risk.status, .unknown)
    XCTAssertTrue(risk.mayRollback)
  }

  func testIncompleteFlagsDoNotLookLikeALegacyCommit() {
    for malformed: Object in [
      ["transactionActive": true], ["autoCommit": true],
      ["transactionActive": 0, "autoCommit": true], ["transactionActive": false, "autoCommit": NSNull()],
    ] {
      var risk = SessionCloseRisk()
      risk.willSend(confirmed: true)
      risk.accepted(job: "end", sql: "COMMIT", confirmed: true)
      var page = malformed
      page["done"] = true
      page["error"] = NSNull()
      risk.completed(job: "end", page: page, lite: false)
      XCTAssertTrue(risk.mayRollback)
      XCTAssertEqual(risk.status, .unknown)
    }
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
