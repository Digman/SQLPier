import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class RowMutationTests: XCTestCase {
  private let fields: Cells = [
    ["a", "INTEGER", "1", "PRI", NSNull(), ""],
    ["b", "TEXT", "1", "PRI", NSNull(), ""],
    ["label", "TEXT", "0", "", "guest", ""],
    ["bytes", "BLOB", "0", "", NSNull(), ""],
    ["memo", "TEXT", "0", "", NSNull(), ""],
    ["gen", "INT", "0", "", NSNull(), "VIRTUAL GENERATED"],
  ]
  private let original: [Any] = [
    SQLiteNumber.integer(1), "O'Neil", "", BinaryCell(description: "base64:AP8="), NSNull(),
    SQLiteNumber.integer(0),
  ]
  private func model(_ action: RowMutation.Action) throws -> RowMutation {
    try RowMutation(
      action: action, target: "`records`", lite: true, fields: fields, keys: [0, 1],
      row: action == .insert ? nil : original)
  }
  func testReadbackLimitIncludesOtherColumnsAndEncoding() throws {
    XCTAssertEqual(FieldValue.text("中").pageBytes(lite: true), 3)
    XCTAssertEqual(FieldValue.text("a\0").pageBytes(lite: true), 11)
    XCTAssertEqual(FieldValue.number(.real(1e100)).pageBytes(lite: true), 101)
    XCTAssertEqual(FieldValue.number(.real(-1.25e-100)).pageBytes(lite: true), 105)
    XCTAssertEqual(
      FieldValue.number(.real(Double.leastNonzeroMagnitude)).pageBytes(lite: true), 326)
    let plain = FieldValue.binary(Data("ABC".utf8))
    XCTAssertEqual(plain.pageBytes(lite: false), 3)
    XCTAssertEqual(plain.pageBytes(lite: true), 11)
    XCTAssertEqual(FieldValue.binary(Data([255])).pageBytes(lite: false), 11)
    let large = FieldValue.binary(Data(repeating: 0, count: 3 << 20))
    XCTAssertEqual(large.pageBytes(lite: true), (4 << 20) + 7)
    let grid = GridTransfer(names: ["a"], rows: [[large]])
    XCTAssertThrowsError(
      try grid.insert("t", columns: ["a"], selected: [], generated: [], lite: true))
    var row = try model(.update)
    row.inputs[2] = .init(mode: .text, text: String(repeating: "x", count: 4 << 20))
    XCTAssertThrowsError(try row.statement()) { error in
      XCTAssertEqual((error as? RowMutation.Issue)?.key, "row.pageLimit")
    }
    let change = FieldEdit(
      target: "items", column: "img", lite: true, original: .null,
      keys: [("id", .number(.integer(1)))], nullable: true, type: .binary, otherBytes: 19)
    XCTAssertFalse(change.fits(large))
    XCTAssertNil(change.statement(large))
    XCTAssertTrue(change.fitsPage(.text(String(repeating: "t", count: FieldCodec.rowLimit - 19))))
    XCTAssertFalse(change.fitsPage(.text(String(repeating: "t", count: FieldCodec.rowLimit - 18))))
  }

  func testEditingNoteNextToAnUnchangedLargeBlob() throws {
    let originalBlob = FieldValue.binary(Data(count: 3 << 20))
    var source = original
    source[3] = originalBlob.gridValue
    for limit in [Int.max, 128 << 10] {
      var row = try RowMutation(
        action: .update, target: "items", lite: true, fields: fields,
        keys: [0, 1], row: source, inlineLimit: limit)
      row.inputs[2] = .init(mode: .text, text: "new")
      if limit == .max {
        XCTAssertThrowsError(try row.statement())
      } else {
        let sql = try row.statement()
        XCTAssertTrue(sql.contains("`label` = 'new'"))
        XCTAssertFalse(sql.contains("`bytes`"))
        XCTAssertTrue(sql.utf8.count < 1024)
      }
    }
    XCTAssertEqual(originalBlob.pageBytes(lite: true, inlineLimit: 128 << 10), 0)
    XCTAssertEqual(FieldValue.text("中").pageBytes(lite: false, inlineLimit: 3), 0)
    XCTAssertEqual(FieldValue.text("中").pageBytes(lite: false, inlineLimit: 4), 3)
    XCTAssertEqual(FieldValue.number(.integer(100)).pageBytes(lite: true, inlineLimit: 1), 3)
  }

  func testUpdatesOmitUnloadedFieldsButNeverMatchTheirPreview() throws {
    var a = original, b = original
    let ref = DeferredCell(row: 0, column: 3, bytes: 80 << 20, kind: .binary, sourcePage: 2)
    a[3] = ref
    b[0] = SQLiteNumber.integer(2)
    b[3] = NSNull()
    let writer = RowStatements(target: "items", names: fields.map { cellText($0[0]) }, keys: [0, 1], lite: true)
    for extra: Cells in [[], [b]] {
      var row = try RowMutation(action: .update, target: "items", lite: true, fields: fields,
        keys: [0, 1], row: a, inlineLimit: 131072, additionalRows: extra)
      row.stage(.init(mode: .text, text: "new"), at: 2)
      let plan = try row.plan()
      XCTAssertEqual(plan.expected, 1 + extra.count)
      XCTAssertTrue(plan.sql.contains("`label` = '' COLLATE BINARY"))
      XCTAssertTrue(plan.sql.contains("COUNT(*)"))
      XCTAssertFalse(plan.sql.contains("`bytes`"))
      XCTAssertFalse(plan.sql.contains("BLOB"))
      row.inputs[3] = .init(mode: .null)
      XCTAssertThrowsError(try row.plan())
      let block = GridTransfer(names: [], rows: Array(repeating: [.text("change")], count: 1 + extra.count))
      let paste = try writer.rectangle(block, positions: [2], records: [a] + extra, fields: fields, inlineLimit: 131072)
      XCTAssertFalse(paste.sql.contains("`bytes`"))
      XCTAssertThrowsError(try writer.rectangle(block, positions: [3], records: [a] + extra, fields: fields, inlineLimit: 131072))
    }
    XCTAssertThrowsError(try RowMutation(action: .duplicate, target: "items", lite: true,
      fields: fields, keys: [0, 1], row: a, inlineLimit: 131072))
    a[0] = ref
    XCTAssertThrowsError(try RowMutation(action: .update, target: "items", lite: true,
      fields: fields, keys: [0, 1], row: a, inlineLimit: 131072))
  }

  func testSerializedSQLLimitIsCheckedBeforeSending() throws {
    let size = 6 << 20
    let quoted = String(repeating: "\"", count: size)
    XCTAssertThrowsError(try RPC.frame(["op": "start", "sql": quoted]))
    let paths = String(repeating: "/", count: size)
    XCTAssertLessThan(try RPC.frame(["op": "start", "sql": paths]).count, size + 64)
  }

  func testDefaultsAndInvalid() throws {
    var row = try model(.insert)
    XCTAssertEqual(try row.statement(), "INSERT INTO `records` DEFAULT VALUES;")
    XCTAssertFalse(row.dirty)
    XCTAssertEqual(row.modes(at: 5), [.omit])
    row.inputs[5] = .init(mode: .text, text: "7")
    XCTAssertThrowsError(try row.statement())
    row.inputs[5] = .init(mode: .omit)
    row.inputs[0] = .init(mode: .null)
    XCTAssertThrowsError(try row.statement())
    row.inputs[0] = .init(mode: .text, text: "1); DROP TABLE records; --")
    XCTAssertTrue(try row.statement().contains("('1); DROP TABLE records; --')"))
    row.inputs[3] = .init(mode: .hex, text: "F")
    XCTAssertThrowsError(try row.statement())
    row.inputs[3] = .init(mode: .hex, text: "G0")
    XCTAssertThrowsError(try row.statement())
    row.inputs[3] = .init(mode: .hex, text: "")
    XCTAssertTrue(try row.statement().contains("X''"))
    row.inputs[2] = .init(
      mode: .text, text: String(repeating: "x", count: FieldCodec.fileLimit + 1))
    XCTAssertThrowsError(try row.statement())
    XCTAssertThrowsError(try model(.update).statement())
    XCTAssertThrowsError(
      try RowMutation(
        action: .update, target: "t", lite: true, fields: fields, keys: [4], row: original))
    XCTAssertThrowsError(
      try RowMutation(
        action: .update, target: "t", lite: true, fields: fields, keys: [], row: original))
  }

  func testSQLiteRoundTrip() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    func execute(_ sql: String, _ count: Int32, file: StaticString = #filePath, line: UInt = #line)
    {
      let rc = sqlite3_exec(db, sql, nil, nil, nil)
      XCTAssertEqual(rc, SQLITE_OK, String(cString: sqlite3_errmsg(db)), file: file, line: line)
      XCTAssertEqual(sqlite3_changes(db), count, sql, file: file, line: line)
    }
    execute(
      """
      CREATE TABLE records(a INTEGER NOT NULL,b TEXT NOT NULL COLLATE NOCASE,
      label TEXT DEFAULT 'guest', bytes BLOB,memo TEXT, gen INT AS (length(label)),PRIMARY KEY(a,b));
      """, 0)
    var create = try model(.insert)
    create.inputs[0] = .init(mode: .text, text: "1")
    create.inputs[1] = .init(mode: .text, text: "O'Neil")
    create.inputs[2] = .init(mode: .text, text: "")
    create.inputs[3] = .init(mode: .hex, text: "00\n FF")
    create.inputs[4] = .init(mode: .null)
    execute(try create.statement(), 1)
    var copy = try model(.duplicate)
    XCTAssertFalse(copy.dirty)
    let sql = try copy.statement()
    XCTAssertFalse(sql.contains("`a`"))
    XCTAssertFalse(sql.contains("`b`"))
    XCTAssertFalse(sql.contains("`gen`"))
    XCTAssertTrue(sql.contains("'', X'00FF', NULL"))
    copy.inputs[0] = .init(mode: .text, text: "2")
    copy.inputs[1] = .init(mode: .text, text: "O'Neil")
    execute(try copy.statement(), 1)
    var edit = try model(.update)
    edit.inputs[2] = .init(mode: .text, text: "Test")
    edit.inputs[3] = .init(mode: .hex, text: "ff00")
    edit.inputs[4] = .init(mode: .text, text: "")
    execute(try edit.statement(), 1)
    execute(try edit.statement(), 0)
    execute(
      "UPDATE records SET label=label WHERE a=1 AND label='Test' AND typeof(memo)='text' AND memo='' AND bytes=X'FF00' AND gen=4;",
      1)
    execute(
      "UPDATE records SET label=label WHERE a=2 AND label='' AND memo IS NULL AND bytes=X'00FF' AND gen=0;",
      1)
  }

  func testStaleKeyDoesNotAffectDuplicateRows() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let setup = """
      CREATE TABLE records(a INTEGER,b TEXT,label TEXT,bytes BLOB,memo TEXT,gen INTEGER);
      INSERT INTO records VALUES(1,'O''Neil','',X'00FF',NULL,0),(1,'O''Neil','',X'00FF',NULL,0);
      """
    XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
    var draft = try model(.update)
    draft.inputs[2] = .init(mode: .text, text: "altered")
    let statement = try draft.statement()
    XCTAssertEqual(sqlite3_exec(db, statement, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 0)
  }

  func testHexPreservesEncodedText() throws {
    var row = original
    row[3] = BinaryCell(description: "base64:AP8=", textStorage: true)
    var update = try RowMutation(
      action: .update, target: "t", lite: true, fields: fields, keys: [0, 1], row: row)
    update.inputs[3] = .init(mode: .hex, text: "00 FF")
    XCTAssertThrowsError(try update.statement())
    update.inputs[3] = .init(mode: .hex, text: "00 01")
    XCTAssertTrue(try update.statement().contains("CAST(X'0001' AS TEXT)"))
  }
  func testQuickEmptyBytesStoresBlobEvenForEncodedTextAndMixedStorage() throws {
    var first = original
    first[3] = BinaryCell(description: "base64:QQBC", textStorage: true)
    var other = original
    other[0] = SQLiteNumber.integer(2)
    var update = try RowMutation(
      action: .update, target: "t", lite: true, fields: fields,
      keys: [0, 1], row: first, additionalRows: [other])
    update.inputs[3] = .init(mode: .emptyBytes)
    let sql = try update.statement()
    XCTAssertTrue(sql.contains("SET `bytes` = X''"))
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    func run(_ query: String) {
      XCTAssertEqual(
        sqlite3_exec(db, query, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }
    run("CREATE TABLE t(a INTEGER, b TEXT, bytes BLOB, PRIMARY KEY(a,b))")
    run("INSERT INTO t VALUES(1, 'O''Neil', CAST(X'410042' AS TEXT)),(2, 'O''Neil', X'00FF')")
    run(sql)
    XCTAssertEqual(sqlite3_changes(db), 2)
    run("UPDATE t SET bytes=bytes WHERE typeof(bytes)='blob' AND length(bytes)=0")
    XCTAssertEqual(sqlite3_changes(db), 2)
    update.inputs[2] = .init(mode: .emptyBytes)
    XCTAssertThrowsError(try update.statement())
  }

  func testBulkUpdatesUseOneStatementAndRejectStaleRows() throws {
    var second = original
    var third = original
    second[0] = SQLiteNumber.integer(2)
    second[2] = "South"
    second[4] = "keep"
    third[0] = SQLiteNumber.integer(3)
    third[2] = "West"
    third[4] = "keep"
    var model = try RowMutation(
      action: .update, target: "records", lite: true, fields: fields,
      keys: [0, 1], row: original, additionalRows: [second, third])
    XCTAssertTrue(model.batch)
    XCTAssertEqual(model.mixed, [0, 2, 4])
    XCTAssertEqual(model.modes(at: 0), [.omit])
    XCTAssertEqual(model.modes(at: 1), [.omit])
    XCTAssertEqual(model.modes(at: 5), [.omit])
    model.inputs[0] = .init(mode: .text, text: "7")
    XCTAssertThrowsError(try model.plan())
    model.inputs[0] = .init(mode: .omit)
    model.inputs[2] = .init(mode: .text, text: "West")
    model.inputs[4] = .init(mode: .text, text: "keep")
    let (sql, expected) = try model.plan()
    XCTAssertEqual(expected, 2)
    XCTAssertEqual(SQLScript(sql, lite: true).statements.count, 1)
    XCTAssertFalse(sql.contains("`a` = 3"))
    XCTAssertFalse(sql.contains("`bytes`"))
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    func run(_ query: String, _ count: Int32, line: UInt = #line) {
      XCTAssertEqual(
        sqlite3_exec(db, query, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)),
        line: line)
      XCTAssertEqual(sqlite3_changes(db), count, line: line)
    }
    run(
      """
      CREATE TABLE records(a INTEGER,b TEXT COLLATE NOCASE,label TEXT COLLATE NOCASE,bytes BLOB,memo TEXT,gen INTEGER);
      INSERT INTO records VALUES (1,'O''Neil','',X'00FF',NULL,0),(2,'O''Neil','south',X'00FF','keep',0),(3,'O''Neil','West',X'00FF','keep',0);
      """, 3)
    run(sql, 1)
    run(sql, 0)
    run("UPDATE records SET a=a WHERE a=1 AND label='West' AND memo='keep' AND bytes=X'00FF'", 1)
    run("UPDATE records SET a=a WHERE a=2 AND label='south' COLLATE BINARY", 1)
    run(
      "UPDATE records SET label='South' WHERE a=2; INSERT INTO records SELECT * FROM records WHERE a=2",
      1)
    run(sql, 0)
  }

  func testSQLiteBatchPreservesIntegerStorageAndSkipsUnchangedRows() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let schema = """
      CREATE TABLE t(id INTEGER PRIMARY KEY, value);
      CREATE TABLE changed(id INTEGER);
      INSERT INTO t VALUES(1,1),(2,2),(3,NULL);
      CREATE TRIGGER witness AFTER UPDATE ON t BEGIN INSERT INTO changed VALUES(NEW.id); END;
      """
    XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
    let fields: Cells = [
      ["id", "INTEGER", "1", "PRI", NSNull()], ["value", "", "0", "", NSNull()],
    ]
    func draft(second: Any) throws -> RowMutation {
      var model = try RowMutation(
        action: .update, target: "t", lite: true, fields: fields, keys: [0],
        row: [SQLiteNumber.integer(1), SQLiteNumber.integer(1)],
        additionalRows: [[SQLiteNumber.integer(2), second], [SQLiteNumber.integer(3), NSNull()]])
      model.inputs[1] = .init(mode: .text, text: "1")
      return model
    }
    let (query, n) = try draft(second: SQLiteNumber.integer(2)).plan()
    XCTAssertEqual(n, 2)
    XCTAssertTrue(query.contains("SET `value` = 1"))
    XCTAssertEqual(sqlite3_exec(db, query, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 2)
    for check in [
      "DELETE FROM changed WHERE id=1", "DELETE FROM t WHERE value<>1 OR typeof(value)<>'integer'",
    ] {
      XCTAssertEqual(sqlite3_exec(db, check, nil, nil, nil), SQLITE_OK)
      XCTAssertEqual(sqlite3_changes(db), 0)
    }
    XCTAssertThrowsError(try draft(second: "2").plan()) { error in
      XCTAssertEqual((error as? RowMutation.Issue)?.key, "row.mixedStorage")
    }
  }

  func testBulkKeysNullsAndTemplates() throws {
    func edit(_ rows: Cells) throws -> RowMutation {
      try RowMutation(
        action: .update, target: "items", lite: true, fields: fields,
        keys: [0, 1], row: original, additionalRows: rows)
    }
    var second = original
    XCTAssertThrowsError(try edit([second]))
    second[0] = NSNull()
    XCTAssertThrowsError(try edit([second]))
    second[0] = SQLiteNumber.integer(2)
    XCTAssertThrowsError(try edit([Array(second.dropLast())]))
    XCTAssertThrowsError(try edit(Array(repeating: second, count: 100)))
    var model = try edit([second])
    model.inputs[2] = .init(mode: .text, text: "")
    XCTAssertThrowsError(try model.plan())
    model.inputs[2] = .init(mode: .null)
    model.inputs[3] = .init(mode: .hex, text: "BA DD")
    let sql = try model.statement()
    XCTAssertTrue(sql.contains("`label` = NULL"))
    XCTAssertTrue(sql.contains("`bytes` = X'BADD'"))
    let planner = RowStatements(
      target: "items", names: fields.map { cellText($0[0]) }, keys: [0, 1], lite: true)
    let copies = try planner.copyUpdates(model.records, columns: [0, 2, 3])
    XCTAssertEqual(SQLScript(copies, lite: true).statements.count, 2)
    XCTAssertTrue(copies.contains("SET `label` = '',\n    `bytes` = X'00FF'"))
    XCTAssertTrue(copies.contains("`b` = 'O''Neil'"))
    XCTAssertFalse(copies.contains("`memo`"))
    XCTAssertFalse(copies.contains("SET `a`"))
    XCTAssertThrowsError(try planner.copyUpdates(model.records, columns: [0, 1]))
    XCTAssertThrowsError(
      try planner.update([(2, .literal(.text("a")))], records: model.records, budget: 50))
    XCTAssertTrue(try planner.delete(model.records).contains("`memo` IS NULL"))
  }

  func testWideSQLiteGuardsRetainOriginalValuesAndExactBudget() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let names = (0..<1024).map { "f\($0)" }
    let row = Array(repeating: FieldValue.text("a'汉"), count: names.count)
    let plan = RowStatements(target: "t", names: names, keys: [0], lite: true)
    let sql = try plan.delete([row])
    let setup = "CREATE TABLE t (\(names.joined(separator: ",")));" +
      "INSERT INTO t VALUES (\(row.map { $0.literal(lite: true) }.joined(separator: ",")));"
    XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_exec(db, "UPDATE t SET f1023='other';" + sql, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 0)
    XCTAssertEqual(sqlite3_exec(db, "UPDATE t SET f1023='a''汉';" + sql, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 1)
    for keyCount in [1, 64, 65, 128, 129, names.count] {
      for lite in [true, false] {
        let check = RowMatch(target: "t", lite: lite, keyCount: keyCount,
          terms: zip(names, row).map { RowMatch.Term($0.0, $0.1) })
        let bytes = check.sql.utf8.count
        XCTAssertEqual(check.keySize, check.key.utf8.count)
        XCTAssertTrue(check.fits(bytes: bytes))
        XCTAssertFalse(check.fits(bytes: bytes - 1))
      }
    }
  }

  func testClipboardAndExecutedChangesHaveSeparateBudgets() throws {
    let plan = RowStatements(target: "t", names: ["id", "v"], keys: [0], lite: false)
    let rows: [[FieldValue]] = (1...101).map { [.text(String($0)), .text("x")] }
    let draft = try plan.copyUpdates(rows, columns: [0, 1])
    XCTAssertEqual(draft.components(separatedBy: "UPDATE t").count, 102)
    XCTAssertThrowsError(try plan.delete(rows))
    XCTAssertThrowsError(try plan.update([(1, .literal(.text("new")))], records: rows))
    XCTAssertThrowsError(try plan.copyUpdates([[.null, .text("x")]], columns: [1]))
    let large = FieldValue.text(String(repeating: "'", count: 2 << 20))
    XCTAssertThrowsError(try plan.copyUpdates([[.text("a"),large]], columns: [1]))
  }

  func testQuickValuesSeparateNullEmptyAndDefault() throws {
    let meta: Cells = [
      ["id", "INT", "NO", "PRI", NSNull(), "auto_increment"],
      ["value", "VARCHAR(80)", "YES", "", "never inject this here", ""],
      ["at", "DATETIME", "NO", "", "CURRENT_TIMESTAMP", "DEFAULT_GENERATED"],
      ["raw", "BLOB", "YES", "", NSNull(), ""],
      ["gen", "TEXT", "YES", "", NSNull(), "STORED GENERATED"],
      ["n", "INT", "NO", "", NSNull(), ""],
    ]
    let row: [Any] = [
      "1", "x", "2026-01-01", BinaryCell(description: "base64:QQ=="), "derive", "1",
    ]
    func edit(_ more: Cells = []) throws -> RowMutation {
      try RowMutation(
        action: .update, target: "`sample`", lite: false, fields: meta, keys: [0], row: row,
        additionalRows: more)
    }
    let choices = meta.indices.map {
      RowMutation.quickModes(meta[$0], primary: $0 == 0, lite: false)
    }
    XCTAssertEqual(
      choices,
      [
        [], [.null, .text, .databaseDefault], [.databaseDefault],
        [.null, .emptyBytes, .databaseDefault], [], [],
      ])
    var item = try edit()
    for i in [0, 4, 5] {
      item.inputs[i] = .init(mode: .databaseDefault)
      XCTAssertThrowsError(try item.plan())
      item.inputs[i] = .init(mode: .omit)
    }
    item.inputs[1] = .init(mode: .null)
    XCTAssertTrue(try item.statement().contains("SET `value` = NULL"))
    item.inputs[1] = .init(mode: .text)
    XCTAssertTrue(try item.statement().contains("SET `value` = ''"))
    item.inputs[1] = .init(mode: .text, text: "DEFAULT")
    XCTAssertTrue(try item.statement().contains("SET `value` = 'DEFAULT'"))
    item.inputs[1] = .init(mode: .databaseDefault)
    let sql = try item.statement()
    XCTAssertTrue(sql.contains("SET `value` = DEFAULT"))
    XCTAssertFalse(sql.contains("never inject"))
    XCTAssertTrue(sql.contains("WHERE") && sql.contains("`id`") && sql.contains("'x'"))
    var other = row
    other[0] = "2"
    other[1] = "y"
    var batch = try edit([other])
    batch.inputs[1] = .init(mode: .databaseDefault)
    batch.inputs[2] = .init(mode: .databaseDefault)
    batch.inputs[3] = .init(mode: .emptyBytes)
    let result = try batch.plan()
    XCTAssertEqual(result.expected, 2)
    XCTAssertTrue(result.sql.contains("`value` = DEFAULT") && result.sql.contains("`at` = DEFAULT"))
    XCTAssertTrue(result.sql.contains(" OR ") && result.sql.contains("`raw` = X''"))
    XCTAssertFalse(result.sql.contains("CURRENT_TIMESTAMP"))
    XCTAssertEqual(SQLScript(result.sql, lite: false).statements.count, 1)
    var sqlite = try model(.update)
    XCTAssertFalse(sqlite.modes(at: 2).contains(.databaseDefault))
    sqlite.inputs[2] = .init(mode: .databaseDefault)
    XCTAssertThrowsError(try sqlite.plan())
    XCTAssertEqual(RowMutation.quickModes(fields[2], primary: false, lite: true), [.null, .text])
    XCTAssertTrue(RowMutation.quickModes([], primary: false, lite: false).isEmpty)
  }

  func testMySQLDefaultsAndJSON() throws {
    let fields: Cells = [
      ["id", "INT", "NO", "PRI", NSNull(), "auto_increment"],
      ["`name", "TEXT", "YES", "", NSNull(), ""], ["payload", "JSON", "YES", "", NSNull(), ""],
      ["v", "DATETIME", "NO", "", "CURRENT_TIMESTAMP", "DEFAULT_GENERATED"],
    ]
    var row = try RowMutation(
      action: .insert, target: "`t`", lite: false, fields: fields, keys: [0], row: nil)
    XCTAssertTrue(row.columns[0].automatic)
    XCTAssertFalse(row.columns[3].rule.generated)
    XCTAssertEqual(try row.statement(), "INSERT INTO `t` () VALUES ();")
    row.inputs[1] = .init(mode: .text, text: "\\'admin")
    row.inputs[2] = .init(mode: .text, text: "{")
    XCTAssertThrowsError(try row.statement())
    row.inputs[2] = .init(mode: .text, text: "{}")
    let sql = try row.statement()
    XCTAssertTrue(sql.contains("```name`"))
    XCTAssertTrue(sql.contains("CONVERT(X'5C2761646D696E' USING utf8mb4)"))
    XCTAssertTrue(sql.contains("'{}'"))
  }
}
