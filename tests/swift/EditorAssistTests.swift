import Foundation
import XCTest

@testable import SQLPier

final class EditorAssistTests: XCTestCase {
  private let mysql = SQLVocabulary.shared(SQLDialect(lite: false, serverVersion: "8.0.34"))
  private let sqlite = SQLVocabulary.shared(SQLDialect(lite: true, serverVersion: "3.45.1"))

  private func context(_ marked: String, db: SQLVocabulary? = nil) -> SQLCompletion? {
    let parts = marked.components(separatedBy: "|")
    precondition(parts.count == 2)
    let source = parts.joined() as NSString
    let words = db ?? mysql
    var index = SQLTextIndex()
    index.reset(source, lite: words.dialect.lite)
    return SQLCompletion(source, caret: parts[0].utf16.count, index: &index, vocabulary: words)
  }

  func testEngineVersionAndSignatures() {
    let maria = SQLDialect(lite: false, serverVersion: "5.5.5-10.11.8-MariaDB")
    XCTAssertEqual(maria.version, 101108)
    XCTAssertEqual(maria.engine, .maria)
    XCTAssertNotNil(SQLVocabulary.shared(maria).functions["JSON_TABLE"])
    let old = SQLVocabulary.shared(SQLDialect(lite: false, serverVersion: "5.7.44-log"))
    XCTAssertNil(old.functions["JSON_TABLE"])
    XCTAssertNil(old.functions["ROW_NUMBER"])
    XCTAssertNotNil(old.functions["JSON_EXTRACT"])
    XCTAssertNotNil(mysql.functions["JSON_TABLE"])
    XCTAssertNotNil(mysql.functions["DATE_FORMAT"])
    XCTAssertNotNil(mysql.functions["JSON_VALUE"])
    XCTAssertTrue(mysql.highlighted.contains("ROW_NUMBER"))
    XCTAssertTrue(mysql.types.contains("VARCHAR"))
    XCTAssertTrue(mysql.keywords.contains("PROCESSLIST"))
    XCTAssertNotNil(sqlite.functions["STRFTIME"])
    XCTAssertNotNil(sqlite.functions["JSONB"])
    XCTAssertNil(sqlite.functions["DATE_FORMAT"])
    XCTAssertNil(sqlite.functions["JSON_TABLE"])
    XCTAssertFalse(sqlite.keywords.contains("SHOW"))
    let lite = SQLVocabulary.shared(SQLDialect(lite: true, serverVersion: "3.35.2"))
    XCTAssertNil(lite.functions["JSONB"])
    XCTAssertTrue(lite.keywords.contains("WITH"))
    XCTAssertNil(SQLDialect(lite: false).version)
    XCTAssertTrue(mysql.matching("JSON_", fuzzy: false).allSatisfy { $0.name.hasPrefix("JSON_") })
  }

  func testVersionedFunctionsAndMaintenanceReleases() {
    for (version, present, missing) in [
      ("5.7.8", "JSON_ARRAY_INSERT", "JSON_ARRAY_APPEND"),
      ("5.7.21", "JSON_ARRAY_APPEND", "JSON_STORAGE_SIZE"),
      ("5.7.22", "JSON_MERGE_PATCH", "REGEXP_REPLACE"),
      ("5.7.22", "JSON_STORAGE_SIZE", "JSON_STORAGE_FREE"),
      ("8.0.0", "ANY_VALUE", "GROUPING"),
      ("8.0.1", "GROUPING", "JSON_STORAGE_SIZE"),
      ("8.0.1", "GROUPING", "JSON_STORAGE_FREE"),
      ("8.0.2", "JSON_STORAGE_SIZE", "JSON_TABLE"),
      ("8.0.2", "JSON_STORAGE_FREE", "JSON_TABLE"),
      ("8.0.2", "JSON_ARRAYAGG", "JSON_MERGE_PRESERVE"),
      ("8.0.20", "REGEXP_LIKE", "JSON_VALUE"),
      ("5.5.5-10.2.25-MariaDB", "JSON_MERGE_PATCH", "JSON_ARRAYAGG"),
      ("10.3.15-MariaDB", "JSON_VALUE", "JSON_MERGE_PATCH"),
      ("10.4.4-MariaDB", "REGEXP_INSTR", "JSON_MERGE_PRESERVE"),
      ("10.6.11-MariaDB", "JSON_TABLE", "JSON_PRETTY"),
      ("10.6.12-MariaDB", "JSON_PRETTY", "JSON_OVERLAPS"),
      ("10.9.1-MariaDB", "JSON_OVERLAPS", "REGEXP_LIKE"),
      ("10.11.2-MariaDB", "JSON_PRETTY", "GROUPING"),
      ("10.11.2-MariaDB", "JSON_PRETTY", "JSON_STORAGE_SIZE"),
      ("10.11.2-MariaDB", "JSON_PRETTY", "JSON_STORAGE_FREE"),
    ] {
      let functions = SQLVocabulary.shared(SQLDialect(lite: false, serverVersion: version)).functions
      XCTAssertNotNil(functions[present], version)
      XCTAssertNil(functions[missing], version)
    }
  }

