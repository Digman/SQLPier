import Foundation
import XCTest

@testable import SQLPier

final class QueryHistoryTests: XCTestCase {
  private final class MemoryDefaults: UserDefaults {
    var values = [String: Any]()
    override func object(forKey key: String) -> Any? { values[key] }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func array(forKey key: String) -> [Any]? { values[key] as? [Any] }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
  }

  private let start = Date(timeIntervalSince1970: 1_700_000_000)
  private let profile: Object = ["id": "local", "revision": 7]

  private func item(_ sql: String, state: QueryRecord.State = .success) -> QueryRecord {
    QueryRecord(id: UUID(), connection: "local", revision: 7, database: "orders",
      date: start, sql: sql, state: state, milliseconds: 527)
  }

  func testArchiveIsOptInAndCompletionIsIdempotent() {
    let storage = MemoryDefaults()
    let archive = QueryArchive(storage)
    var tab = QueryTimeline()
    XCTAssertFalse(archive.enabled)
    tab.begin("SELECT 1", job: "a", profile: profile, database: "orders", date: start, token: archive.token)
    archive.setEnabled(true)
    tab.finish(job: "a", state: .success, milliseconds: 1, archive: archive)
    XCTAssertEqual(archive.count, 0)
    tab.begin("DELIMITER $$\nSELECT '🌊'$$", job: "b", profile: profile, database: "store",
      date: start.addingTimeInterval(1), token: archive.token)
    tab.markUnknown(job: "b")
    XCTAssertEqual(tab.entries.first?.state, .unknown)
    tab.finish(job: "wrong", state: .failed, milliseconds: 3, archive: archive)
    XCTAssertTrue(archive.records.isEmpty)
    tab.finish(job: "b", state: .success, milliseconds: 250, archive: archive)
    tab.finish(job: "b", state: .failed, milliseconds: 300, archive: archive)
    let opened = QueryArchive(storage)
    XCTAssertTrue(opened.enabled)
    XCTAssertEqual(opened.records.count, 1)
    XCTAssertEqual(opened.records.first?.state, .success)
    XCTAssertEqual(opened.records.first?.database, "store")
    XCTAssertEqual(opened.records.first?.milliseconds, 250)
    XCTAssertTrue(opened.records.first?.sql.contains("🌊") == true)
    XCTAssertTrue(opened.contains(connection: "local", revision: 7))
    XCTAssertFalse(opened.contains(connection: "local", revision: 8))
    XCTAssertFalse(opened.contains(connection: "remote", revision: 7))
    XCTAssertEqual(tab.merged(with: opened.records, connection: "local", revision: 7), tab.entries)
    let empty = QueryTimeline()
    XCTAssertTrue(empty.merged(with: opened.records, connection: "remote", revision: 7).isEmpty)
    opened.remove(Set(opened.records.map(\.id)))
    XCTAssertFalse(opened.canClear)
    XCTAssertEqual(QueryArchive(storage).count, 0)
    XCTAssertEqual(tab.entries.count, 2)
  }

  func testSavedWorkspaceHistorySurvivesReopeningButNeverArchivesExecutionHandles() {
    let storage = MemoryDefaults()
    let archive = QueryArchive(storage)
    archive.setEnabled(true)
    var first = profile
    first["workspaceID"] = "workspace:" + UUID().uuidString
    var tab = QueryTimeline()
    tab.begin("SELECT 42", job: "a", profile: first, database: "sales", date: start, token: archive.token)
    tab.finish(job: "a", state: .success, milliseconds: 7, archive: archive)
    var reopened = profile
    reopened["workspaceID"] = "workspace:" + UUID().uuidString
    XCTAssertNotEqual(first.executionID, reopened.executionID)
    let records = QueryArchive(storage).records
    let next = QueryTimeline()
    XCTAssertEqual(next.merged(with: records, connection: reopened.str("id"), revision: 7), tab.entries)
    XCTAssertTrue(next.merged(with: records, connection: reopened.str("id"), revision: 8).isEmpty)
    let request: Object = ["id": first.executionID, "revision": 7]
    tab.begin("SELECT 2", job: "b", profile: request, database: "sales", date: start, token: archive.token)
    tab.finish(job: "b", state: .success, milliseconds: 1, archive: archive)
    XCTAssertEqual(QueryArchive(storage).records, records)
    XCTAssertFalse(QueryArchive.suitable(tab.entries[0]))
  }

  func testQuickConnectKeepsOnlyTabHistoryEvenWhenArchiveIsEnabled() {
    let storage = MemoryDefaults()
    let archive = QueryArchive(storage)
    archive.setEnabled(true)
    var tab = QueryTimeline()
    let quick: Object = ["id": "quick:" + UUID().uuidString, "revision": 0]
    tab.begin("SELECT 123", job: "quick", profile: quick, database: "db", date: start, token: archive.token)
    tab.finish(job: "quick", state: .success, milliseconds: 1, archive: archive)
    XCTAssertEqual(tab.entries.first?.sql, "SELECT 123")
    XCTAssertTrue(archive.records.isEmpty)
    XCTAssertNil(storage.values["history.queries"])
    XCTAssertFalse(QueryArchive.suitable(tab.entries[0]))
  }

