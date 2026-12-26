import XCTest

@testable import SQLPier

final class PierTests: XCTestCase {
  func testFolderOrganization() throws {
    var folders = FavoriteFolders()
    let a = try XCTUnwrap(folders.create("A", under: ""))
    let b = try XCTUnwrap(folders.create("B", under: a))
    XCTAssertNil(folders.create(" b ", under: a))
    XCTAssertTrue(folders.move("profile", into: b))
    XCTAssertFalse(folders.move(a, into: b))
    XCTAssertFalse(folders.move("demo", into: a))
    XCTAssertFalse(folders.move("profile", into: "unknown"))
    XCTAssertEqual(folders.ancestors("profile"), [a, b])
    folders.collapsed.insert(b)
    let restored = try JSONDecoder().decode(
      FavoriteFolders.self, from: JSONEncoder().encode(folders))
    XCTAssertEqual(restored, folders)
    XCTAssertTrue(folders.rename(b, to: "Child"))
    folders.dissolve(a)
    XCTAssertEqual(folders.parent(b), "")
    XCTAssertEqual(folders.parent("profile"), b)
    folders.dissolve(b)
    XCTAssertEqual(folders.parent("profile"), "")
  }
  func testIndexDesignerSQL() throws {
    let shape = TableShape(database: "db", table: "or`ders", lite: false, view: false)
    var index = IndexDraft(
      shape: shape,
      columns: [
        IndexColumn(name: "note", type: "text", prefix: "12"),
        IndexColumn(name: "time", type: "datetime", order: "DESC"),
      ], name: "a`b", kind: .unique)
    XCTAssertEqual(
      try index.sql(), "CREATE UNIQUE INDEX `a``b` ON `db`.`or``ders` (`note`(12), `time` DESC);")
    index.columns[0].prefix = ""
    XCTAssertThrowsError(try index.sql())
    index.columns = [IndexColumn(name: "a", type: "varchar(8)", prefix: "9")]
    XCTAssertThrowsError(try index.sql())
    index.columns = [IndexColumn(name: "n", type: "bigint", prefix: "2")]
    XCTAssertThrowsError(try index.sql())
    index.kind = .fullText
    XCTAssertThrowsError(try index.sql())
    index.columns = [IndexColumn(name: "a", type: "text")]
    XCTAssertTrue(try index.sql().contains("FULLTEXT INDEX"))
    index.columns = (1...10).map { IndexColumn(name: "c\($0)", type: "int") }
    index.kind = .primary
    XCTAssertTrue(try index.sql().contains("`c10`"))
    index.hasPrimary = true
    XCTAssertThrowsError(try index.sql())
    index.shape = TableShape(database: "main", table: "orders", lite: true, view: false)
    XCTAssertThrowsError(try index.sql())
    index.kind = .regular
    index.name = ""
    index.existing = ["idx_orders_c1"]
    XCTAssertTrue(try index.sql().contains("`main`.`idx_orders_c1_2` ON `orders`"))
    index.columns.append(index.columns[0])
    XCTAssertThrowsError(try index.sql())
  }
  func testRelationshipKeys() {
    let map = SchemaMap(
      columns: [
        ["order_items", "country", "text", "PRI"], ["order_items", "id", "int", 2],
        ["items", "item", "int", 0],
      ], foreignKeys: [["items", "item", "order_items", NSNull()]])
    XCTAssertEqual(map.fields["order_items"]?.filter(\.primary).count, 2)
    XCTAssertEqual(map.edges.first?.target, "order_items")
    XCTAssertEqual(map.edges.first?.key, "PK")
    XCTAssertTrue(SchemaMap(columns: [], foreignKeys: []).names.isEmpty)
  }
  func testDDLLiterals() throws {
    XCTAssertThrowsError(try ColumnDraft.literal("a\\b", lite: false))
    XCTAssertThrowsError(try ColumnDraft.literal("\0", lite: true))
    XCTAssertEqual(try ColumnDraft.literal("a\\b", lite: true), "'a\\b'")
    XCTAssertEqual(try ColumnDraft.literal("a'b", lite: false), "'a''b'")
  }
  func testWideTable() throws {
    let fields = (1...512).map { ColumnDraft(name: "n\($0)", type: "VARCHAR(193)") }
    let ddl = try ColumnDraft.create(database: "main", name: "wide", columns: fields, lite: true)
    XCTAssertTrue(ddl.contains("`n512` VARCHAR(193)"))
    XCTAssertTrue(ColumnDraft.validType("DECIMAL(14,4)"))
    for value in [
      "DECIMAL(3,4)", "VARCHAR(0)", "VARCHAR(5) DEFAULT 0", "VARCHAR(128); DROP", "TEXT, name INT",
    ] {
      XCTAssertFalse(ColumnDraft.validType(value))
    }
  }
  func testDesigners() throws {
    let key = ColumnDraft(name: "id", type: "INTEGER", primary: true, automatic: true)
    let text = ColumnDraft(name: "last`Name", type: "TEXT", value: "a'b")
    let ddl = try ColumnDraft.create(database: "main", name: "a", columns: [key, text], lite: true)
    XCTAssertTrue(ddl.contains("INTEGER PRIMARY KEY AUTOINCREMENT"))
    XCTAssertTrue(ddl.contains("`last``Name` TEXT DEFAULT 'a''b'"))
    XCTAssertThrowsError(
      try ColumnDraft.create(database: "main", name: "a", columns: [key, key], lite: true))
    XCTAssertThrowsError(
      try ColumnDraft.create(
        database: "main", name: "a",
        columns: [ColumnDraft(name: "n", type: "TEXT", primary: true, automatic: true)], lite: true)
    )
    XCTAssertTrue(
      TableShape(database: "main", table: "t", lite: true, view: false).search(
        "a%_!", fields: ["x"]
      ).contains("LIKE '%a!%!_!!%' ESCAPE '!'"))
  }
  func testStructure() throws {
    let my = TableShape(database: "d`b", table: "t", lite: false, view: false)
    XCTAssertEqual(my.query(4), "SHOW CREATE TABLE `d``b`.`t`")
    let ddl =
      "CREATE TABLE `t` (\n  `msg` varchar(24) NOT NULL DEFAULT 'x' COMMENT 'a,b',\n  `id` int\n) ENGINE=InnoDB"
    XCTAssertEqual(try my.definition(["rows": [["t", ddl]]]), ddl + ";")
    XCTAssertThrowsError(try my.definition(["rows": [["t", ddl]], "truncated": true]))
    XCTAssertEqual(
      my.columnDefinition("msg", ddl: ddl), "varchar(24) NOT NULL DEFAULT 'x' COMMENT 'a,b'")
    XCTAssertEqual(
      my.rename("foo", to: "a`b"), "ALTER TABLE `d``b`.`t` RENAME COLUMN `foo` TO `a``b`;")
    let lite = TableShape(database: "main", table: "items", lite: true, view: false)
    XCTAssertEqual(
      try lite.definition(["rows": [["CREATE TABLE items(x);"]]]), "CREATE TABLE items(x);")
    XCTAssertEqual(
      try IndexDraft(shape: lite, columns: [IndexColumn(name: "code", type: "TEXT"),
        IndexColumn(name: "id", type: "INTEGER")], name: "idx", kind: .unique).sql(),
      "CREATE UNIQUE INDEX `main`.`idx` ON `items` (`code`, `id`);")
    XCTAssertEqual(lite.dropIndex("idx"), "DROP INDEX `main`.`idx`;")
  }
  func testShortcutNormalization() throws {
    XCTAssertEqual(Chord("X", .command), Chord("x", [.command, .shift]))
    XCTAssertEqual(Chord.function(9, .control).label, "⌃F9")
    XCTAssertFalse(Chord("x", []).valid)
    XCTAssertFalse(Chord("q", .command).valid)
    XCTAssertTrue(Chord("\r", .command).valid)
    let binding = ["run": Chord.function(17, [.option, .control])]
    XCTAssertEqual(
      try JSONDecoder().decode([String: Chord].self, from: JSONEncoder().encode(binding)), binding)
  }
  func testThirdLanguage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    for (locale, native, strings) in [
      ("en", "English", ["a": "A", "b": "{n} rows"]), ("zh-Hans", "简体中文", ["a": "甲"]),
      ("ja", "日本語", ["a": "例"]),
    ] {
      let file = root.appendingPathComponent(locale + ".json")
      try JSONSerialization.data(
        withJSONObject: ["locale": locale, "nativeName": native, "strings": strings] as Object
      ).write(to: file)
    }
    let all = LanguagePack.load(from: root)
    XCTAssertEqual(all.count, 3)
    let base = LanguagePack.choose(["en-US"], from: all)
    let jp = try XCTUnwrap(LanguagePack.choose(["ja-JP"], from: all))
    XCTAssertEqual(jp.nativeName, "日本語")
    XCTAssertEqual(jp.text("a", base: base), "例")
    XCTAssertEqual(jp.text("a", args: ["unused": "1"], base: base), "例")
    XCTAssertEqual(jp.text("b", base: base), "{n} rows")
    XCTAssertEqual(jp.text("missing", base: base), "missing")
    XCTAssertEqual(jp.text("b", args: ["n": "25"], base: base), "25 rows")
    XCTAssertEqual(LanguagePack.choose(["zh-CN"], from: all)?.locale, "zh-Hans")
    XCTAssertEqual(LanguagePack.choose(["xx"], from: all)?.locale, "en")
  }
  func testStatementRanges() {
    let s = "SELECT '🌊;港'; /* ; */ SELECT 2;\n"
    XCTAssertEqual(SQL.current(s, NSRange(location: 3, length: 0)), "SELECT '🌊;港';")
    XCTAssertEqual(
      SQL.current(s, NSRange(location: (s as NSString).length, length: 0)), " /* ; */ SELECT 2;")
    XCTAssertEqual(SQL.current(s, NSRange(location: 0, length: 6)), "SELECT")
    XCTAssertEqual(SQL.format("select 'from there' from t"), "SELECT 'from there'\nFROM t")
  }
  func testValues() throws {
    XCTAssertEqual(SQL.literal("O'Neil", lite: true), "'O''Neil'")
    XCTAssertEqual(SQL.literal(NSNull(), lite: false), "NULL")
    XCTAssertEqual(SQL.ident("test`x"), "`test``x`")
    XCTAssertTrue(SQL.literal("a\\'b", lite: false).hasPrefix("CONVERT(X'"))
    let text = try SQL.export(
      "CSV", ["a", "b"], [["x\n\"y", NSNull()], ["=42", "a,b"]], table: "orders", lite: true)
    let rows = try SQL.csv(text)
    XCTAssertEqual(rows, [["a", "b"], ["x\n\"y", nil], ["'=42", "a,b"]])
    XCTAssertEqual(try SQL.csv("\"\\N\"\n\\N\n\"\""), [["\\N"], [nil], [""]])
    XCTAssertThrowsError(try SQL.export("SQL", ["x"], [["base64:YQ=="]], table: "t", lite: false))
    XCTAssertThrowsError(try SQL.csv("\"broken"))
    XCTAssertTrue(
      try SQL.export("JSON", ["a", "a"], [[NSNull(), ""]], table: "", lite: true).contains("null"))
  }
}
