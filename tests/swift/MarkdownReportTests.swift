import XCTest

@testable import SQLPier

final class MarkdownReportTests: XCTestCase {
  private let snapshot = ResultExport(source: ResultPage(job: "test", set: 0, page: 1),
    names: ["private", "item"], indexes: [1], snapshot: [["omit-me", "a|b\n![x](url)<img>"]],
    typed: true, allPages: nil, expected: 1, truncated: false)
  private let format = ResultFile(.markdown, columns: ["item"], target: "", lite: false)

  private func report(serviceMS: Int = 84) -> MarkdownReport {
    let plan = QueryAnalysis.Plan(columns: ["target"], rows: [["secret|plan"]], clipped: true)
    let analysis = QueryAnalysis(engine: "mysql", readMicros: 0, firstMicros: nil, plan: plan,
      rewritten: "optimizer-original", counters: nil, statement: nil, stages: [], stageSource: nil,
      interrupted: false)
    let result = QueryReport(sql: "SELECT 'sql-value\n```\nend'", rows: 36, sets: 1,
      serviceMS: serviceMS, totalMS: serviceMS + 6, truncated: true, requested: true, analysis: analysis)
    return MarkdownReport(report: result, database: "db-name\n````\n# title", set: 0)
  }

  func testOnlySelectedValuesByDefault() throws {
    let value = try report().text(snapshot, format: format, progress: Progress())
    XCTAssertTrue(value.contains("84 ms"))
    XCTAssertTrue(value.contains("36"))
    XCTAssertTrue(value.contains(L("perf.partial")))
    XCTAssertTrue(value.contains("| item |\n| --- |\n| a\\|b<br>\\!\\[x\\](url)&lt;img&gt; |"))
    for hidden in ["omit-me", "private", "sql-value", "db-name", "secret", "optimizer-original"] {
      XCTAssertFalse(value.contains(hidden), hidden)
    }
  }

  func testServiceDurationUsesProfilerUnits() throws {
    let value = try report(serviceMS: 2500).text(snapshot, format: format, progress: Progress())
    XCTAssertTrue(value.contains(QueryReport.duration(2_500_000)))
    XCTAssertFalse(value.contains("2500 ms"))
  }

  func testOptionsAreIndependentAndUntrustedValuesCannotEndTheFence() throws {
    var record = report()
    record.includeSQL = true
    let withSQL = try record.text(snapshot, format: format, progress: Progress())
    XCTAssertTrue(withSQL.contains("````sql\n" + record.report.sql + "\n````\n"))
    XCTAssertFalse(withSQL.contains("db-name"))
    XCTAssertFalse(withSQL.contains("secret"))
    record.includeSQL = false
    record.includeDatabase = true
    record.includePlan = true
    let more = try record.text(snapshot, format: format, progress: Progress())
    XCTAssertTrue(more.contains("`````\n" + record.database + "\n`````\n"))
    XCTAssertTrue(more.contains("secret\\|plan"))
    XCTAssertTrue(more.contains(L("perf.planClipped")))
    XCTAssertFalse(more.contains("sql-value"))
    XCTAssertFalse(more.contains("optimizer-original"))
  }

  func testTotalBudgetCancellationAndWrongSet() throws {
    let record = report()
    let text = try record.text(snapshot, format: format, progress: Progress())
    XCTAssertEqual(try record.text(snapshot, format: format, progress: Progress(), limit: text.utf8.count), text)
    XCTAssertThrowsError(try record.text(snapshot, format: format, progress: Progress(), limit: text.utf8.count - 1))
    let cancelled = Progress()
    cancelled.cancel()
    XCTAssertThrowsError(try record.text(snapshot, format: format, progress: cancelled))
    let stale = MarkdownReport(report: record.report, database: "", set: 1)
    XCTAssertThrowsError(try stale.text(snapshot, format: format, progress: Progress()))
  }
}