  func testLexicalExclusionsAndUTF16() throws {
    for sql in [
      "SELECT 'unclosed|", "SELECT 'it''s | here'", "SELECT 'it\\'s | here'", "SELECT `unclosed|",
      "SELECT \"unclosed|", "# SELECT NA|", "SELECT 1 -- COU|", "/* note\n COU| */",
    ] {
      XCTAssertNil(context(sql), sql)
    }
    XCTAssertNil(context("SELECT [x|]", db: sqlite))
    XCTAssertNil(context("--no space|", db: sqlite))
    let sql = "SELECT '🌊' AS `文字`, 字段名|"
    let result = try XCTUnwrap(context(sql))
    XCTAssertEqual(result.prefix, "字段名")
    XCTAssertEqual(result.range, (sql as NSString).range(of: "字段名"))
    XCTAssertNotNil(context("-- foo\r\nSELECT COU|"))
    XCTAssertNotNil(context("/* aa */ SELECT COU|"))
  }

  func testScopeAndAliasesToRightOfCaret() throws {
    let sql = """
      SELECT wrong FROM stale;
      SELECT o.| FROM `shop`.`订单` AS o
      LEFT JOIN people p ON p.id = o.buyer
      WHERE EXISTS (SELECT 1 FROM hidden h);
      SELECT secret FROM other
      """
    let query = try XCTUnwrap(context(sql))
    XCTAssertEqual(query.path, ["o"])
    XCTAssertEqual(query.sources.count, 2)
    XCTAssertEqual(query.binding(for: "o"), SQLBinding(database: "shop", table: "订单", alias: "o"))
    XCTAssertEqual(query.binding(for: "p")?.table, "people")
    XCTAssertNil(query.binding(for: "h"))
    XCTAssertEqual(context("SELECT `shop`.`users`.na|")?.path, ["shop", "users"])
    let nested = try XCTUnwrap(context("SELECT (SELECT q.| FROM inner_table q) FROM outer_table q"))
    XCTAssertEqual(nested.binding(for: "q")?.table, "inner_table")
    let aliases = try XCTUnwrap(context("SELECT COUNT(*) AS total FROM t ORDER BY to|"))
    XCTAssertEqual(aliases.projections, ["total"])
    XCTAssertEqual(
      aliases.choices(vocabulary: mysql, options: EditorOptions(), catalog: []).first?.name,
      "total")
    let fields = [SQLCandidate("order_id", .key), SQLCandidate("created", .column)]
    let qualified = query.choices(vocabulary: mysql, options: EditorOptions(), catalog: fields)
    XCTAssertEqual(Set(qualified.map(\.name)), ["order_id", "created"])
  }

  func testCrossDatabaseLookupUsesBoundedLiteralPrefixes() {
    let sql = EditorCatalog.objectQuery(database: "shop's", prefix: "日志_%!")
    XCTAssertTrue(sql.contains("WHERE TABLE_SCHEMA = 'shop''s'"))
    XCTAssertTrue(sql.contains("TABLE_NAME LIKE '日志!_!%!!%' ESCAPE '!'"))
    XCTAssertTrue(sql.hasSuffix("ORDER BY TABLE_NAME LIMIT 100"))
    XCTAssertTrue(EditorCatalog.objectQuery(database: "shop", prefix: "").contains("LIKE '%'"))
  }

  func testParameterPositionSkipsNestedCommasAndLiterals() throws {
    let hint = try XCTUnwrap(context("SELECT SUBSTRING(COALESCE(a, 'a,b'), 3, |)")?.signature)
    XCTAssertEqual(hint.name, "SUBSTRING")
    XCTAssertEqual(hint.current, 2)
    XCTAssertEqual((hint.title as NSString).substring(with: try XCTUnwrap(hint.emphasis)), "length")
    XCTAssertEqual(context("SELECT CONCAT(a, LOWER(b|))")?.signature?.name, "LOWER")
    XCTAssertEqual(context("SELECT COALESCE(a, /* , ) */ |)")?.signature?.current, 1)
    XCTAssertEqual(context("SELECT ROUND(a, |)")?.signature?.current, 1)
    XCTAssertNil(context("SELECT LOWER(a); SELECT |")?.signature)
  }

  func testFirstChoiceFollowsTheClauseNotTheCandidateKind() throws {
    let cases = [
      ("sel|", "SELECT"), ("SELECT * fro|", "FROM"), ("select u.* fr| from users u", "FROM"),
      ("SELECT id, name fr|", "FROM"), ("SELECT COUNT(*) AS n fro|", "FROM"),
      ("SELECT (SELECT name fr|) FROM outer_table", "FROM"),
      ("SELECT 1 /* FROM elsewhere */ fr|", "FROM"), ("DELETE fr|", "FROM"),
      ("SELECT * FROM users wh|", "WHERE"), ("SELECT * FROM users ord|", "ORDER BY"),
      ("SELECT * FROM users gro|", "GROUP BY"), ("SELECT * FROM users li|", "LIMIT"),
      ("SELECT * FROM users le|", "LEFT JOIN"), ("SELECT * FROM users u JOIN orders o o|", "ON"),
      ("SELECT * FROM t WHERE x = 1 ord|", "ORDER BY"), ("SELECT * FROM t GROUP BY x ha|", "HAVING"),
      ("UPDATE users se|", "SET"), ("INSERT INTO users (id, name) val|", "VALUES"),
      ("SELECT cou|", "COUNT"), ("SELECT gro|", "GROUP_CONCAT"), ("SELECT ord|", "ORD"),
      ("SELECT FROM_UN|", "FROM_UNIXTIME"), ("SELECT x, fro|", "FROM_DAYS"),
      ("SELECT * FROM t WHERE n = fro|", "FROM_DAYS"), ("SELECT x * fro|", "FROM_DAYS"),
      ("SELECT IFNULL(x, fro|)", "FROM_DAYS"), ("SELECT * FROM t FOR UP|", "UPDATE"),
      ("SHOW CREATE TA|", "TABLE"), ("ALTER TABLE t ADD CO|", "COLUMN"),
    ]
    for (sql, expected) in cases {
      let c = try XCTUnwrap(context(sql))
      let items = c.choices(vocabulary: mysql, options: EditorOptions(), catalog: [])
      XCTAssertEqual(items.first?.name, expected, sql)
    }
    let from = try XCTUnwrap(context("SELECT * fro|"))
    let items = from.choices(vocabulary: mysql, options: EditorOptions(), catalog: [SQLCandidate("fro", .column)])
    XCTAssertEqual(items.first?.name, "FROM")
    XCTAssertTrue(items.contains { $0.name == "FROM_DAYS" })
    let values = try XCTUnwrap(context("INSERT INTO users (id) val|"))
    XCTAssertEqual(values.choices(vocabulary: mysql, options: EditorOptions(), catalog: []).first?.kind, .keyword)
  }

