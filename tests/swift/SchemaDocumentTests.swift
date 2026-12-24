import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class SchemaDocumentTests: XCTestCase {
  private func column(_ name: String, _ i: Int = 1) -> [Any] {
    [
      name, "0", "", String(i), "BASE TABLE", "c\(i)", "varchar(20)", "NO", "PRI", "", "",
      "<script>1&2</script>", "utf8mb4_bin",
    ]
  }

  private func html(_ source: SchemaDocument) throws -> String {
    var data = Data()
    try source.render(progress: Progress(totalUnitCount: 1)) { data.append($0) }
    return String(decoding: data, as: UTF8.self)
  }

  func testSQLiteCatalogIncludesIndexesReferencesGeneratedColumnsAndViews() throws {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let setup = """
      CREATE TABLE sqliteX(key INTEGER PRIMARY KEY DESC);
      CREATE TABLE parent(k TEXT, n INT, PRIMARY KEY(k,n));
      CREATE TABLE child(id INTEGER PRIMARY KEY, a TEXT DEFAULT 'A&B', b INT,
        g TEXT GENERATED ALWAYS AS (lower(a)) STORED,
        FOREIGN KEY(a,b) REFERENCES parent(k,n) ON UPDATE CASCADE ON DELETE SET NULL);
      CREATE UNIQUE INDEX idx ON child(b,a);
      CREATE INDEX expr ON child(lower(a)) WHERE a IS NOT NULL;
      CREATE VIEW "v<1>" AS SELECT a,b FROM child;
      INSERT INTO child(a,b) VALUES('private data',1);
      """
    XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
    var statement: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, SchemaDocument.sql(lite: true), -1, &statement, nil)
    guard rc == SQLITE_OK else { return XCTFail(String(cString: sqlite3_errmsg(db))) }
    defer { sqlite3_finalize(statement) }
    XCTAssertEqual(sqlite3_stmt_readonly(statement), 1)
    var document = SchemaDocument(database: "main", lite: true)
    var rows = Cells()
    var status = sqlite3_step(statement)
    while status == SQLITE_ROW {
      let row = (0..<sqlite3_column_count(statement)).map { i -> Any in
        guard let value = sqlite3_column_text(statement, i) else { return NSNull() }
        return String(cString: value)
      }
      rows.append(row)
      try document.append([row])
      status = sqlite3_step(statement)
    }
    XCTAssertEqual(status, SQLITE_DONE)
    XCTAssertEqual(document.columnCount, 9)
    XCTAssertEqual(document.count, 17)
    let id = try XCTUnwrap(rows.first { cellText($0[5]) == "id" })
    XCTAssertEqual(cellText(id[7]), "NO")
    let legacy = try XCTUnwrap(rows.first { cellText($0[5]) == "k" })
    XCTAssertEqual(cellText(legacy[7]), "YES")
    let indexes = rows.filter { cellText($0[2]) == "idx" }.map { cellText($0[4]) }
    XCTAssertEqual(indexes, ["b", "a"])
    let text = try html(document)
    for expected in [
      "v&lt;1&gt;", "A&amp;B", "CASCADE", "SET NULL", "PK · 2", "idx", L("schema.expression"),
      L("schema.stored"), L("schema.partial"), "href=\"#t2\"",
    ] {
      XCTAssertTrue(text.contains(expected), expected)
    }
    XCTAssertFalse(text.contains("private data"))
    let descending = try XCTUnwrap(rows.first { cellText($0[5]) == "key" })
    XCTAssertEqual(cellText(descending[7]), "YES")
    XCTAssertTrue(text.contains("sqliteX"))
    XCTAssertFalse(text.contains("href=\"#t4\""))
  }

  func testServerBytesStayInEscapedTextNodesAndIndexOrderIsPreserved() throws {
    var source = SchemaDocument(database: "a </title><img src='x'>", lite: false)
    let name = "table-<img src=q>&\r"
    try source.append([column(name), column(name, 2)])
    try source.append([
      [
        name, "1", "idx<>", "1", "c2", "1", "BTREE", "4", "D", "comment", NSNull(), NSNull(),
        NSNull(),
      ],
      [
        name, "1", "idx<>", "2", "c1", "1", "BTREE", NSNull(), "A", "comment", NSNull(), NSNull(),
        NSNull(),
      ],
      [
        name, "2", "fk", "1", "c2", "other&", "parent", "code", "NO ACTION", "RESTRICT", NSNull(),
        NSNull(), NSNull(),
      ],
      column("é"), column("e\u{301}"),
    ])
    let text = try html(source)
    for expected in [
      "default-src 'none'", "&lt;script&gt;1&amp;2&lt;/script&gt;", "BTREE", "other&amp;",
      "idx&lt;&gt;", "utf8mb4_bin", "&lt;/title&gt;", "href=\"#t2\"", "&#13;",
    ] {
      XCTAssertTrue(text.contains(expected), expected)
    }
    for unsafe in ["<img", "<script", "file://", "src=\"", "href=\"table-"] {
      XCTAssertFalse(text.contains(unsafe), unsafe)
    }
    let down = try XCTUnwrap(text.range(of: ">DESC<"))
    let up = try XCTUnwrap(text.range(of: ">ASC<"))
    XCTAssertLessThan(down.lowerBound, up.lowerBound)
    XCTAssertTrue(SchemaDocument.sql(lite: false).contains("TABLE_SCHEMA = DATABASE()"))
    XCTAssertFalse(SchemaDocument.sql(lite: false).contains(name))
  }

  func testBadRowsSizeLimitAndCancellation() throws {
    let empty = SchemaDocument(database: "a", lite: false)
    XCTAssertThrowsError(try html(empty))
    for invalid in [
      [["only one"] as [Any]], [column("a"), column("a")],
      [column("a"), column("b"), column("a", 2)], [column(String(repeating: "x", count: 24 << 20))],
      Array(repeating: column("x"), count: 100_001),
    ] {
      var document = empty
      XCTAssertThrowsError(try document.append(invalid))
    }
    var wide = empty
    try wide.append((1...1400).map { column("a", $0) })
    let progress = Progress(totalUnitCount: 1)
    var chunks = 0
    XCTAssertThrowsError(
      try wide.render(progress: progress) { _ in
        chunks += 1
        progress.cancel()
      }
    ) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(chunks, 1)
  }
}

