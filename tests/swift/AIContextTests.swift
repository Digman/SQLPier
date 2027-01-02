import Foundation
import XCTest

@testable import SQLPier

final class AIContextTests: XCTestCase {
  func testSelectionInsideLiteralAndCommentNeverExposesSuffix() {
    for lite in [true, false] {
      let source = "SELECT '客户💡secret', 9827 /* account-number */ FROM orders"
      let word = (source as NSString).range(of: "secret")
      XCTAssertEqual(AIContext.masked(source, lite: lite, selection: word), "?")
      let comment = (source as NSString).range(of: "account")
      XCTAssertNil(AIContext.masked(source, lite: lite, selection: comment))
      let partial = NSRange(location: word.location, length: (source as NSString).length - word.location)
      let output = AIContext.masked(source, lite: lite, selection: partial)
      XCTAssertTrue(output?.hasPrefix("?, ?") == true)
      XCTAssertTrue(output?.hasSuffix("FROM orders") == true)
      XCTAssertFalse(output?.contains("account") == true)
    }
  }

  func testOnlyLFEndsCommentsForExport() throws {
    for separator in ["\r", "\u{85}", "\u{2028}", "\u{2029}"] {
      for (lite, start) in [(true, "--"), (false, "-- "), (false, "#")] {
        let sql = "SELECT 1 \(start)note\(separator)privateNote\r\nFROM things"
        let hidden = (sql as NSString).range(of: "privateNote")
        let full = try XCTUnwrap(AIContext.masked(sql, lite: lite))
        XCTAssertFalse(full.contains("privateNote"))
        XCTAssertTrue(full.hasSuffix("FROM things"))
        XCTAssertNil(AIContext.masked(sql, lite: lite, selection: hidden))
      }
    }
  }