  func testNoLateCaptureAfterClearOrDisable() {
    let archive = QueryArchive(nil)
    archive.setEnabled(true)
    let first = archive.token
    archive.append(item("SELECT 1"), using: first)
    archive.setEnabled(false)
    XCTAssertTrue(archive.records.isEmpty)
    XCTAssertEqual(archive.count, 1)
    archive.setEnabled(true)
    archive.append(item("SELECT 2"), using: first)
    XCTAssertEqual(archive.count, 1)
    let second = archive.token
    archive.clear()
    archive.append(item("SELECT 3"), using: second)
    XCTAssertTrue(archive.records.isEmpty)
    archive.append(item("SELECT 4"), using: archive.token)
    XCTAssertEqual(archive.records.first?.sql, "SELECT 4")
  }

  func testCredentialSyntaxAndLimits() {
    let archive = QueryArchive(nil)
    archive.setEnabled(true)
    for sql in [
      "SET PASSWORD = 'example'", "ALTER USER x IDENTIFIED/* note */BY 'example'",
      "UPDATE users SET api_key = 'example'", "SELECT 'mysql://foo:bar@example.invalid'",
      "PRAGMA main.key='example'", "SELECT 'Bearer example'", "SELECT ACCESS_KEY FROM t",
      String(repeating: "x", count: 16385),
    ] {
      archive.append(item(sql), using: archive.token)
    }
    archive.append(item("SELECT 2", state: .unknown), using: archive.token)
    XCTAssertEqual(archive.count, 0)
    for i in 0...510 { archive.append(item("SELECT \(i)"), using: archive.token) }
    XCTAssertEqual(archive.count, QueryArchive.recordLimit)
    XCTAssertEqual(archive.records.last?.sql, "SELECT 11")
    let large = item(String(repeating: "x", count: 16384))
    for _ in 0...50 { archive.append(item(large.sql), using: archive.token) }
    XCTAssertLessThan(archive.count, 33)
    var tab = QueryTimeline()
    for i in 0...110 {
      tab.begin("SELECT \(i)", job: "\(i)", profile: profile, database: "test", date: start)
      tab.finish(job: "\(i)", state: .success, milliseconds: 1, archive: archive)
    }
    XCTAssertEqual(tab.entries.count, 100)
    XCTAssertEqual(tab.entries.last?.sql, "SELECT 11")
  }

  func testCredentialStatementsNeverPersistEvenOnFailure() {
    let storage = MemoryDefaults()
    let archive = QueryArchive(storage)
    archive.setEnabled(true)
    for sql in [
      "INSERT INTO sessions(cookie) VALUES ('example')",
      "UPDATE sessions SET `credentials`='example'",
      #"PRAGMA "main".key='example'"#, "pragma [temp].`reKey` ('example')",
      #"PRAGMA /* note */ "vault name" . "hexkey" = 'example'"#,
      "ATTACH DATABASE 'other' AS data KEY 'example'",
    ] {
      for state in [QueryRecord.State.failed, .partial, .success] {
        archive.append(item(sql, state: state), using: archive.token)
      }
    }
    XCTAssertFalse(archive.canClear)
    XCTAssertNil(storage.values["history.queries"])
    archive.append(item("PRAGMA foreign_keys"), using: archive.token)
    XCTAssertEqual(QueryArchive(storage).count, 1)
  }

  func testClearCanEraseUnreadableOrFilteredArchive() throws {
    let storage = MemoryDefaults()
    let filtered = try JSONEncoder().encode(item("SELECT cookie FROM t", state: .failed))
    let malformed: [Any] = [Data([0]), [Data([1])], [filtered], [filtered, "invalid"]]
    for raw in malformed {
      storage.values["history.queries"] = raw
      let archive = QueryArchive(storage)
      XCTAssertFalse(archive.enabled)
      XCTAssertEqual(archive.count, 0)
      XCTAssertTrue(archive.canClear)
      archive.clear()
      XCTAssertNil(storage.values["history.queries"])
      XCTAssertFalse(archive.canClear)
    }
  }

  func testHistoryFiltersCombineDatabaseStateDurationAndDate() {
    let entry = item("SELECT id FROM invoices", state: .failed)
    var filter = QueryHistoryFilter(database: "orders", state: .failed, minimum: 500, period: .today)
    XCTAssertTrue(filter.accepts(entry, now: start))
    let tomorrow = start.addingTimeInterval(86400)
    XCTAssertFalse(filter.accepts(entry, now: tomorrow))
    filter.period = .week
    XCTAssertTrue(filter.accepts(entry, now: tomorrow))
    filter.minimum = 1000
    XCTAssertFalse(filter.accepts(entry, now: tomorrow))
    filter.minimum = 0
    filter.database = "other"
    XCTAssertFalse(filter.accepts(entry, now: tomorrow))
    filter.database = nil
    filter.state = .partial
    XCTAssertFalse(filter.accepts(entry, now: tomorrow))
    filter.state = nil
    filter.period = .month
    XCTAssertFalse(filter.accepts(entry, now: start.addingTimeInterval(32 * 86400)))
  }

