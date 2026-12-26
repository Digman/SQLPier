import Foundation
import XCTest

@testable import SQLPier

final class GridTransferTests: XCTestCase {
  func testTSV() throws {
    let row: [FieldValue] = [
      .text(""), .null, .text("\\N"), .text("x\ty"), .text("\r\nline\n2"), .text("\""),
      .text("中英😀"),
    ]
    let copy = GridTransfer(names: ["a", "b", "c", "d", "e", "f", "g"], rows: [row, row])
    let parsed = try SQL.csv(copy.tsv(headers: true), delimiter: 9)
    XCTAssertEqual(parsed.count, 3)
    XCTAssertEqual(parsed.first, copy.names.map(Optional.some))
    XCTAssertEqual(parsed.last, ["", nil, "\\N", "x\ty", "\r\nline\n2", "\"", "中英😀"])
    XCTAssertEqual(try SQL.csv("\u{feff}x,y\r\nz,n\r\n"), [["x", "y"], ["z", "n"]])
    XCTAssertThrowsError(try SQL.csv("a\tb", delimiter: 9, columnLimit: 1))
    XCTAssertThrowsError(try SQL.csv("a\nb", rowLimit: 1))
    XCTAssertThrowsError(try SQL.csv("\"abc\"def\tghi", delimiter: 9))
  }
  func testWideTypedPasteKeepsOriginalBytesAndColumnOrder() throws {
    let columns = ["é", "e\u{301}"] + (0..<1024).map { "v\($0)" }
    let names = Array(columns.reversed())
    let values = names.map { FieldValue.text($0) }
    let copy = GridTransfer(names: names, rows: [values])
    let start = DispatchTime.now().uptimeNanoseconds
    let sql = try copy.insert("t", columns: columns, selected: [], generated: [0], lite: true)
    print("1026 列倒序映射及 INSERT 生成耗时（微秒）", (DispatchTime.now().uptimeNanoseconds - start) / 1000)
    let expected = "INSERT INTO t (" + names.dropLast().map(SQL.ident).joined(separator: ", ") + ") VALUES\n("
      + values.dropLast().map { $0.literal(lite: true) }.joined(separator: ", ") + ");"
    XCTAssertTrue(sql.utf8.elementsEqual(expected.utf8))
  }

  func testTypedPasting() throws {
    let values: [FieldValue] = [
      .number(.integer(Int64.max)), .text("base64:AP8="), .binary(Data([0, 255])), .null,
      .text("generated"),
    ]
    let columns = ["id", "label", "bytes", "nullable", "generated"]
    let transfer = GridTransfer(names: columns, rows: [values])
    let recovered = try JSONDecoder().decode(
      GridTransfer.self, from: JSONEncoder().encode(transfer))
    XCTAssertEqual(recovered.rows, [values])
    let insert = try recovered.insert(
      "t", columns: columns, selected: [1], generated: [4], lite: true)
    XCTAssertEqual(
      insert,
      "INSERT INTO t (`id`, `label`, `bytes`, `nullable`) VALUES\n(9223372036854775807, 'base64:AP8=', X'00FF', NULL);"
    )
    XCTAssertThrowsError(
      try transfer.insert(
        "t", columns: columns, selected: [], generated: IndexSet(columns.indices), lite: false))
    let payload = GridTransfer(names: [], rows: [[.text("'); UPDATE x;--"), .text("")]])
    XCTAssertEqual(
      try payload.insert("t", columns: columns, selected: [1, 2], generated: [4], lite: true),
      "INSERT INTO t (`label`, `bytes`) VALUES\n('''); UPDATE x;--', '');")
    XCTAssertThrowsError(
      try payload.insert("t", columns: columns, selected: [1], generated: [4], lite: true))
    XCTAssertThrowsError(
      try payload.insert(
        "t", columns: ["a", "total", "b"], selected: [0, 1], generated: [1], lite: true))
    let named = GridTransfer(names: ["total", "b"], rows: payload.rows)
    XCTAssertThrowsError(
      try named.insert(
        "t", columns: ["a", "total", "b"], selected: [], generated: [1], lite: false))
    let valid = try payload.insert(
      "t", columns: ["a", "total", "b"], selected: [0, 2], generated: [1], lite: true)
    XCTAssertTrue(valid.hasPrefix("INSERT INTO t (`a`, `b`) VALUES"))
    let complete = [[FieldValue.text("a"), .text("b"), .text("c")]]
    for names in [["a", "b", "c"], ["a", "a", "b"], []] {
      XCTAssertThrowsError(
        try GridTransfer(names: names, rows: complete).insert(
          "t", columns: ["a", "total", "b"], selected: [], generated: [1], lite: true))
    }
    let mapped = try GridTransfer(names: ["b", "a", "total"], rows: complete).insert(
      "t", columns: ["a", "total", "b"], selected: [], generated: [1], lite: true)
    XCTAssertTrue(mapped.hasPrefix("INSERT INTO t (`b`, `a`) VALUES"))
    XCTAssertTrue(mapped.hasSuffix("('a', 'b');"))
    let raw = GridTransfer(names: [], rows: [[.encodedText(Data([255]))]])
    XCTAssertThrowsError(
      try raw.insert("t", columns: columns, selected: [2], generated: [], lite: false))
  }
}