  func testMasksCommentsNumbersAndAmbiguousModes() throws {
    XCTAssertEqual(AIContext.masked("SELECT 12\u{85}extra", lite: false), "SELECT ?")
    let sql = """
      /*+ route_to(secret) */ SELECT `order_id`, 'one''two', "redacted", 0xBB, 111.23,
      0b101, X'ABCD' FROM orders -- manager
      WHERE owner = 'name' # tenant123
      """
    let output = try XCTUnwrap(AIContext.masked(sql, lite: false))
    XCTAssertTrue(output.contains("`order_id`"))
    for value in ["secret", "one", "two", "redacted", "BB", "111", "23", "101", "ABCD",
      "manager", "name", "tenant123"] {
      XCTAssertFalse(output.contains(value), value)
    }
    XCTAssertNil(AIContext.masked(#"SELECT 'a\'sensitive'"#, lite: false))
    XCTAssertNil(AIContext.masked("SELECT `unterminated", lite: false))
    XCTAssertEqual(AIContext.masked(#"SELECT "secret", [field] FROM t"#, lite: true), "SELECT ?, [field] FROM t")
    let text = "SELECT 1;\nSELECT id FROM orders WHERE email = 'user';\nDELETE FROM t"
    let caret = NSRange(location: (text as NSString).range(of: "id").location, length: 0)
    let selected = try XCTUnwrap(AIContext.masked(text, lite: false, selection: caret))
    XCTAssertTrue(selected.hasPrefix("SELECT id FROM orders WHERE email = ?"))
    XCTAssertFalse(selected.contains("DELETE"))
  }

  func testSchemaOmitsDefaultsCommentsAndExpressions() throws {
    let shape = TableShape(database: "main", table: "users", lite: false, view: false)
    let sections: [Int: Object] = [
      0: ["columns": ["Field","Type","Collation","Null","Key","Default","Extra","Privileges","Comment"],
        "rows": [["token","enum('secret')","utf8","NO","PRI","secret","","select","secret"]]],
      1: ["columns": ["Key_name","Column_name","Expression"], "rows": [["lookup","token","secret"]]],
      2: ["columns": ["REFERENCED_TABLE_NAME","COLUMN_NAME"], "rows": [["other","token"]]],
      3: ["columns": ["sql"], "rows": [["secret"]]],
    ]
    let schema = AIContext.schema(shape, sections: sections)
    let dialect = SQLDialect(lite: false, serverVersion: "5.5.5-10.11.2-MariaDB-secret")
    let context = AIContext(dialect: dialect, tables: [schema])
    let text = try XCTUnwrap(context.text(context.defaults))
    for value in ["MariaDB", "10.11.2", "enum", "lookup", "token", "other", "PRI", "NO"] {
      XCTAssertTrue(text.contains(value), value)
    }
    XCTAssertFalse(text.contains("secret"))
  }

  func testSQLiteCompletionCacheUsesNotNullRatherThanNullable() throws {
    let shape = TableShape(database: "main", table: "items", lite: true, view: false)
    let source: Object = [
      "columns": ["name", "type", "notnull", "key_type", "dflt_value", "extra"],
      "rows": [
        ["id", "INTEGER", "0", "PRI", NSNull(), ""],
        ["title", "TEXT", "1", "", "private", ""],
        ["note", "TEXT", "0", "", NSNull(), ""],
      ] as Cells,
    ]
    let fields = try XCTUnwrap(AIContext.schema(shape, sections: [0: source])["columns"] as? [Object])
    XCTAssertEqual(fields.count, 3)
    XCTAssertNil(fields[0]["nullable"])
    XCTAssertEqual(fields[1].str("nullable"), "NO")
    XCTAssertEqual(fields[2].str("nullable"), "YES")
  }

  func testExecutionUsesMetricsWithoutRawSQLOrPlanText() throws {
    let json = """
      {"engine":"sqlite","readMicros":50,"firstMicros":4,"rewritten":"secret",
       "plan":{"columns":["id","detail"],"rows":[["1","SCAN t WHERE v = 'secret'"]],"clipped":false},
       "counters":{"steps":25},"stages":[],"interrupted":false}
      """
    let analysis = try JSONDecoder().decode(QueryAnalysis.self, from: Data(json.utf8))
    let report = QueryReport(sql: "SELECT 'secret'", rows: 8, sets: 1, serviceMS: 1,
      totalMS: 2, truncated: false, requested: true, analysis: analysis)
    let context = AIContext(dialect: SQLDialect(lite: true), query: "SELECT ?", report: report)
    let text = try XCTUnwrap(context.text(context.defaults))
    for k in ["SELECT ?", "SCAN", "steps", "firstMicros", "serverMs"] { XCTAssertTrue(text.contains(k)) }
    XCTAssertFalse(text.contains("secret"))
    let metrics = try XCTUnwrap(context.text([.metrics]))
    XCTAssertTrue(metrics.contains("serverMs"))
    XCTAssertFalse(metrics.contains("SCAN") || metrics.contains("planClipped"))
    let plan = try XCTUnwrap(context.text([.plan]))
    XCTAssertTrue(plan.contains("SCAN"))
    XCTAssertFalse(plan.contains("serverMs") || plan.contains("SELECT ?"))
  }

  func testEachContextSectionCanBeRemovedWithoutLeakingDatabaseNames() throws {
    let shape = TableShape(database: "source_secret", table: "orders", lite: false, view: false)
    let schema = AIContext.schema(shape, sections: [
      0: ["columns": ["Field","Type","Null","Key"], "rows": [["item","int","NO","PRI"]]],
      1: ["columns": ["Key_name","Column_name"], "rows": [["by_product","item"]]],
      2: ["columns": ["REFERENCED_TABLE_SCHEMA","REFERENCED_TABLE_NAME","COLUMN_NAME"],
        "rows": [["target_secret","products","item"]]],
    ])
    let context = AIContext(dialect: SQLDialect(lite: false), database: shape.database,
      query: "SELECT ?", tables: [schema])
    XCTAssertEqual(context.available, [.sql, .dialect, .columns, .indexes, .references, .database])
    XCTAssertNil(context.text([]))
    XCTAssertFalse(try XCTUnwrap(context.text(context.defaults)).contains("_secret"))
    let refs = try XCTUnwrap(context.text([.references]))
    XCTAssertTrue(refs.contains("products") && refs.contains("item"))
    for value in ["_secret", "REFERENCED_TABLE_SCHEMA", "by_product", "PRI", "SELECT ?", "MySQL"] {
      XCTAssertFalse(refs.contains(value), value)
    }
    let named = try XCTUnwrap(context.text([.references, .database]))
    XCTAssertTrue(named.contains("target_secret") && named.contains("source_secret"))
    XCTAssertTrue(try XCTUnwrap(context.text([.indexes])).contains("by_product"))
    let columns = try XCTUnwrap(context.text([.columns]))
    XCTAssertTrue(columns.contains("PRI"))
    XCTAssertFalse(columns.contains("by_product") || columns.contains("products"))
    XCTAssertFalse(try XCTUnwrap(context.text([.sql])).contains("orders"))
  }

  func testOnlyRecognizedErrorSummariesAreOffered() throws {
    let issue = try XCTUnwrap(AIContext.Issue("MySqlError { ERROR 1062 (23000): secret }", lite: false))
    let context = AIContext(dialect: SQLDialect(lite: false), query: "INSERT ...", issue: issue)
    XCTAssertEqual(context.available, [.sql, .dialect, .error])
    let error = try XCTUnwrap(context.text([.error]))
    XCTAssertTrue(error.contains("ERROR 1062"))
    XCTAssertFalse(error.contains("secret") || error.contains("INSERT") || error.contains("23000"))
    XCTAssertFalse(try XCTUnwrap(context.text([.sql])).contains("1062"))
    XCTAssertEqual(AIContext.Issue("no such table: secret", lite: true)?.summary, "no such table")
    XCTAssertEqual(AIContext.Issue("near \"secret\": syntax error in SELECT", lite: true)?.summary, "syntax error")
    XCTAssertNil(AIContext.Issue("secret: ERROR 1045 (28000): secret", lite: false))
    XCTAssertNil(AIContext.Issue("query result unknown", lite: true))
  }

  func testPlainAndFencedSQLAreNotJoinedOrRewritten() {
    let raw = "/*+ route(1) */\r\nUPDATE t SET a = '中文';\r\n"
    XCTAssertEqual(AIDraft.blocks(raw), [raw])
    let input = "Notes\n```python\nprint(0)\n```\n  ```MySQL\r\n" + raw
      + "  ```\r\nX\n~~~~sqlite\nSELECT '```';\n~~~~\n"
    let values = AIDraft.blocks(input)
    XCTAssertEqual(values.count, 2)
    XCTAssertEqual(values.first.map { Data($0.utf8) }, Data(raw.utf8))
    XCTAssertEqual(values.last, "SELECT '```';\n")
    for invalid in ["\n", "a\0b", "```sql\nSELECT 1", "~~~python\nDROP TABLE t\n~~~",
      "```sql\nSELECT 1\n```\n~~~sql\nDELETE FROM t", String(repeating: "1", count: SQLDocument.limit + 1)] {
      XCTAssertTrue(AIDraft.blocks(invalid).isEmpty)
    }
  }
}
