import Foundation
import XCTest

@testable import SQLPier

final class QueryReportTests: XCTestCase {
  let raw: Object = [
    "engine": "mysql", "firstMicros": 2, "readMicros": 4800, "interrupted": false,
    "counters": ["Handler_read_first": 1],
    "statement": ["TIMER_WAIT": 2_000_000, "ROWS_EXAMINED": 1248],
    "stages": [
      ["name": "stage/sql/Opening", "micros": 3.5],
      ["name": "<svg onload=alert(1)>", "micros": 10.5],
    ],
    "stageSource": "performance_schema",
    "plan": [
      "columns": ["id", "type", "<table>"], "rows": [["1", "ALL", NSNull()]], "clipped": false,
    ],
    "rewritten": "<img src=x onerror=alert(1)> & text",
  ]
  func page(_ value: Object) -> Object {
    ["analysis": value, "done": true, "sets": 1, "error": NSNull()]
  }

  func testCaptureEligibility() {
    XCTAssertTrue(QueryAnalysis.eligible(SQLScript("  SELECT id FROM orders; ", lite: false)))
    XCTAssertTrue(
      QueryAnalysis.eligible(SQLScript("with items as (select 1) select * from items", lite: true)))
    XCTAssertTrue(QueryAnalysis.eligible(SQLScript("SELECT ';' as s", lite: true)))
    for bad in [
      "", "EXPLAIN SELECT 1", "EXPLAIN ANALYZE SELECT 1", "SHOW TABLES", "DELETE FROM t",
      "SELECT 1;SELECT 2", "SELECTED 1",
    ] {
      XCTAssertFalse(QueryAnalysis.eligible(SQLScript(bad, lite: false)), bad)
    }
  }

  func testProfilerAvailabilityRequiresAnAdvertisedCapability() {
    XCTAssertEqual(ProfileAvailability(["version": "0.3.4"]), .unsupported("0.3.4"))
    XCTAssertNotNil(ProfileAvailability(["version": "0.3.4"]).warning)
    XCTAssertEqual(
      ProfileAvailability(["version": "1.10.0", "queryProfiler": false]), .unsupported("1.10.0"))
    XCTAssertEqual(ProfileAvailability(["version": "dev", "queryProfiler": true]), .supported)
    XCTAssertNil(ProfileAvailability(["version": "dev", "queryProfiler": true]).warning)
    let older: Object = ["version": "0.3.7", "queryProfiler": true]
    XCTAssertEqual(ProfileAvailability(older), .supported)
    XCTAssertEqual(ProfileAvailability(older, writableEditor: true), .unsupported("0.3.7"))
    XCTAssertEqual(
      ProfileAvailability(
        ["version": "dev", "queryProfiler": true, "editorProfiler": true], writableEditor: true),
      .supported)
    XCTAssertEqual(ProfileAvailability(nil), .unknown)
    XCTAssertEqual(ProfileAvailability([:]), .unknown)
    let report = QueryReport(
      sql: "SELECT 1", rows: 1, sets: 1, serviceMS: 1, totalMS: 3,
      truncated: false, requested: true, analysis: nil)
    XCTAssertTrue(report.shouldCheckProfiler)
    var lost = report
    lost.disconnect = .afterQuery
    XCTAssertFalse(lost.shouldCheckProfiler)
    let truncated = QueryReport(
      sql: "SELECT 1", rows: 1, sets: 1, serviceMS: 1, totalMS: 3,
      truncated: true, requested: true, analysis: nil)
    XCTAssertFalse(truncated.shouldCheckProfiler)
  }

  func testStrictParsingAndFallback() throws {
    XCTAssertNotNil(QueryAnalysis.decode(page(raw), lite: false))
    XCTAssertNil(QueryAnalysis.decode(page(raw), lite: true))
    for (key, value) in ["done": false, "sets": 2, "error": "failed"] as Object {
      var input = page(raw)
      input[key] = value
      XCTAssertNil(QueryAnalysis.decode(input, lite: false))
    }
    for (key, value) in [
      "engine": "unknown", "firstMicros": 4801, "readMicros": -1,
      "plan": ["columns": ["a"], "rows": [["1", "2"]], "clipped": false] as Object,
      "stageSource": "other", "stages": [["name": "x", "micros": -1]],
    ] as Object {
      var sample = raw
      sample[key] = value
      XCTAssertNil(QueryAnalysis.decode(page(sample), lite: false))
    }
    let fallback = QueryReport(
      sql: "SELECT 1", rows: 1, sets: 1, serviceMS: 10, totalMS: 12,
      truncated: false, requested: true, analysis: nil)
    XCTAssertTrue(fallback.table(.stages).rows.isEmpty)
    XCTAssertTrue(fallback.table(.plan).rows.isEmpty)
    XCTAssertFalse(fallback.table(.overview).rows.isEmpty)
    XCTAssertTrue(fallback.plain.contains("SELECT 1"))
  }