  func testFavoritesRetainGroupAndRejectConcurrentMove() throws {
    let storage = MemoryDefaults()
    let store = FavoriteStore(storage)
    let favorite = SavedQuery(title: "Totals", sql: "SELECT 1", group: "Billing")
    try store.change(nil, to: favorite)
    let second = FavoriteStore(storage)
    XCTAssertEqual(second.all, [favorite])
    XCTAssertTrue(favorite.contains("billing"))
    let changed = SavedQuery(title: "Totals", sql: "SELECT 1", group: "Reports")
    try store.change(favorite, to: changed)
    XCTAssertThrowsError(try second.change(favorite, to: nil))
    XCTAssertThrowsError(try store.change(changed, to: SavedQuery(title: "Totals", sql: "SELECT 1", group: "a\nb")))
    XCTAssertEqual(second.all, [changed])
    try second.change(changed, to: nil)
    XCTAssertTrue(store.all.isEmpty)
  }

  func testHistoryActionTargetsActualSQLWithEmbeddedSeparators() {
    let sql = ["SELECT '🌊';\n-- 2\nSELECT 'a';", "SELECT 'b';", "SELECT 'b';", "SELECT 1;\r\n\nSELECT 2;"]
    let entries = sql.map { item($0) }
    let log = HistoryLog(entries)
    let text = log.text as NSString
    func record(at offset: Int) -> UUID? { HistoryLog.record(at: offset, in: log.rows) }
    XCTAssertEqual(log.text, sql.joined(separator: "\n"))
    XCTAssertEqual(log.rows.map(\.id), entries.map(\.id))
    XCTAssertEqual(log.rows.map { text.substring(with: $0.sql) }, sql)
    XCTAssertEqual(record(at: text.range(of: "'a'").location), entries[0].id)
    XCTAssertEqual(record(at: text.range(of: "'b'").location), entries[1].id)
    XCTAssertEqual(record(at: text.range(of: "'b'", options: .backwards).location), entries[2].id)
    XCTAssertNil(record(at: NSMaxRange(log.rows[0].sql)))
    XCTAssertNil(record(at: text.length))
    XCTAssertNil(record(at: -1))
    XCTAssertTrue(HistoryLog([]).text.isEmpty)
    XCTAssertTrue(HistoryLog([]).rows.isEmpty)
  }

  func testHistoryMetadataIsNotCopiedOrExportedWithSQL() {
    let sql = "DELIMITER $$\nSELECT '中文'$$\nDELIMITER ;"
    var partial = item(sql, state: .partial)
    partial.milliseconds = 123456
    var unknown = item("SELECT 5;", state: .unknown)
    unknown.milliseconds = nil
    let log = HistoryLog([partial, unknown])
    XCTAssertEqual(log.rows.map(\.state), [.partial, .unknown])
    XCTAssertEqual(log.rows.map(\.duration), ["123.5 s", "—"])
    XCTAssertEqual(log.rows.first?.time.count, 8)
    XCTAssertEqual(log.text, sql + "\nSELECT 5;")
    XCTAssertEqual(QueryMessages.historyText([sql, unknown.sql]), "-- 1\n" + sql + "\n\n-- 2\nSELECT 5;")
  }

  func testDiagnosticsAreMeasuredAndOfflineReportEscapesDynamicData() throws {
    let raw: Object = [
      "engine": "mysql", "readMicros": 2000, "stages": [], "interrupted": false,
      "statement": ["NO_INDEX_USED": 1, "SORT_MERGE_PASSES": 0, "CREATED_TMP_DISK_TABLES": 2],
      "counters": ["WARNINGS": 3],
    ]
    let page: Object = ["analysis": raw, "done": true, "sets": 1, "error": NSNull()]
    let analysis = try XCTUnwrap(QueryAnalysis.decode(page, lite: false))
    let report = QueryReport(sql: "SELECT '</pre><img>'", rows: 4, sets: 1, serviceMS: 3,
      totalMS: 9, truncated: false, requested: true, analysis: analysis)
    XCTAssertEqual(report.table(.diagnostics).rows.map { $0[0] }, ["NO_INDEX_USED", "CREATED_TMP_DISK_TABLES"])
    XCTAssertTrue(report.plain.contains("NO_INDEX_USED"))
    XCTAssertTrue(report.html.contains("default-src 'none'"))
    XCTAssertTrue(report.html.contains("href=\"#sql\""))
    XCTAssertFalse(report.html.contains("<img>"))
    var interrupted = report
    interrupted.disconnect = .afterQuery
    XCTAssertTrue(interrupted.table(.diagnostics).rows.isEmpty)
  }
}
