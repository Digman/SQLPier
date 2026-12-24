import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class StoredObjectTests: XCTestCase {
  private func fixture(_ kind: StoredObject.Kind, name: String = "metric") -> StoredObject {
    StoredObject(kind: kind, database: "analysis", name: name, lite: false)
  }

  func testDesktopDefinitionDecodingDoesNotAssumeColumnOrder() throws {
    for kind in StoredObject.Kind.allCases {
      let object = fixture(kind)
      XCTAssertEqual(object.readSQL, "SHOW CREATE \(kind.rawValue) `analysis`.`metric`")
      let key = kind == .trigger ? "SQL Original Statement" : "Create " + kind.rawValue.capitalized
      let columns = [
        "sql_mode", key, kind.rawValue.capitalized, "time_zone", "character_set_client",
      ]
      let sql = "CREATE DEFINER=`operator`@`localhost` \(kind.rawValue) `metric` x"
      let row = ["ANSI_QUOTES", sql, "metric", "UTC", "utf8mb4"]
      let decoded = try object.source(["columns": columns, "rows": [row]])
      XCTAssertEqual(decoded.text, sql)
      XCTAssertEqual(decoded.attributes.map(\.1), ["ANSI_QUOTES", "UTC", "utf8mb4"])
      XCTAssertThrowsError(
        try object.source(["columns": columns, "rows": [row], "truncated": true]))
      XCTAssertThrowsError(try object.source(["columns": columns, "rows": [row, row]]))
      var bad: [Any] = row
      bad[1] = NSNull()
      XCTAssertThrowsError(try object.source(["columns": columns, "rows": [bad]]))
      bad = row
      bad[2] = "different"
      XCTAssertThrowsError(try object.source(["columns": columns, "rows": [bad]]))
      XCTAssertThrowsError(try object.source(["columns": columns, "rows": [["CREATE"]]]))
      XCTAssertThrowsError(
        try object.source(["columns": columns + [key], "rows": [row + ["duplicate"]]]))
    }
  }

  func testViewAlterAndRenamePreserveDefinitionAndQualification() throws {
    let view = fixture(.view, name: "the`view")
    let body = " AS select 'the`view' AS `the``view`"
    let sql =
      "CREATE ALGORITHM=UNDEFINED DEFINER=`dba`@`%` SQL SECURITY DEFINER VIEW `the``view`" + body
    let alter = try view.draft(from: sql)
    XCTAssertTrue(
      alter.hasSuffix(
        "ALTER ALGORITHM=UNDEFINED DEFINER=`dba`@`%` SQL SECURITY DEFINER VIEW `analysis`.`the``view`"
          + body + ";"))
    XCTAssertEqual(
      try view.draft(from: sql, rename: "new`view"),
      "RENAME TABLE `analysis`.`the``view` TO `analysis`.`new``view`;")
    XCTAssertTrue(
      try fixture(.view).draft(from: "CREATE VIEW \"metric\" AS SELECT 1").hasSuffix(
        "ALTER VIEW `analysis`.`metric` AS SELECT 1;"))
    XCTAssertThrowsError(try view.draft(from: sql, rename: "the`view"))
    XCTAssertThrowsError(try view.draft(from: sql, rename: "\n"))
    XCTAssertThrowsError(try view.draft(from: sql + "; DROP TABLE production;"))
  }

  func testDifferentTargetOrMalformedHeaderNeverBecomesAnAlter() {
    for statement in [
      "CREATE VIEW `other`.`metric` AS SELECT 1",
      "CREATE VIEW `metrics` AS SELECT 1",
      "CREATE TABLE `metric` (x int)",
      "CREATE VIEW `metric`wrong AS SELECT 1",
      "CREATE VIEW `metric`",
      "/* comment */ CREATE VIEW `metric` AS SELECT 1",
      "CREATE DEFINER='CREATE VIEW `metric` AS' VIEW `x` AS SELECT 1",
      "CREATE VIEW `metric`.v AS SELECT 1",
    ] {
      XCTAssertThrowsError(try fixture(.view).draft(from: statement), statement)
    }
    let object = fixture(.view, name: "é")
    XCTAssertThrowsError(try object.draft(from: "CREATE VIEW `e\u{301}` AS SELECT 1"))
    XCTAssertThrowsError(
      try fixture(.procedure).draft(from: "CREATE PROCEDURE metric() SELECT 1", rename: "next"))
    XCTAssertFalse(StoredObject.valid("bad\nname"))
  }

  func testRoutineDelimiterAndRebuildWarnings() throws {
    for kind in [StoredObject.Kind.function, .procedure] {
      let routine = fixture(kind)
      let header = "DEFINER=`metric`@`host` " + kind.rawValue + " "
      let body =
        kind == .procedure
        ? "() BEGIN SELECT '$$' AS marker; SELECT `metric` FROM `t`; END"
        : "(v int) RETURNS INT DETERMINISTIC BEGIN RETURN v+1; END"
      let statement = "CREATE " + header + "`metric`" + body
      let draft = try routine.draft(from: statement)
      XCTAssertTrue(draft.contains("-- DROP " + kind.rawValue + " `analysis`.`metric`;"))
      XCTAssertTrue(draft.contains("CREATE " + header + "`analysis`.`metric`" + body))
      let script = SQLScript(draft, lite: false)
      XCTAssertEqual(script.statements.count, 1)
      let raw = try script.executable(NSRange(location: 0, length: 0), all: true)
      XCTAssertTrue(raw.contains(body))
      XCTAssertFalse(raw.contains("DELIMITER"))
      XCTAssertFalse(raw.components(separatedBy: .newlines).contains { $0.hasPrefix("DROP ") })
      let original = try routine.editorSource(statement)
      XCTAssertTrue(original.contains(statement))
      XCTAssertEqual(SQLScript(original, lite: false).statements.count, 1)
    }
  }

  func testEventAndTriggerRename() throws {
    let event = fixture(.event)
    let original =
      "CREATE DEFINER=`owner`@`%` EVENT `analysis`.`metric` ON SCHEDULE EVERY 1 DAY DISABLE DO SELECT 1"
    let edit = try event.draft(from: original)
    XCTAssertTrue(
      edit.contains(
        "ALTER DEFINER=`owner`@`%` EVENT `analysis`.`metric` ON SCHEDULE EVERY 1 DAY DISABLE DO SELECT 1"
      ))
    let rename = try event.draft(from: original, rename: "new-event")
    XCTAssertTrue(
      rename.contains(
        "ALTER DEFINER=`owner`@`%` EVENT `analysis`.`metric` RENAME TO `analysis`.`new-event`"))
    XCTAssertFalse(rename.contains("ON SCHEDULE"))
    let trigger = fixture(.trigger)
    let body = " BEFORE INSERT ON `metric` FOR EACH ROW BEGIN SET NEW.v = 'metric'; END"
    let replacement = try trigger.draft(
      from: "CREATE DEFINER=`owner`@`%` TRIGGER `metric`" + body, rename: "renamed")
    XCTAssertTrue(replacement.contains(L("object.dualTrigger")))
    XCTAssertTrue(replacement.contains("-- DROP TRIGGER `analysis`.`metric`;"))
    XCTAssertTrue(replacement.contains("TRIGGER `analysis`.`renamed`" + body))
    XCTAssertFalse(replacement.contains("ALTER TRIGGER"))
    let caret = (replacement as NSString).range(of: "SET NEW.v")
    let current = try SQLScript(replacement, lite: false).executable(
      NSRange(location: caret.location, length: 0))
    XCTAssertTrue(current.contains(L("object.dualTrigger")))
    XCTAssertTrue(current.contains("-- DROP TRIGGER `analysis`.`metric`;"))
  }

  func testSQLiteViewAndTriggerUseRealSchemaAndRemainDrafts() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let ddl = """
      CREATE TABLE data(x int);
      CREATE VIEW "v'x" AS SELECT x FROM data;
      CREATE TRIGGER [trg] AFTER INSERT ON data BEGIN UPDATE data SET x = NEW.x+1; END;
      """
    XCTAssertEqual(sqlite3_exec(db, ddl, nil, nil, nil), SQLITE_OK)
    for (kind, name) in [(StoredObject.Kind.view, "v'x"), (.trigger, "trg")] {
      let object = StoredObject(kind: kind, database: "main", name: name, lite: true)
      var q: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(db, object.readSQL, -1, &q, nil), SQLITE_OK)
      defer { sqlite3_finalize(q) }
      guard sqlite3_step(q) == SQLITE_ROW else { return XCTFail("missing object") }
      let columns = (0..<2).map { String(cString: sqlite3_column_name(q, Int32($0))) }
      let values = (0..<2).map { String(cString: sqlite3_column_text(q, Int32($0))) }
      let source = try object.source(["columns": columns, "rows": [values]])
      let draft = try object.draft(from: source.text, rename: "next")
      XCTAssertTrue(draft.contains("-- DROP " + kind.rawValue + " " + object.target))
      XCTAssertEqual(SQLScript(draft, lite: true).statements.count, 1)
      XCTAssertTrue(draft.contains("CREATE " + kind.rawValue + " `main`.`next`"))
      var checked: OpaquePointer?
      XCTAssertEqual(sqlite3_prepare_v2(db, draft, -1, &checked, nil), SQLITE_OK)
      sqlite3_finalize(checked)
    }
  }

  func testDefinitionCannotSilentlyChangeKind() throws {
    let table = TableShape(database: "main", table: "v", lite: true, view: false)
    let view = TableShape(database: "main", table: "v", lite: true, view: true)
    XCTAssertTrue(table.query(4).contains("type='table'"))
    XCTAssertTrue(view.query(4).contains("type='view'"))
    XCTAssertThrowsError(try table.definition(["rows": [["CREATE VIEW v AS SELECT 1"]]]))
    XCTAssertThrowsError(try view.definition(["rows": [["CREATE TABLE v(x INTEGER)"]]]))
    let server = TableShape(database: "shop", table: "v", lite: false, view: false)
    XCTAssertThrowsError(try server.definition(["rows": [["x", "CREATE TABLE x(n INT)"]]]))
    XCTAssertThrowsError(
      try server.definition(["rows": [["v", "CREATE ALGORITHM=UNDEFINED VIEW v AS select 1"]]]))
  }

  func testObjectShortcutsAreContextual() {
    for kind in StoredObject.Kind.allCases {
      XCTAssertEqual(
        Shortcuts.contextCommand("menu.alterTable", kind: kind), kind.rawValue + ".object.alter")
      XCTAssertEqual(
        Shortcuts.contextCommand("menu.renameTable", kind: kind),
        kind.canRename ? kind.rawValue + ".object.rename" : nil)
      XCTAssertNil(Shortcuts.contextCommand("menu.dropTable", kind: kind))
    }
  }
}