  func testPhraseTailsAndVersionSpecificWords() throws {
    for (sql, expected) in [("SELECT * FROM t ORDER B|", "BY"), ("SELECT * FROM t GROUP B|", "BY"),
      ("SELECT * FROM t LEFT OUTER JO|", "JOIN"), ("SHOW CREATE DA|", "DATABASE"),
      ("SHOW FULL COL|", "COLUMNS"), ("SHOW INDEX FR|", "FROM"),
      ("INSERT INTO t VALUES (1) ON DUPLICATE K|", "KEY UPDATE"),
      ("CREATE TABLE IF NOT EX|", "EXISTS"), ("SELECT * FROM t LOCK IN SH|", "SHARE MODE")] {
      let c = try XCTUnwrap(context(sql))
      let item = try XCTUnwrap(c.choices(vocabulary: mysql, options: .init(), catalog: []).first, sql)
      XCTAssertEqual(c.insertion(item, vocabulary: mysql, options: .init()).value, expected, sql)
    }
    let old = SQLVocabulary.shared(SQLDialect(lite: false, serverVersion: "5.7.44"))
    XCTAssertFalse(old.continuations["FOR"]?.contains("SHARE") == true)
    XCTAssertTrue(mysql.continuations["FOR"]?.contains("SHARE") == true)
    XCTAssertNil(sqlite.continuations["SHOW"])
    XCTAssertEqual(mysql.functions["DEFAULT"], ["column"])
    XCTAssertEqual(sqlite.functions["IIF"], ["condition, yes, no"])
    let modern = SQLVocabulary.shared(SQLDialect(lite: true, serverVersion: "3.49.0"))
    XCTAssertEqual(modern.functions["IF"]?.count, 3)
    XCTAssertEqual(modern.functions["IIF"], modern.functions["IF"])
    let lower = try XCTUnwrap(context("select * from t order b|"))
    var options = EditorOptions()
    options.keywordCase = "typed"
    let by = try XCTUnwrap(lower.choices(vocabulary: mysql, options: options, catalog: []).first)
    XCTAssertEqual(lower.insertion(by, vocabulary: mysql, options: options).value, "by")
    options.context = false
    let raw = try XCTUnwrap(context("SELECT * FROM users ord|"))
    XCTAssertEqual(raw.choices(vocabulary: mysql, options: options, catalog: []).first?.name, "ORD")
  }

  func testLocalTablesUseOnlyTheirDeclaredOrProjectedNames() throws {
    let physical = [SQLCandidate("private_key", .column)]
    for (sql, expected) in [
      ("WITH totals AS (SELECT user_id, SUM(amount) AS total FROM orders GROUP BY user_id) SELECT t.| FROM totals t", ["user_id", "total"]),
      ("WITH a AS (SELECT id FROM x), b(uid, n) AS (SELECT id, 2 FROM a) SELECT b.| FROM b", ["uid", "n"]),
      ("WITH RECURSIVE x(id) AS (SELECT 1 UNION ALL SELECT x.| FROM x) SELECT * FROM x", ["id"]),
      ("SELECT d.| FROM (SELECT x.id, x.name AS `display name`, count(*) n FROM users x) AS d", ["id", "display name", "n"]),
      ("SELECT d.| FROM (SELECT * FROM hidden) d", []),
      ("SELECT d.| FROM (SELECT a AS first_name FROM t UNION ALL SELECT b AS other FROM s) d", ["first_name"]),
    ] {
      let query = try XCTUnwrap(context(sql))
      let items = query.choices(vocabulary: mysql, options: .init(), catalog: physical)
      XCTAssertEqual(Set(items.map(\.name)), Set(expected), sql)
    }
    let shadow = try XCTUnwrap(context("WITH x(id) AS (SELECT 1), y(secret) AS (SELECT 2) SELECT (SELECT se| FROM x q) FROM y q"))
    XCTAssertEqual(shadow.sources.map(\.table), ["x"])
    XCTAssertFalse(shadow.choices(vocabulary: mysql, options: .init(), catalog: []).contains { $0.name == "secret" })
    let correlated = try XCTUnwrap(context("SELECT (SELECT se| FROM x q) FROM y p"))
    XCTAssertEqual(correlated.sources.map(\.reference), ["q", "p"])
    let distinct = try XCTUnwrap(context("SELECT (SELECT ou| FROM users) FROM Users"))
    XCTAssertEqual(distinct.sources.map(\.reference), ["users", "Users"])
    let same = try XCTUnwrap(context("SELECT (SELECT ou| FROM users) FROM Users", db: sqlite))
    XCTAssertEqual(same.sources.map(\.reference), ["users"])
    let upper = try XCTUnwrap(context("WITH totals(amount) AS (SELECT 1) SELECT TOTALS.| FROM totals", db: sqlite))
    XCTAssertEqual(upper.choices(vocabulary: sqlite, options: .init(), catalog: physical).map(\.name), ["amount"])
    let tables = try XCTUnwrap(context("WITH active_users AS (SELECT id FROM users) SELECT * FROM act|"))
    XCTAssertEqual(tables.choices(vocabulary: mysql, options: .init(), catalog: []).first?.name, "active_users")
    let arm = try XCTUnwrap(context("SELECT a FROM former t UNION ALL SELECT t.| FROM current_table t"))
    XCTAssertEqual(arm.sources.map(\.table), ["current_table"])
    let outer = try XCTUnwrap(context("WITH x AS (SELECT id FROM t) SELECT y.| FROM db.x y"))
    XCTAssertNil(outer.binding(for: "y")?.localColumns)
    XCTAssertEqual(outer.binding(for: "y")?.database, "db")
  }

