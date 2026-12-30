import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class SQLSnippetTests: XCTestCase {
  private let mysql = SQLVocabulary.shared(SQLDialect(lite: false, serverVersion: "8.0.36"))
  private let maria = SQLVocabulary.shared(SQLDialect(lite: false, serverVersion: "5.5.5-10.11.8-MariaDB"))
  private let sqlite = SQLVocabulary.shared(SQLDialect(lite: true, serverVersion: "3.46.0"))

  private func keys(_ vocabulary: SQLVocabulary, _ mine: [SQLSnippet] = []) -> Set<String> {
    Set(SQLSnippet.available(in: vocabulary, personal: mine).map(\.trigger))
  }

  func testCatalogAndTranslations() throws {
    let builtIn = SQLSnippet.builtIn
    XCTAssertEqual(builtIn.count, 80)
    XCTAssertEqual(Set(builtIn.map { $0.trigger.uppercased() }).count, builtIn.count)
    XCTAssertEqual(Set(builtIn.map(\.group)), Set(SQLSnippet.Group.allCases.dropFirst()))
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("locales")
    let packs = LanguagePack.load(from: folder)
    XCTAssertGreaterThanOrEqual(packs.count, 2)
    for pack in packs {
      for group in SQLSnippet.Group.allCases { XCTAssertNotNil(pack.strings[group.key], group.key) }
      for item in builtIn {
        XCTAssertNotNil(pack.strings["snippet.title." + item.trigger], pack.locale + " " + item.trigger)
      }
    }
    for item in builtIn {
      XCTAssertTrue(item.valid, item.trigger)
      XCTAssertEqual(item.body.components(separatedBy: "${cursor}").count, 2, item.trigger)
      let inserted = SQLSnippet.expand(item.body, selection: "订单🌊")
      XCTAssertFalse(inserted.value.contains("${"), item.trigger)
      XCTAssertLessThanOrEqual(inserted.caret, inserted.value.utf16.count)
      XCTAssertEqual(item.candidate.expansion, item.body)
    }
    let original: Set<String> = ["selall", "selwhere", "selcount", "joinleft", "groupcount", "casewhen"]
    for words in [mysql, maria, sqlite] {
      XCTAssertTrue(original.isSubset(of: keys(words)))
      XCTAssertGreaterThanOrEqual(keys(words).count, 60)
    }
  }

  func testDialectsAndVersions() {
    let mysqlOnly = keys(mysql), mariaOnly = keys(maria), sqliteOnly = keys(sqlite)
    for dialect in [mysqlOnly, mariaOnly] {
      XCTAssertTrue(["dtweek", "showidx", "insdup", "strconcat", "explainq"].allSatisfy(dialect.contains))
      XCTAssertTrue(dialect.isDisjoint(with: ["liteweek", "litecols", "insconflict", "liteplan"]))
    }
    XCTAssertTrue(["liteweek", "litecols", "insconflict", "liteplan"].allSatisfy(sqliteOnly.contains))
    XCTAssertTrue(sqliteOnly.isDisjoint(with: ["dtweek", "insdup", "showidx", "strconcat", "explainq"]))
    let legacy = SQLVocabulary.shared(SQLDialect(lite: false, serverVersion: "5.6.51"))
    let oldLite = SQLVocabulary.shared(SQLDialect(lite: true, serverVersion: "3.22.0"))
    XCTAssertTrue(keys(legacy).isDisjoint(with: ["withcte", "winrow", "jsonget", "jsonpretty"]))
    XCTAssertTrue(keys(oldLite).isDisjoint(with: ["winrow", "insconflict", "jsonpretty"]))
    XCTAssertTrue(["withcte", "winrow", "jsonget", "jsonpretty"].allSatisfy(mysqlOnly.contains))
    let personal = SQLSnippet.Scope.allCases.map { SQLSnippet(trigger: "my_" + $0.rawValue, body: "1", scope: $0) }
    XCTAssertEqual(keys(mysql, personal).subtracting(mysqlOnly), ["my_all", "my_mysql", "my_server"])
    XCTAssertEqual(keys(maria, personal).subtracting(mariaOnly), ["my_all", "my_maria", "my_server"])
    XCTAssertEqual(keys(sqlite, personal).subtracting(sqliteOnly), ["my_all", "my_sqlite"])
  }

  func testCTEVersionBoundaries() {
    for (version, lite, plain, recursive) in [
      ("8.0.0", false, false, false), ("8.0.1", false, true, true),
      ("10.2.0-MariaDB", false, false, false), ("5.5.5-10.2.1-MariaDB", false, true, false),
      ("10.2.2-MariaDB", false, true, true),
      ("3.8.2", true, false, false), ("3.8.3", true, true, true),
    ] {
      let words = SQLVocabulary.shared(SQLDialect(lite: lite, serverVersion: version))
      let triggers = keys(words)
      XCTAssertEqual(words.keywords.contains("WITH"), plain, version)
      XCTAssertEqual(words.keywords.contains("RECURSIVE"), recursive, version)
      XCTAssertEqual(words.continuations["WITH"]?.contains("RECURSIVE") == true, recursive, version)
      XCTAssertEqual(triggers.contains("withcte"), plain, version)
      XCTAssertEqual(triggers.contains("withrecursive"), recursive, version)
    }
  }

  func testUpgradePreservesExistingTriggerAndBody() throws {
    let old = Data(#"[{"trigger":"SeLPaGe","body":"SELECT '旧版🌊'"}]"#.utf8)
    var mine = try JSONDecoder().decode([SQLSnippet].self, from: old)
    XCTAssertEqual(mine[0].engine, .all)
    XCTAssertEqual(mine[0].title, "SeLPaGe")
    XCTAssertEqual(mine[0].group, .mine)
    let visible = SQLSnippet.available(in: mysql, personal: mine)
    XCTAssertEqual(visible.filter { $0.trigger.lowercased() == "selpage" }, mine)
    XCTAssertNil(SQLSnippet.validationError(mine, replacing: mine))
    XCTAssertNotNil(SQLSnippet.validationError(mine, replacing: []))
    XCTAssertTrue(keys(mysql).contains("selpage"))
    mine.append(SQLSnippet(trigger: "my_report", body: "SELECT 2", name: "报表", scope: .sqlite))
    let encoded = try JSONEncoder().encode(mine)
    XCTAssertEqual(try JSONDecoder().decode([SQLSnippet].self, from: encoded), mine)
    XCTAssertNil(SQLSnippet.validationError(mine, replacing: [mine[0]]))
    XCTAssertFalse(keys(maria, mine).contains("my_report"))
    XCTAssertTrue(keys(sqlite, mine).contains("my_report"))
    mine[0].scope = .sqlite
    XCTAssertTrue(keys(mysql, mine).contains("selpage"))
    XCTAssertFalse(keys(mysql, mine).contains("SeLPaGe"))
    XCTAssertTrue(keys(sqlite, mine).contains("SeLPaGe"))
    XCTAssertFalse(keys(sqlite, mine).contains("selpage"))
  }

  func testValidationAndUniqueCopies() {
    let source = SQLSnippet(trigger: String(repeating: "a", count: 32), body: "SELECT 1")
    let first = source.duplicate(in: [source]), second = source.duplicate(in: [source, first])
    XCTAssertTrue(first.valid && second.valid && first != second)
    XCTAssertNil(SQLSnippet.validationError([first, second], replacing: []))
    XCTAssertEqual(SQLSnippet.validationError([first, first], replacing: []), "snippet.duplicateTrigger")
    XCTAssertEqual(SQLSnippet.validationError([.init(trigger: "1", body: "x")], replacing: []), "snippet.badTrigger")
    XCTAssertEqual(SQLSnippet.validationError([.init(trigger: "x", body: "\u{0}")], replacing: []), "snippet.badBody")
    let limit = (0..<64).map { SQLSnippet(trigger: "user_\($0)", body: "SELECT 1") }
    XCTAssertNil(SQLSnippet.validationError(limit, replacing: []))
    XCTAssertEqual(SQLSnippet.validationError(limit + [source], replacing: []), "snippet.limit")
    XCTAssertFalse(SQLSnippet(trigger: "a", body: String(repeating: "🌊", count: 8193)).valid)
  }

  func testFullLibraryCompletion() throws {
    let library = (0..<64).map { i in
      SQLSnippet(trigger: "user_\(i)", body: "SELECT \(i)".padding(toLength: 32768, withPad: " ", startingAt: 0))
    }
    XCTAssertNil(SQLSnippet.validationError(library, replacing: []))
    let source = "user_63" as NSString
    var index = SQLTextIndex()
    index.reset(source, lite: false)
    let query = try XCTUnwrap(SQLCompletion(source, caret: source.length, index: &index, vocabulary: mysql))
    let options = EditorOptions()
    var times = [UInt64]()
    for _ in 0..<200 {
      let start = DispatchTime.now().uptimeNanoseconds
      let choices = query.choices(vocabulary: mysql, options: options, catalog: [],
        snippets: SQLSnippet.available(in: mysql, personal: library))
      times.append(DispatchTime.now().uptimeNanoseconds - start)
      XCTAssertEqual(choices.first?.name, library.last?.trigger)
      XCTAssertEqual(choices.first?.expansion, library.last?.body)
    }
    times.sort()
    print("SQL snippets 64 × 32 KiB, 200 requests, p50 \(times[99] / 1000) µs, p95 \(times[189] / 1000) µs, max \(times[199] / 1000) µs")
  }

  func testSQLiteReadOnlyTemplates() {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let version = String(cString: sqlite3_libversion())
    let words = SQLVocabulary.shared(SQLDialect(lite: true, serverVersion: version))
    let source = "(SELECT 1 AS id, 'a,b' AS name, 12 AS amount, 1 AS status, 1 AS parent_id, CURRENT_TIMESTAMP AS created_at)"
    let prefix = "WITH sample AS " + source + " "
    for item in SQLSnippet.available(in: words, personal: []) {
      func fill(_ selection: String, _ typing: String = "") -> String {
        let part = SQLSnippet.expand(item.body, selection: selection)
        return (part.value as NSString).replacingCharacters(in: NSRange(location: part.caret, length: 0), with: typing)
      }
      let sql: String
      switch item.group {
      case .query:
        switch item.trigger {
        case "seldistinct": sql = prefix + fill("name", "sample")
        case "selwhere": sql = prefix + fill("sample", "amount > 0")
        case "selafter", "selin": sql = prefix + fill("sample", "0")
        default: sql = prefix + fill("sample")
        }
      case .join:
        if item.trigger == "unionall" { sql = prefix + fill("sample", "sample") }
        else if item.body.hasPrefix("WHERE") { sql = prefix + "SELECT id FROM sample AS p " + fill("sample", "p.id") }
        else { sql = prefix + "SELECT a.id FROM sample AS a " + fill("sample AS b", "a.id = b.id") }
      case .aggregate:
        switch item.trigger {
        case "groupcount", "grouphaving": sql = prefix + fill("status", "sample")
        case "groupsum": sql = prefix + fill("sample")
        default: sql = prefix + "SELECT " + fill("amount > 0") + " FROM sample"
        }
      case .advanced:
        switch item.trigger {
        case "withcte": sql = fill(source, "id = 1")
        case "withrecursive": sql = fill("")
        default: sql = prefix + "SELECT " + fill("amount") + " FROM sample"
        }
      case .date where item.body.hasPrefix("WHERE"):
        sql = prefix + "SELECT id FROM sample " + fill("created_at")
      case .date, .text, .condition: sql = "SELECT " + fill("'a,b'")
      case .inspect: sql = fill(item.trigger == "liteplan" ? "SELECT 1" : "sqlite_master")
      case .json: sql = "SELECT " + fill(#"'{"name":"sample"}'"#)
      case .mine, .write, .schema, .transaction: continue
      }
      var statement: OpaquePointer?
      defer { sqlite3_finalize(statement) }
      guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
        XCTFail(item.trigger + " " + String(cString: sqlite3_errmsg(db)))
        continue
      }
      guard sqlite3_stmt_readonly(statement) == 1 else { XCTFail(item.trigger); continue }
      var result = sqlite3_step(statement)
      if result == SQLITE_ROW && item.trigger == "litesplit" {
        XCTAssertEqual(String(cString: sqlite3_column_text(statement, 0)), "a")
      }
      if item.group == .date || item.group == .text || item.group == .condition {
        XCTAssertEqual(result, item.trigger == "liteprev" ? SQLITE_DONE : SQLITE_ROW, item.trigger)
      }
      while result == SQLITE_ROW { result = sqlite3_step(statement) }
      XCTAssertEqual(result, SQLITE_DONE, item.trigger)
    }
  }
}
