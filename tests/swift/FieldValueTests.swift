import Foundation
import XCTest

@testable import SQLPier

final class FieldValueTests: XCTestCase {
  func testTypedCellsAndNull() {
    let byte = BinaryCell(description: "base64:QUI=")
    XCTAssertEqual(FieldValue(byte), .binary(Data("AB".utf8)))
    XCTAssertEqual(FieldValue(byte.description), .text("base64:QUI="))
    XCTAssertEqual(FieldValue(NSNull()), .null)
    XCTAssertNotEqual(FieldValue(NSNull()), FieldValue("NULL"))
    XCTAssertNotEqual(FieldValue(""), .binary(Data()))
    XCTAssertNotEqual(FieldValue("é"), FieldValue("e\u{301}"))
    XCTAssertEqual(SQL.literal(byte, lite: true), "X'4142'")
    XCTAssertEqual(FieldValue("a\0b").literal(lite: true), "CAST(X'610062' AS TEXT)")
    XCTAssertEqual(FieldValue("a\\'b").literal(lite: false), "CONVERT(X'615C2762' USING utf8mb4)")
  }

  func testTokenPreservingFormat() throws {
    let input =
      #"{"x":"中文,{} [] \" \/ \\","x":1234567890123456789012345678901234,"n":1.240e+02,"arr":[false,{},null,[],{"x":"\u00ff"}]}"#
    let pretty = try XCTUnwrap(FieldCodec.json(Data(input.utf8)))
    XCTAssertTrue(pretty.contains("\n  \"arr\": [\n    false,\n    {},\n    null,"))
    XCTAssertEqual(FieldCodec.json(Data(pretty.utf8), pretty: false), input)
    XCTAssertEqual(FieldCodec.json(Data("0".utf8)), "0")
    XCTAssertNil(FieldCodec.json(Data("[1,]".utf8)))
    XCTAssertNil(FieldCodec.json(Data(#"{"a":xx}"#.utf8)))
    XCTAssertNil(FieldCodec.json(Data([0xff, 0x00])))
    XCTAssertEqual(FieldCodec.timestamp("1640995200000"), FieldCodec.timestamp("1640995200"))
    XCTAssertNil(FieldCodec.timestamp("nan"))
  }

  func testFieldUpdateGuard() {
    let change = FieldEdit(
      target: "`shop`.`orders`", column: "ab`c", lite: false, original: .null,
      keys: [("id", .text("718")), ("ref", .text("a'b"))], nullable: true, type: .text)
    XCTAssertNil(change.statement(.null))
    XCTAssertEqual(
      change.statement(.text("")),
      "UPDATE `shop`.`orders`\nSET `ab``c` = ''\nWHERE `id` = '718' AND CAST(CONVERT(`id` USING utf8mb4) AS BINARY) = CAST('718' AS BINARY) AND `ref` = 'a''b' AND CAST(CONVERT(`ref` USING utf8mb4) AS BINARY) = CAST('a''b' AS BINARY) AND `ab``c` IS NULL AND (SELECT n FROM (SELECT COUNT(*) AS n FROM `shop`.`orders` WHERE `id` = '718' AND CAST(CONVERT(`id` USING utf8mb4) AS BINARY) = CAST('718' AS BINARY) AND `ref` = 'a''b' AND CAST(CONVERT(`ref` USING utf8mb4) AS BINARY) = CAST('a''b' AS BINARY)) AS sqlpier_key) = 1;"
    )
    XCTAssertTrue(change.statement(.text("NULL"))?.contains("= 'NULL'") == true)
    let binary = FieldEdit(
      target: "t", column: "img", lite: true, original: .binary(Data([0, 32, 64, 255])),
      keys: [("id", .text("12"))], nullable: false, type: .binary)
    XCTAssertNil(binary.statement(.null))
    XCTAssertTrue(binary.statement(.binary(Data([0, 4])))?.contains("= X'0004'") == true)
    let invalid = FieldEdit(
      target: "t", column: "x", lite: true, original: .text("t"), keys: [], nullable: true,
      type: .json)
    XCTAssertNil(invalid.statement(.text("{}")))
    let json = FieldEdit(
      target: "t", column: "x", lite: true, original: .text("[]"), keys: [("id", .text("2"))],
      nullable: false, type: .json)
    XCTAssertNil(json.statement(.text("[")))
    XCTAssertNotNil(json.statement(.text("{}")))
  }

  func testHexOffsetsAndFileInput() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("bytes")
    let data = Data(repeating: 0, count: FieldCodec.hexPage) + Data([0x41, 0, 0xff])
    try data.write(to: url, options: .withoutOverwriting)
    XCTAssertEqual(try FieldCodec.load(url, asBinary: true), .binary(data))
    XCTAssertThrowsError(try FieldCodec.load(url, asBinary: false))
    XCTAssertThrowsError(try FieldCodec.load(dir, asBinary: false))
    let dump = FieldCodec.dump(data, page: 1)
    XCTAssertTrue(dump.hasPrefix("00004000  41 00 FF") && dump.hasSuffix("A.."))
    XCTAssertEqual(FieldCodec.dump(data, page: 2), "")
    XCTAssertEqual(FieldCodec.hex(Data([0, 255, 254])), "00FFFE")
    let utf8 = dir.appendingPathComponent("notes")
    let original = "é 中文\n"
    try Data(original.utf8).write(to: utf8, options: .withoutOverwriting)
    XCTAssertEqual(try FieldCodec.load(utf8, asBinary: false), .text(original))
    let huge = dir.appendingPathComponent("oversize")
    try Data(repeating: 1, count: FieldCodec.fileLimit + 1).write(
      to: huge, options: .withoutOverwriting)
    XCTAssertThrowsError(try FieldCodec.load(huge, asBinary: true))
  }
}