  func testStatementEvidenceAndCompatibility() throws {
    func report(_ value: Object) throws -> QueryReport {
      QueryReport(sql: "SELECT 1;", rows: 1, sets: 1, serviceMS: 2, totalMS: 3,
        truncated: false, requested: true, analysis: try XCTUnwrap(QueryAnalysis.decode(page(value), lite: false)))
    }
    var sample = raw
    sample.removeValue(forKey: "statement")
    sample["stages"] = []
    XCTAssertEqual(try report(sample).summary, L("perf.noStatement"))
    for code in ["statusDenied", "statusMissing", "historyDenied", "historyMissing", "historyShort",
      "historyMismatch", "historyUnavailable", "textMismatch"] {
      sample["statementIssue"] = code
      let result = try report(sample)
      XCTAssertEqual(result.summary, L("perf." + code))
      XCTAssertEqual(result.table(.diagnostics).note, result.summary)
      XCTAssertTrue(result.table(.diagnostics).rows.isEmpty)
      XCTAssertEqual(result.table(.stages).note, result.summary)
      XCTAssertTrue(result.table(.counters).rows.contains { $0.first == "Handler_read_first" })
    }
    sample["statementIssue"] = "unexpected-server-text"
    XCTAssertEqual(try report(sample).summary, L("perf.noStatement"))
    XCTAssertFalse(try report(sample).html.contains("unexpected-server-text"))
    sample["statement"] = ["ROWS_SENT": 1]
    sample["stagesDenied"] = true
    XCTAssertEqual(try report(sample).summary, L("perf.serverHint"))
    XCTAssertEqual(try report(sample).table(.timeline).note, L("perf.stagesDenied"))
    sample["stages"] = raw["stages"]
    sample["stageSource"] = "show_profile"
    XCTAssertEqual(try report(sample).table(.timeline).rows.count, 2)
  }

  func testDatabaseVerificationFailureDoesNotClaimUnsentSQL() throws {
    let page: Object = ["done": true, "sessionLost": true, "error": "Cannot verify selected database"]
    let loss = try XCTUnwrap(QueryReport.Disconnect(page))
    XCTAssertEqual(loss, .databaseUnknown)
    XCTAssertEqual(loss.message(truncated: false), L("server.databaseUnknown"))
    XCTAssertNil(QueryReport.Disconnect(["done": false, "sessionLost": true]))
  }

  func testLostConnectionBeforeQueryNeverSuggestsRunningAgainOnLockedTab() {
    let report = QueryReport(
      sql: "", rows: 0, sets: 0, serviceMS: 0, totalMS: 0,
      truncated: false, requested: false, analysis: nil, disconnect: .beforeQuery)
    XCTAssertEqual(report.summary, L("perf.lostBefore"))
    XCTAssertEqual(report.table(.overview).note, report.summary)
    XCTAssertEqual(report.table(.plan).note, report.summary)
    XCTAssertTrue(report.table(.overview).rows.isEmpty)
  }

  func testLostAcknowledgementDoesNotClaimTheQueryWasNeverSent() {
    let report = QueryReport(sql: "", rows: 0, sets: 0, serviceMS: 1, totalMS: 2,
      truncated: false, requested: false, analysis: nil, disconnect: .duringQuery)
    XCTAssertEqual(report.summary, L("query.lostDuring"))
    XCTAssertFalse(report.shouldCheckProfiler)
    XCTAssertFalse(report.table(.overview).note.contains(L("perf.lostBefore")))
  }

  func testTruncationAndDisconnectBothReachPlainTextAndHTML() throws {
    let report = QueryReport(
      sql: "SELECT 2", rows: 2, sets: 1, serviceMS: 4, totalMS: 15,
      truncated: true, requested: true, analysis: nil, disconnect: .afterQuery)
    for text in [report.summary, report.plain, report.html] {
      XCTAssertTrue(text.contains(L("perf.partial")))
      XCTAssertTrue(text.contains(L("perf.lostAfter")))
    }
  }

