import Foundation
import SQLite3
import XCTest

@testable import SQLPier

final class DelimitedImportTests: XCTestCase {
  var columns: [DelimitedImport.Column] {
    let fields: Cells = [
      ["id", "int", "1", "PRI", NSNull(), ""], ["text", "TEXT", "0", "", NSNull(), ""],
      ["memo", "text", "0", "", NSNull(), ""],
      ["computed", "int", "0", "", NSNull(), "VIRTUAL GENERATED"],
    ]
    return fields.compactMap { .init($0, lite: true) }
  }

  func testEncodingsAndLineOptions() throws {
    let raw = "ignored\r\nid;Memo;text\r\n1;'a;\r\nb';'O''Neil'\r\n2;NULL;''\r\n"
    let variants = [
      Data([0xef, 0xbb, 0xbf]) + Data(raw.utf8),
      Data([0xff, 0xfe]) + raw.data(using: .utf16LittleEndian)!,
      Data([0xfe, 0xff]) + raw.data(using: .utf16BigEndian)!,
    ]
    for bytes in variants {
      let data = try DelimitedImport(
        data: bytes, options: .init(delimiter: .semicolon, skip: 1, quote: 39, nullToken: "NULL"))
      XCTAssertEqual(data.rows, [["1", "a;\r\nb", "O'Neil"], ["2", nil, ""]])
      XCTAssertEqual(data.mapping(to: columns, byName: true), [0, 2, 1])
      XCTAssertEqual(data.mapping(to: columns, byName: false), [0, 1, 2])
    }
    XCTAssertThrowsError(try FileEncoding.auto.decode(Data([0xd6, 0xd0, 0xce, 0xc4])))
    XCTAssertEqual(try FileEncoding.gb.decode(Data([0xd6, 0xd0, 0xce, 0xc4])), "中文")
    XCTAssertEqual(try FileEncoding.big5.decode(Data([0xa4, 0xa4, 0xa4, 0xe5])), "中文")
    XCTAssertThrowsError(try FileEncoding.auto.decode(Data([97, 0, 98, 0])))
    let noHeader = try DelimitedImport(
      data: Data("1|甲|\\N\n2|\"a\"|\\\\N".utf8),
      options: .init(delimiter: .pipe, header: false, quote: nil, nullToken: nil))
    XCTAssertEqual(noHeader.mapping(to: columns, byName: true), [0, 1, 2])
    XCTAssertEqual(noHeader.rows.first, ["1", "甲", "\\N"])
    XCTAssertEqual(noHeader.rows.last, ["2", "\"a\"", "\\\\N"])
  }

  func testAutomaticMappingPreservesDistinctUnicodeNames() throws {
    let composed = "é", decomposed = "e\u{301}"
    let fields: Cells = [composed, decomposed].map { [$0, "TEXT", "0", "", NSNull(), ""] }
    let dest = try DelimitedImport.schema(fields, lite: true).columns
    let input = try DelimitedImport(data: Data("\(decomposed),\(composed)\n1,2".utf8), options: .init())
    XCTAssertEqual(input.mapping(to: dest, byName: true), [1, 0])
    XCTAssertEqual(input.mapping(to: [dest[0]], byName: true), [nil, 0])
    XCTAssertEqual(input.mapping(to: [dest[1], dest[1]], byName: true), [nil, nil])
  }

  func testGeneratedColumnInMiddleAndAmbiguousWidths() throws {
    let fields: Cells = [
      ["id", "int", "1", "PRI", NSNull(), ""],
      ["total", "int", "0", "", NSNull(), "VIRTUAL GENERATED"],
      ["name", "TEXT", "0", "", NSNull(), ""],
    ]
    let (dest, slots) = try DelimitedImport.schema(fields, lite: true)
    XCTAssertEqual(slots, [0, nil, 1])
    XCTAssertEqual(dest.map(\.name), ["id", "name"])
    let full = try DelimitedImport(data: Data("1,42,Alice".utf8), options: .init(header: false))
    let mapped = full.mapping(to: dest, byName: true, slots: slots)
    XCTAssertEqual(mapped, [0, nil, 1])
    let draft = try full.sql(
      table: "t", database: "", lite: true, columns: dest, mapping: mapped, policy: .insert)
    XCTAssertFalse(draft.contains("42"))
    XCTAssertTrue(draft.contains("Alice"))
    let partial = try DelimitedImport(data: Data("1,Alice".utf8), options: .init(header: false))
    XCTAssertEqual(partial.mapping(to: dest, byName: true, slots: slots), [nil, nil])
    XCTAssertEqual(partial.mapping(to: dest, byName: false, slots: slots), [0, 1])
    XCTAssertThrowsError(try DelimitedImport.schema([[]], lite: true))
    XCTAssertEqual(try SQL.csv("a,b", cellLimit: 2), [["a", "b"]])
    XCTAssertThrowsError(try SQL.csv("a,b\nc", cellLimit: 2))
  }