  func testMultiTableFieldsPreserveSourceAndQuoteEachIdentifier() throws {
    let query = try XCTUnwrap(context("SELECT id| FROM customers AS c JOIN orders AS `a``b` ON c.id = 1"))
    let fields = query.sources.map { query.field(SQLCandidate("id", .column), from: $0, options: .init()) }
    let items = query.choices(vocabulary: mysql, options: .init(), catalog: fields + [SQLCandidate("id", .column)])
      .filter { $0.kind == .column }
    XCTAssertEqual(Set(items.map(\.displayName)), ["c.id", "a`b.id"])
    let insertions = items.map { query.insertion($0, vocabulary: mysql, options: .init()).value }
    XCTAssertEqual(Set(insertions), ["c.id", "`a``b`.id"])
    let scoped = try XCTUnwrap(context("SELECT c.i| FROM customers c JOIN orders o ON c.id=o.id"))
    let field = scoped.field(.init("id", .column), from: try XCTUnwrap(scoped.binding(for: "c")), options: .init())
    XCTAssertEqual(scoped.insertion(field, vocabulary: mysql, options: .init()).value, "id")
    let single = try XCTUnwrap(context("SELECT us| FROM customers c"))
    let own = single.field(.init("user_name", .column, detail: "TEXT"), from: try XCTUnwrap(single.sources.first), options: .init())
    let list = single.choices(vocabulary: mysql, options: .init(), catalog: [.init("us", .column), own])
    XCTAssertEqual(list.first?.name, "user_name")
    XCTAssertEqual(list.first?.sourceTable, "customers")
    XCTAssertEqual(list.first?.displayName, "user_name")
  }

  func testJoinRequiresOneUnambiguousPairAndCompleteOrderedKeys() throws {
    let c = try XCTUnwrap(context("SELECT * FROM orders o LEFT JOIN users u ON |"))
    let join = try XCTUnwrap(c.join)
    let key: Cells = [["orders", "fk", "1", "tenant", "users", "tenant"],
      ["orders", "fk", "2", "user_id", "users", "id"]]
    let candidates = join.conditions(key)
    let first = try XCTUnwrap(c.choices(vocabulary: mysql, options: .init(), catalog: candidates).first)
    XCTAssertEqual(first.kind, .condition)
    let names = c.choices(vocabulary: mysql, options: .init(), catalog: candidates).map(\.name)
    XCTAssertFalse(names.contains("DELETE CASCADE") || names.contains("UPDATE CASCADE"))
    XCTAssertEqual(context("SELECT * FROM other.us|")?.place, .object)
    XCTAssertEqual(c.insertion(first, vocabulary: mysql, options: .init()).value,
      "`o`.`tenant` = `u`.`tenant` AND `o`.`user_id` = `u`.`id`")
    XCTAssertTrue(join.conditions([key[1]]).isEmpty)
    XCTAssertTrue(join.conditions(key + [key[1]]).isEmpty)
    XCTAssertTrue(join.conditions([["orders", "fk", "1", "owner", "other", "id"]]).isEmpty)
    XCTAssertTrue(join.conditions([["orders", "fk", "1", "owner", "users", NSNull()]]).isEmpty)
    XCTAssertTrue(join.conditions([]).isEmpty)
    XCTAssertTrue(join.conditions(Array(repeating: key[0], count: 257)).isEmpty)
    XCTAssertNil(context("SELECT * FROM orders o JOIN users u ON o.id = |")?.join)
    XCTAssertNil(context("SELECT * FROM orders o JOIN orders p ON |")?.join)
    XCTAssertNil(context("WITH t AS (SELECT id FROM users) SELECT * FROM t JOIN orders o ON |")?.join)
    let cross = try XCTUnwrap(context("SELECT * FROM other.orders o JOIN users u ON |")?.join)
    XCTAssertNil(cross.query(database: "shop", lite: false))
    XCTAssertTrue(try XCTUnwrap(join.query(database: "a'b", lite: false)).contains("REFERENCED_TABLE_SCHEMA='a''b'"))
  }