  func testLostSessionIsVisibleEvenWhenOriginalRowsRemainAvailable() throws {
    var sample = raw
    sample["interrupted"] = true
    let stats = try XCTUnwrap(QueryAnalysis.decode(page(sample), lite: false))
    let report = QueryReport(
      sql: "SELECT 2", rows: 1, sets: 1, serviceMS: 5, totalMS: 14, truncated: false,
      requested: true, analysis: stats, disconnect: .afterQuery)
    XCTAssertEqual(report.summary, L("perf.lostAfter"))
    XCTAssertFalse(report.table(.overview).rows.isEmpty)
    XCTAssertTrue(report.plain.contains(report.summary))
    XCTAssertTrue(report.html.contains(report.summary))
  }
  func testMeasurementsAndInertHTML() throws {
    let stats = try XCTUnwrap(QueryAnalysis.decode(page(raw), lite: false))
    let report = QueryReport(
      sql: "SELECT '</pre><script>alert(1)</script>'", rows: 3, sets: 1,
      serviceMS: 5, totalMS: 12, truncated: false, requested: true, analysis: stats)
    XCTAssertEqual(report.table(.plan).rows.first, ["1", "ALL", "NULL"])
    XCTAssertEqual(report.table(.stages).shares, [0.75, 0.25])
    XCTAssertEqual(report.table(.timeline).shares, [0.25, 0.75])
    XCTAssertEqual(report.table(.counters).rows.count, 3)
    XCTAssertEqual(report.queries.count, 2)
    XCTAssertTrue(report.plain.contains("Handler_read_first"))
    XCTAssertTrue(report.plain.contains("<img src=x"))
    let html = report.html
    XCTAssertTrue(html.contains("default-src 'none'"))
    XCTAssertFalse(html.contains("<script>"))
    XCTAssertFalse(html.contains("<img"))
    XCTAssertFalse(html.contains("<svg"))
    XCTAssertTrue(html.contains("&lt;table&gt;"))
    XCTAssertTrue(html.contains("&lt;/pre&gt;&lt;script&gt;"))
    XCTAssertTrue(html.contains("&amp; text"))
  }

  func testStageTotalsKeepEventsAndUseOnlyMeasuredStages() throws {
    var value = raw
    value["stages"] = [
      ["name": "scan", "micros": 1.25], ["name": "sort", "micros": 3.0],
      ["name": "scan", "micros": 3.75], ["name": "close", "micros": 0.0],
    ]
    let stats = try XCTUnwrap(QueryAnalysis.decode(page(value), lite: false))
    let report = QueryReport(
      sql: "SELECT 1", rows: 1, sets: 1, serviceMS: 10, totalMS: 12,
      truncated: false, requested: true, analysis: stats)
    let totals = report.table(.stages)
    XCTAssertEqual(totals.rows.map { $0[0] }, ["scan", "sort", "close"])
    XCTAssertEqual(totals.rows[0][1], QueryReport.duration(5))
    XCTAssertEqual(totals.rows[0][3], 2.formatted())
    XCTAssertEqual(totals.rows[0][4], QueryReport.duration(2.5))
    XCTAssertEqual(totals.shares, [0.625, 0.375, 0])
    XCTAssertEqual(report.table(.timeline).rows.map { $0[0] }, ["scan", "sort", "scan", "close"])
    XCTAssertTrue(report.html.contains(L("perf.timeline")))
    XCTAssertTrue(report.plain.contains(L("perf.average")))
    value["stages"] = [["name": "x", "micros": 0.0], ["name": "x", "micros": 0.0]]
    let zero = QueryReport(
      sql: "SELECT 1", rows: 1, sets: 1, serviceMS: 0, totalMS: 0,
      truncated: false, requested: true,
      analysis: try XCTUnwrap(QueryAnalysis.decode(page(value), lite: false)))
    XCTAssertEqual(zero.table(.stages).shares, [0])
    XCTAssertEqual(zero.table(.timeline).shares, [0, 0])
  }

  func testNoSyntheticFirstRowOrStages() throws {
    let sqlite: Object = [
      "engine": "sqlite", "readMicros": 0, "firstMicros": NSNull(),
      "counters": ["FullscanStep": 0, "Sort": 0, "VmStep": 8], "stages": [], "interrupted": true,
    ]
    let decoded = try XCTUnwrap(QueryAnalysis.decode(page(sqlite), lite: true))
    XCTAssertNil(decoded.firstMicros)
    let report = QueryReport(
      sql: "select 1 where 0", rows: 0, sets: 1, serviceMS: 0, totalMS: 1,
      truncated: false, requested: true, analysis: decoded)
    XCTAssertTrue(report.table(.stages).rows.isEmpty)
    XCTAssertTrue(report.table(.overview).rows.contains(where: { $0.last == "VmStep" }))
    XCTAssertEqual(report.queries.count, 1)
  }
}