extension SchemaDocumentTests {
  func testPartialCatalogReleaseAndStopNeverOverwriteDestination() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    for scenario in ["cancel", "error", "truncated", "missing", "invalid", "release", "success"] {
      let url = root.appendingPathComponent(scenario + ".html")
      try Data("original".utf8).write(to: url)
      var operations = [String]()
      let done = expectation(description: scenario)
      let reader = CatalogReader(
        profile: ["id": "fixture", "revision": 4], database: "app",
        sql: SchemaDocument.sql(lite: false)
      ) { req, callback in
        let op = req.str("op")
        operations.append(op)
        switch op {
        case "start":
          XCTAssertEqual(req.str("database"), "app")
          XCTAssertEqual(req.num("revision"), 4)
          XCTAssertTrue(req.flag("transient"))
          XCTAssertFalse(req.flag("confirmed"))
          callback(.success(["job": "demo"]))
        case "page":
          if req.num("page") == 0 {
            let first: Cells = scenario == "invalid" ? [["missing"]] : [self.column("example")]
            callback(.success(["rows": first, "done": false, "pages": 1, "count": 1]))
          } else {
            callback(
              .success([
                "rows": [self.column("example", 2)], "done": true, "pages": 2,
                "count": scenario == "missing" ? 3 : 2, "truncated": scenario == "truncated",
                "error": scenario == "error" ? "fixture failure" : "",
              ]))
          }
        case "release":
          if scenario == "release" {
            callback(.failure(PierError("release failure")))
          } else {
            callback(.success(true))
          }
        case "cancel": callback(.success(true))
        default: XCTFail(op)
        }
      }
      let task = SchemaExport(
        reader: reader, document: SchemaDocument(database: "app", lite: false),
        output: try AtomicOutput(url))
      task.status = { [weak task] state in
        if case .reading = state, scenario == "cancel" { task?.cancel() }
      }
      task.completion = { result in
        if case .failure(let error) = result {
          XCTAssertNotEqual(scenario, "success", error.localizedDescription)
          XCTAssertEqual(error is CancellationError, scenario == "cancel")
        } else {
          XCTAssertEqual(scenario, "success")
        }
        done.fulfill()
      }
      task.start()
      wait(for: [done], timeout: 4)
      XCTAssertEqual(operations.last, "release")
      XCTAssertEqual(operations.filter { $0 == "release" }.count, 1)
      XCTAssertEqual(operations.contains("cancel"), ["cancel", "invalid"].contains(scenario))
      let saved = try String(contentsOf: url, encoding: .utf8)
      if scenario == "success" {
        XCTAssertTrue(saved.contains("example"))
        XCTAssertTrue(saved.contains("c2"))
      } else {
        XCTAssertEqual(saved, "original")
      }
      let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
      XCTAssertFalse(contents.contains { $0.hasPrefix(".sqlpier-") })
    }
  }
}