  func testPositionFuzzyRankingAndDeduplication() throws {
    let options = EditorOptions()
    func preferred(_ sql: String, _ names: [SQLCandidate] = []) throws -> SQLCandidate? {
      try XCTUnwrap(context(sql)).choices(vocabulary: mysql, options: options, catalog: names).first
    }
    XCTAssertEqual(try preferred("show pr|")?.name, "PROCESSLIST")
    XCTAssertEqual(try preferred("SELECT date_f|")?.name, "DATE_FORMAT")
    XCTAssertEqual(try preferred("CREATE TABLE t (name VAR|)")?.kind, .type)
    XCTAssertEqual(try preferred("SELECT * FROM ord|", [SQLCandidate("orders", .table)])?.name, "orders")
    let query = try XCTUnwrap(context("SELECT dfrm|"))
    XCTAssertFalse(query.choices(vocabulary: mysql, options: options, catalog: []).contains { $0.name == "DATE_FORMAT" })
    var fuzzy = options
    fuzzy.fuzzy = true
    XCTAssertTrue(query.choices(vocabulary: mysql, options: fuzzy, catalog: []).contains { $0.name == "DATE_FORMAT" })
    let all = try XCTUnwrap(context("SELECT x.|"))
    let duplicate = SQLCandidate("é", .column)
    let other = SQLCandidate("e\u{301}", .column)
    let matches = all.choices(vocabulary: mysql, options: options, catalog: [duplicate, duplicate, other])
    XCTAssertEqual(matches.map { Data($0.name.utf8) }, [other, duplicate].map { Data($0.name.utf8) })
    let names = ["aa", "🌊", "a", "abc"].map { SQLCandidate($0, .column) }
    XCTAssertEqual(all.choices(vocabulary: mysql, options: options, catalog: names).map(\.name),
      ["a", "🌊", "aa", "abc"])
  }

  func testInsertionPolicyAndEscapedNames() throws {
    let query = try XCTUnwrap(context("select cou|"))
    let count = SQLCandidate("COUNT", .function, detail: "(expr)")
    var prefs = EditorOptions()
    XCTAssertEqual(query.insertion(count, vocabulary: mysql, options: prefs), SQLInsertion("COUNT()", caret: 6))
    prefs.functionCase = "typed"
    XCTAssertEqual(query.insertion(count, vocabulary: mysql, options: prefs).value, "count()")
    XCTAssertEqual(query.insertion(count, vocabulary: mysql, options: prefs, followsOpenParen: true).value, "count")
    prefs.parentheses = false
    XCTAssertEqual(query.insertion(count, vocabulary: mysql, options: prefs).value, "count")
    prefs.parentheses = true
    let now = SQLCandidate("NOW", .function, detail: "()")
    XCTAssertEqual(query.insertion(now, vocabulary: mysql, options: prefs), SQLInsertion("now()"))
    for name in ["order", "name with spaces", "a`b", "2nd", "a;\n--"] {
      let value = query.insertion(SQLCandidate(name, .column), vocabulary: mysql, options: prefs)
      XCTAssertEqual(value.value, SQL.ident(name))
    }
  }

  func testPairsAndIndent() throws {
    let text = "🌊" as NSString
    let selection = NSRange(location: 0, length: text.length)
    XCTAssertEqual(SQLPairs.wrap(40, text: text, selection: selection, mode: .code), SQLInsertion("(🌊)", caret: 3))
    XCTAssertNil(SQLPairs.wrap(39, text: text, selection: selection, mode: .line))
    XCTAssertTrue(SQLPairs.skip(41, text: "()", caret: 1))
    XCTAssertFalse(SQLPairs.skip(41, text: "", caret: 0))
    XCTAssertTrue(SQLPairs.empty("``", caret: 1))
    XCTAssertFalse(SQLPairs.empty("(a)", caret: 2))
    let sql = "(')', (b))" as NSString
    var index = SQLTextIndex()
    index.reset(sql, lite: false)
    XCTAssertEqual(SQLPairs.target(in: sql, caret: 1), 0)
    XCTAssertEqual(SQLPairs.match(in: sql, at: 0, lines: &index)?.last?.location, sql.length - 1)
    XCTAssertEqual(SQLPairs.target(in: sql, caret: 3), 2)
    XCTAssertNil(SQLPairs.match(in: sql, at: 2, lines: &index))
    let source = "SELECT 1\r\nSELECT '中文'\n"
    let right = SQLIndent.shift(source, spaces: 2, reverse: false)
    XCTAssertEqual(right, "  SELECT 1\r\n  SELECT '中文'\n")
    XCTAssertEqual(SQLIndent.shift(right, spaces: 2, reverse: true), source)
  }

  func testPairLookupPrefersLeftAndUsesItsOwnSearchWindow() {
    let adjacent = "()()" as NSString
    XCTAssertEqual(SQLPairs.target(in: adjacent, caret: 2), 1)
    XCTAssertEqual(SQLPairs.target(in: adjacent, caret: 3), 2)
    let text = ("(" + String(repeating: " ", count: 8191) + ")") as NSString
    var index = SQLTextIndex()
    index.reset(text, lite: false)
    XCTAssertNil(SQLPairs.match(in: text, at: 0, lines: &index))
    XCTAssertEqual(SQLPairs.match(in: text, at: text.length - 1, lines: &index)?.first?.location, 0)
  }