  func testMappingAndLiteralsRoundTrip() throws {
    XCTAssertEqual(columns.count, 3)
    let csv =
      "unused,id,text,memo,computed\nfoo,7,\"quote' ); DROP TABLE t; --\",\\N,42\nbar,8,\"\\N\",中文,43"
    let data = try DelimitedImport(data: Data(csv.utf8), options: .init())
    let mapping = data.mapping(to: columns, byName: true)
    XCTAssertEqual(mapping, [nil, 0, 1, 2, nil])
    let sql = try data.sql(
      table: "t", database: "main", lite: true, columns: columns, mapping: mapping, policy: .insert)
    XCTAssertEqual(SQLScript(sql, lite: true).statements.count, 1)
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let create =
      "CREATE TABLE t(id INTEGER PRIMARY KEY,text TEXT,memo TEXT,computed INT AS (id+1));"
    XCTAssertEqual(sqlite3_exec(db, create + sql, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 2)
    let check =
      "DELETE FROM t WHERE (id=7 AND text='quote'' ); DROP TABLE t; --' AND memo IS NULL) OR (id=8 AND text='\\N' AND memo='中文' AND computed=9)"
    XCTAssertEqual(sqlite3_exec(db, check, nil, nil, nil), SQLITE_OK)
    XCTAssertEqual(sqlite3_changes(db), 2)
    for (lite, method, expected): (Bool, DelimitedImport.Policy, String) in [
      (false, .ignore, "INSERT IGNORE"), (true, .ignore, "INSERT OR IGNORE"),
      (true, .replace, "REPLACE"),
    ] {
      let draft = try data.sql(
        table: "a`b", database: "c.d", lite: lite, columns: columns, mapping: mapping,
        policy: method)
      XCTAssertTrue(draft.hasPrefix(expected + " INTO `c.d`.`a``b` (`id`, `text`, `memo`)"))
      XCTAssertEqual(SQLScript(draft, lite: lite).statements.count, 1)
    }
  }

  func testRejectAmbiguousAndCancelledDrafts() throws {
    for csv in ["", "a,b", "a,b\n1", "a,b\n\"x\"\"y", "a,b\n1,2,3"] {
      XCTAssertThrowsError(try DelimitedImport(data: Data(csv.utf8), options: .init()))
    }
    let input = try DelimitedImport(data: Data("id,id,\n1,2,3".utf8), options: .init())
    XCTAssertEqual(input.mapping(to: columns, byName: true), [0, 0, nil])
    for chosen: [Int?] in [[0, 0, nil], [nil, nil, nil], [0, nil], [0, 1, 5]] {
      XCTAssertThrowsError(try input.matched(chosen, columns: columns))
    }
    let token = Progress(totalUnitCount: 1)
    token.cancel()
    XCTAssertThrowsError(
      try input.sql(
        table: "t", database: "", lite: true, columns: columns, mapping: [0, nil, nil],
        policy: .insert, progress: token)
    ) {
      XCTAssertTrue($0 is CancellationError)
    }
    let raw = try DelimitedImport(data: Data("text\nx\0y".utf8), options: .init(encoding: .utf8))
    let draft = try raw.sql(
      table: "t", database: "main", lite: true, columns: columns, mapping: [1], policy: .insert)
    XCTAssertTrue(draft.contains("CAST(X'780079' AS TEXT)"))
  }
}
