import XCTest

@testable import SQLPier

final class OutputTextTests: XCTestCase {
  func testMessagesAreBoundToJobsWithoutRecordingPagesTwice() {
    var log = QueryMessages()
    log.record(job: "a", text: "ok", sql: "SELECT 1", failed: false)
    log.record(job: "a", text: "second page", sql: "SELECT 1", failed: false)
    log.record(job: "b", text: "syntax", sql: "SELECT ???", failed: true)
    XCTAssertEqual(log.count, 2)
    XCTAssertEqual(
      log.text(), "syntax\nSELECT ???\n\nok\nSELECT 1")
    log.errorsOnly = true
    XCTAssertEqual(log.text(), "syntax\nSELECT ???")
    let interrupted = log.text(
      transientFailure: "disconnected")
    XCTAssertTrue(interrupted.hasPrefix("disconnected"))
    XCTAssertFalse(interrupted.contains("secret"))
    log.clear()
    log.record(job: "b", text: "late", sql: "old SQL", failed: true)
    XCTAssertFalse(log.errorsOnly)
    XCTAssertEqual(log.count, 0)
    XCTAssertEqual(
      log.text(), L("classic.no_result"))
  }

  func testRejectionSurvivesOldJobReadAndResultSwitch() {
    var log = QueryMessages()
    log.record(job: "old", text: "ok", sql: "SELECT 1", failed: false)
    log.rejected("write refused")
    log.record(job: "old", text: "other set", sql: "SELECT 1", failed: false)
    log.errorsOnly = true
    XCTAssertEqual(log.text(), "write refused")
    XCTAssertEqual(log.count, 2)
    log.clear()
    XCTAssertFalse(log.text().contains("write refused"))
  }

  func testPartialWriteAndFailedRefreshSurviveFiltering() {
    var log = QueryMessages()
    var change = RowChange(target: "items", expected: 2, filter: "", sort: nil, ascending: false)
    change.affected = 1
    log.record(
      job: "w", text: change.outcome, sql: "UPDATE items",
      failed: change.expected != change.affected)
    log.record(
      job: "r", text: change.outcome + L("row.noReload"), sql: "SELECT * FROM items", failed: true)
    log.record(job: "next", text: "ok", sql: "SELECT 'private'", failed: false)
    log.errorsOnly = true
    log.deliveryFailure = "unavailable"
    let errors = log.text()
    XCTAssertTrue(errors.hasPrefix("unavailable\n\n"))
    XCTAssertTrue(errors.contains("UPDATE items"))
    XCTAssertTrue(errors.contains(change.outcome + L("row.noReload")))
    XCTAssertFalse(errors.contains("private"))
    log.record(job: "next", text: "ok", sql: "SELECT 'private'", failed: false)
    XCTAssertFalse(log.text().contains("unavailable"))
    log.deliveryFailure = "another"
    log.clear()
    XCTAssertNil(log.deliveryFailure)
  }

  func testClearBeforeFirstTerminalPageSuppressesLateReceipt() {
    var log = QueryMessages()
    log.deliveryFailure = "expired"
    XCTAssertEqual(log.text(), "expired")
    log.clear(job: "first")
    XCTAssertEqual(log.text(), L("classic.no_result"))
    log.record(job: "first", text: "late", sql: "SELECT 'private'", failed: true)
    XCTAssertEqual(log.text(), L("classic.no_result"))
    log.record(job: "second", text: "ok", sql: "SELECT 2", failed: false)
    XCTAssertEqual(log.text(), "ok\nSELECT 2")
  }

  func testMessageBoundsAndNoCrossTabState() {
    var first = QueryMessages()
    var second = QueryMessages()
    for index in 0...100 {
      first.record(job: String(index), text: "ok", sql: "query-\(index)-", failed: false)
    }
    XCTAssertEqual(first.count, 100)
    XCTAssertFalse(first.text().contains("query-0-"))
    second.errorsOnly = true
    XCTAssertEqual(second.text(), L("output.noErrors"))
    second.record(
      job: "a", text: String(repeating: "错", count: 5000),
      sql: String(repeating: "🗒", count: 5000), failed: true)
    let text = second.text()
    XCTAssertLessThan(text.utf8.count, 5200)
    XCTAssertTrue(text.hasSuffix("…"))
    XCTAssertFalse(text.contains("�"))
  }

  func testHistoryPreservesSQLAndClientDirectives() {
    let body = ["SELECT '中文';", "DELIMITER $$\nSELECT 1$$\nDELIMITER ;"]
    XCTAssertEqual(
      QueryMessages.historyText(body),
      "-- 1\nSELECT '中文';\n\n-- 2\nDELIMITER $$\nSELECT 1$$\nDELIMITER ;")
    XCTAssertEqual(QueryMessages.historyText([]), "")
  }
}