  func testPairWindowCannotSplitCommentMarkers() {
    for lite in [false, true] {
      for (prefix, suffix, matched) in [("/*", " */", false), ("/**/", "", true), ("--", "\n", false)] {
        let text = (prefix + String(repeating: " ", count: 8191) + "(1)" + suffix) as NSString
        var index = SQLTextIndex()
        index.reset(text, lite: lite)
        let target = text.range(of: "(").location
        XCTAssertEqual(SQLPairs.match(in: text, at: target, lines: &index) != nil, matched)
      }
    }
  }

  func testContinuationUsesOnlyWhitespaceBeforeCaretInCode() {
    func pad(_ value: String, at offset: Int? = nil, lite: Bool = false) -> String? {
      let text = value as NSString
      var lines = SQLTextIndex()
      lines.reset(text, lite: lite)
      return SQLIndent.continuation(text, at: offset ?? text.length, lines: &lines)
    }
    XCTAssertEqual(pad("SELECT '🌊'\r\n\t  FROM 表"), "\t  ")
    XCTAssertEqual(pad("    WHERE x", at: 2), "  ")
    XCTAssertEqual(pad("  'a''b'"), "  ")
    XCTAssertEqual(pad("  /* a */ SELECT"), "  ")
    XCTAssertNil(pad("  SELECT", at: 0))
    XCTAssertNil(pad("SELECT"))
    XCTAssertNil(pad("  SELECT\n"))
    XCTAssertNil(pad("  SELECT 'x\n  y"))
    XCTAssertNil(pad("  `column"))
    XCTAssertNil(pad("  [name", lite: true))
    XCTAssertNil(pad("  -- comment"))
    XCTAssertNil(pad("  /* still\n  inside"))
    XCTAssertNil(pad(#"  SELECT 'a\', 'bc"#))
    XCTAssertNil(pad(#"  SELECT "a\", "bc"#))
    XCTAssertEqual(pad(#"  SELECT 'a\\', 'bc'"#), "  ")
    XCTAssertEqual(pad(#"  SELECT 'a\', 'bc'"#, lite: true), "  ")
  }

  func testIndentationRechecksAmbiguousMySQLQuotesAfterEdits() {
    let first = #"  SELECT 'a\', 'b"#
    let text = NSMutableString(string: first + "\n  cd")
    var lines = SQLTextIndex()
    lines.reset(text, lite: false)
    XCTAssertNil(SQLIndent.continuation(text, at: text.length, lines: &lines))
    let old = (first as NSString).length
    let replacement = "  SELECT 1"
    let length = (replacement as NSString).length
    text.replaceCharacters(in: NSRange(location: 0, length: old), with: replacement)
    lines.update(text, edited: NSRange(location: 0, length: length), delta: length - old)
    XCTAssertEqual(SQLIndent.continuation(text, at: text.length, lines: &lines), "  ")
  }

  func testLegacyCompletionOptionsKeepCustomizedValues() throws {
    var options = EditorOptions()
    options.delay = 750
    options.fuzzy = true
    options.keywordCase = "lower"
    let encoder = JSONEncoder(), decoder = JSONDecoder()
    let old = try encoder.encode(options)
    let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
    XCTAssertNil(keys["autoIndent"])
    XCTAssertNil(keys["tabOnly"])
    let restored = try decoder.decode(EditorOptions.self, from: old)
    XCTAssertEqual(restored, options)
    options.autoIndent = true
    options.tabOnly = true
    XCTAssertEqual(try decoder.decode(EditorOptions.self, from: encoder.encode(options)), options)
  }

  func testTemplateSubstitutionIsLiteralAndNonrecursive() throws {
    let insertion = SQLSnippet.expand("SELECT ${selection} ${cursor}FROM t", selection: "'🌊${cursor}'")
    XCTAssertEqual(insertion.value, "SELECT '🌊${cursor}' FROM t")
    XCTAssertEqual(insertion.caret, "SELECT '🌊${cursor}' ".utf16.count)
    XCTAssertFalse(SQLSnippet(trigger: "two words", body: "SELECT 2").valid)
    XCTAssertFalse(SQLSnippet(trigger: "abc", body: "  ").valid)
    XCTAssertTrue(SQLSnippet.builtIn.allSatisfy(\.valid))
    let query = try XCTUnwrap(context("selall|"))
    let item = try XCTUnwrap(query.choices(vocabulary: mysql, options: EditorOptions(), catalog: [], snippets: SQLSnippet.builtIn).first)
    XCTAssertEqual(item.kind, .snippet)
    let sql = query.insertion(item, vocabulary: mysql, options: EditorOptions())
    XCTAssertEqual(sql.caret, "SELECT *\nFROM ".utf16.count)
    XCTAssertFalse(sql.value.contains("${"))
  }

  func testFoldIsOnlyADisplayRange() throws {
    for (raw, visible) in [
      ("/* note\n body */\nSELECT 2;", "/* note…*/\nSELECT 2;"),
      ("BEGIN\nSELECT 'END';\nEND;", "BEGIN…END;"),
      ("SELECT (\n  123\n);", "SELECT (…);"),
      ("SELECT 1,\n  2,\n  3\nFROM t;", "SELECT 1,…;"),
      ("SELECT (\r\n '🪴'\r\n) AS value;", "SELECT (…) AS value;"),
      ("SELECT CASE\nWHEN 1 THEN 2\nEND;", "SELECT CASE…END;"),
    ] {
      let text = raw as NSString
      let caret = text.range(of: "\n").location + 1
      let fold = try XCTUnwrap(SQLFold.range(text, selection: NSRange(location: caret, length: 0), lite: false))
      XCTAssertEqual(fold.location, text.rangeOfCharacter(from: .newlines).location)
      XCTAssertLessThanOrEqual(NSMaxRange(fold), text.length)
      XCTAssertEqual(text.replacingCharacters(in: fold, with: "…"), visible)
      XCTAssertEqual(text as String, raw)
    }
    XCTAssertNil(SQLFold.range("SELECT 1;", selection: NSRange(location: 2, length: 0), lite: false))
  }

  func testIndexAcrossCRLFJoinSplitAndLexicalChanges() {
    let text = NSMutableString(string: "A\r\nB\nC\rD\nE")
    var incremental = SQLTextIndex()
    incremental.reset(text, lite: false)
    func edit(_ start: Int, _ count: Int, _ replacement: String) {
      text.replaceCharacters(in: NSRange(location: start, length: count), with: replacement)
      incremental.update(text, edited: NSRange(location: start, length: replacement.utf16.count), delta: replacement.utf16.count - count)
      var whole = SQLTextIndex()
      whole.reset(text, lite: false)
      XCTAssertEqual(incremental.starts, whole.starts)
      for i in 0...text.length {
        XCTAssertEqual(incremental.mode(in: text, at: i), whole.mode(in: text, at: i))
      }
    }
    edit(2, 0, "x")
    edit(2, 1, "")
    edit(0, 0, "/* ")
    edit(text.length, 0, " */\n")
    edit(1, 4, "🪼\r\n")
    edit(0, text.length, "")
    edit(0, 0, "'abc\nxyz'\n")
  }

  func testRepairedSuffixMatchesRebuildingAfterMultilineEdits() {
    for lite in [false, true] {
      let text = NSMutableString(string: "SELECT '中文🌊'\r\n--a\n#x\n[x]\u{2028}/* */\u{2029}SELECT 3;\n")
      var index = SQLTextIndex()
      index.reset(text, lite: lite)
      func edit(_ range: NSRange, _ value: String) -> NSRange? {
        _ = index.mode(in: text, at: text.length)
        _ = index.canIndent(in: text, at: text.length)
        text.replaceCharacters(in: range, with: value)
        let size = value.utf16.count
        let dirty = index.update(text, edited: NSRange(location: range.location, length: size),
          delta: size - range.length)
        var fresh = SQLTextIndex()
        fresh.reset(text, lite: lite)
        XCTAssertEqual(index.starts, fresh.starts)
        for offset in 0...text.length {
          XCTAssertEqual(index.mode(in: text, at: offset), fresh.mode(in: text, at: offset))
          XCTAssertEqual(index.canIndent(in: text, at: offset), fresh.canIndent(in: text, at: offset))
        }
        return dirty
      }
      let first = NSRange(location: 0, length: 2)
      XCTAssertEqual(edit(first, "se"), NSRange(location: 0, length: index.starts[1]))
      let throughComment = NSMaxRange(text.range(of: "*/")) + 1
      XCTAssertEqual(edit(first, "/*"), NSRange(location: 0, length: throughComment))
      XCTAssertEqual(edit(first, "SE"), NSRange(location: 0, length: throughComment))
      _ = edit(text.range(of: "--a"), "-- ")
      _ = edit(text.range(of: "[x]"), "'a\\', 'b''\r\nc'")
      _ = edit(text.range(of: "\r\n"), "\n\n")
      _ = edit(NSRange(location: 0, length: text.length), "")
      _ = edit(NSRange(location: 0, length: 0), "SELECT 1\n")

      // NEL breaks a native line but can be inside one SQL token.
      _ = edit(NSRange(location: 0, length: text.length), "xSELECT 1;")
      _ = edit(NSRange(location: 1, length: 0), "\u{85}")
      XCTAssertEqual(index.starts, [0, 2])
      XCTAssertNil(edit(NSRange(location: 9, length: 1), "2"))
      XCTAssertNil(edit(NSRange(location: 0, length: 1), "9"))
      _ = edit(NSRange(location: 1, length: 1), "")
      XCTAssertEqual(index.starts, [0])
      _ = edit(NSRange(location: text.length, length: 0), "\u{85}")
      XCTAssertEqual(index.starts, [0, text.length])
      _ = edit(NSRange(location: text.length - 1, length: 1), "")
    }
  }

  func testRepairStopsAtLongLinesAndKeepsCheckpointBoundaries() {
    let text = NSMutableString(string: String(repeating: " ", count: 4095) + "/a\nSELECT 2\n")
    var index = SQLTextIndex()
    index.reset(text, lite: false)
    XCTAssertEqual(index.mode(in: text, at: text.length), .code)
    _ = index.mode(in: text, at: 4097)
    let range = NSRange(location: 4096, length: 1)
    text.replaceCharacters(in: range, with: "*")
    XCTAssertNil(index.update(text, edited: range, delta: 0))
    XCTAssertEqual(index.mode(in: text, at: text.length), .block)
    XCTAssertEqual(index.mode(in: text, at: 4097), .block)
  }

  func testLargePasteAtEndOnlyColorsViewport() {
    let text = NSMutableString(string: "SELECT 1")
    var index = SQLTextIndex()
    index.reset(text, lite: false)
    let insertion = text.length
    text.append(String(repeating: "\r\nSELECT '🌊';", count: 600))
    let pasted = NSRange(location: insertion, length: text.length - insertion)
    XCTAssertNil(index.update(text, edited: pasted, delta: pasted.length))
    XCTAssertEqual(index.line(at: text.length), 600)
    XCTAssertEqual(index.mode(in: text, at: text.length), .code)
    text.deleteCharacters(in: pasted)
    XCTAssertEqual(index.update(text, edited: NSRange(location: insertion, length: 0), delta: -pasted.length),
      NSRange(location: 0, length: insertion))
  }

  func testReadOnlyDDLCheckpointsWithoutLineIndex() {
    let raw = "CREATE TABLE t (id int,\n" + String(repeating: "/* 注释 */ `a``b` varchar(20) DEFAULT 'a''b',\r\n", count: 1800)
      + "/* long\n" + String(repeating: "中文🪼\n", count: 1200) + "*/\nPRIMARY KEY (id));"
    let text = raw as NSString
    for lite in [true, false] {
      var preview = SQLTextIndex()
      preview.reset(text, lite: lite, indexLines: false)
      XCTAssertEqual(preview.starts, [0])
      for offset in [4095, 4096, 16385, text.length - 100, text.length, 8193, 0] {
        let expected = SQLLex.scan(text, in: .init(location: 0, length: offset), lite: lite)
        XCTAssertEqual(preview.mode(in: text, at: offset), expected)
      }
    }
  }

  func testLongWordCheckpointsFollowEditsAndLineBreaks() {
    let text = NSMutableString(string: "SELECT 1" + String(repeating: "x", count: 18_000))
    var index = SQLTextIndex()
    index.reset(text, lite: false)
    func check(_ start: Int) {
      for offset in [text.length - 1, 4096, 8192, 8800, text.length - 2] {
        XCTAssertEqual(index.mode(in: text, at: offset), .code)
        XCTAssertEqual(index.wordStart(in: text, at: offset), start)
      }
    }
    check(7)
    for (value, start) in [(" ", 11), ("x", 7), ("\n", 11), ("x", 7)] {
      let range = NSRange(location: 10, length: 1)
      text.replaceCharacters(in: range, with: value)
      index.update(text, edited: range, delta: 0)
      check(start)
    }
  }

  func testLocalSuggestionLatency() throws {
    let options = EditorOptions()
    let requests = try ["SELECT date_f|", "show pr|", "SELECT json_|", "SELECT co|"].map {
      try XCTUnwrap(context($0))
    }
    var times = [UInt64]()
    for i in 0..<200 {
      let start = DispatchTime.now().uptimeNanoseconds
      let choices = requests[i % requests.count].choices(
        vocabulary: mysql, options: options, catalog: [])
      times.append(DispatchTime.now().uptimeNanoseconds - start)
      XCTAssertFalse(choices.isEmpty)
    }
    times.sort()
    print("SQL built-in ranking, 200 requests, p50 \(times[99] / 1000) µs, p95 \(times[189] / 1000) µs, max \(times[199] / 1000) µs")
  }

  func testCompletionNearEndOfLargeSQLDocument() throws {
    let source = (String(repeating: "SELECT 'FROM ignored';\n", count: 48000) + "SELECT * fro") as NSString
    var index = SQLTextIndex()
    index.reset(source, lite: false)
    let words = mysql
    var times = [UInt64]()
    for _ in 0..<40 {
      let start = DispatchTime.now().uptimeNanoseconds
      let c = try XCTUnwrap(SQLCompletion(source, caret: source.length, index: &index, vocabulary: words))
      let first = c.choices(vocabulary: words, options: .init(), catalog: []).first
      times.append(DispatchTime.now().uptimeNanoseconds - start)
      XCTAssertEqual(first?.name, "FROM")
      XCTAssertTrue(c.sources.isEmpty)
    }
    print("SQL 1 MiB, parse and rank, first \(times[0] / 1000) µs, p95 \(times.sorted()[37] / 1000) µs")
  }

  func testLongDocumentScrollAndTailEdits() {
    let text = NSMutableString(string: String(repeating: "SELECT '🌊';\n", count: 13000))
    text.append("/* long\ncomment\n")
    var index = SQLTextIndex()
    index.reset(text, lite: false)
    XCTAssertEqual(index.starts.count, 13003)
    XCTAssertEqual(index.mode(in: text, at: text.length), .block)
    XCTAssertEqual(index.mode(in: text, at: 1), .code)
    let offset = text.length
    text.append("*/\nSELECT abc")
    index.update(text, edited: NSRange(location: offset, length: text.length - offset), delta: text.length - offset)
    XCTAssertEqual(index.mode(in: text, at: text.length), .code)
    XCTAssertEqual(SQLCompletion(text, caret: text.length, index: &index, vocabulary: mysql)?.prefix, "abc")
    XCTAssertEqual(index.line(at: text.length), 13003)
    let start = DispatchTime.now().uptimeNanoseconds
    for position in stride(from: 0, to: offset - 32, by: 211) {
      _ = index.mode(in: text, at: position)
      _ = index.line(at: position)
    }
    let scrolled = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<200 {
      text.append("a")
      index.update(text, edited: NSRange(location: text.length - 1, length: 1), delta: 1)
    }
    let end = DispatchTime.now().uptimeNanoseconds
    XCTAssertEqual(index.line(at: text.length), 13003)
    print("SQL 13k lines, indexed viewport queries \((scrolled - start) / 1000) µs, 200 tail updates \((end - scrolled) / 1000) µs")
  }
}
