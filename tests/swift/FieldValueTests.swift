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
    XCTAssertEqual(SQL.literal("a\0b", lite: false), "CONVERT(X'610062' USING utf8mb4)")
    XCTAssertEqual(SQL.literal("a\\'b", lite: true), "'a\\''b'")
    XCTAssertEqual(SQL.literal(SQLiteNumber.real(.infinity), lite: true), "'inf'")
    XCTAssertEqual(SQL.literal(BinaryCell(description: "base64:AA==", textStorage: true), lite: true),
      "CAST(X'00' AS TEXT)")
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

  func testUnicodePreviewPreservesJSONTokensAndOriginal() throws {
    let raw = #"{"message":"\u6210\u529f","detail":{"description":"\u6b63\u5e38"},"\u540d":"\uD83D\ude00","x":1.240e+02,"x":123456789012345678901234567890}"#
    let pretty = try XCTUnwrap(FieldCodec.json(Data(raw.utf8)))
    let decoded = FieldCodec.decodeUnicode(pretty)
    XCTAssertTrue(decoded.contains("\n  \"message\": \"成功\""))
    XCTAssertTrue(decoded.contains("\"description\": \"正常\""))
    XCTAssertTrue(decoded.contains("\"名\": \"😀\""))
    XCTAssertEqual(FieldCodec.json(Data(decoded.utf8), pretty: false),
      #"{"message":"成功","detail":{"description":"正常"},"名":"😀","x":1.240e+02,"x":123456789012345678901234567890}"#)
    XCTAssertEqual(FieldCodec.json(Data(pretty.utf8), pretty: false), raw)
    let hover = CellPreview(raw, name: "payload", zone: .current, prettyJSON: true)
    XCTAssertEqual(hover.body, pretty)
  }

  func testUnicodePreviewDecodesOneLayerAndPreservesUnsafeEscapes() {
    XCTAssertEqual(FieldCodec.decodeUnicode(#"中文 \u65E5\u672c \uD83D\uDE80"#), "中文 日本 🚀")
    XCTAssertEqual(FieldCodec.decodeUnicode(#"\\u6210 \\\u6210"#), #"\\u6210 \\成"#)
    let keep = #"\u0022\u005c\u0000\u000a\u007F\u2028\u202E\u2066\n\t\"\/"#
    XCTAssertEqual(FieldCodec.decodeUnicode(keep), keep)
    for invalid in [#"\uD800"#, #"\uDC00"#, #"\u12"#, #"\u-123"#, #"\u+123"#, #"\uZZZZ"#, "\\"] {
      XCTAssertEqual(FieldCodec.decodeUnicode(invalid), invalid)
    }
    XCTAssertEqual(FieldCodec.decodeUnicode(#"\uD800\u4e2d\udc00\u6587"#), #"\uD800中\udc00文"#)
    XCTAssertEqual(FieldCodec.decodeUnicode(""), "")
  }

  func testTimestampHoverRequiresANameAndPlausibleUnits() throws {
    let hk = try XCTUnwrap(TimeZone(identifier: "Asia/Hong_Kong"))
    let now = Date(timeIntervalSince1970: 1798082100)
    let part = try XCTUnwrap(CellTimestamp("1797997900", column: "part_time", zone: hk, now: now))
    XCTAssertEqual(part.local, "2026-12-23 11:51:40  UTC+08:00")
    XCTAssertEqual(part.utc, "2026-12-23 03:51:40  UTC")
    XCTAssertFalse(part.milliseconds)
    let stamp = try XCTUnwrap(CellTimestamp("1798082100123", column: "create_time", zone: hk, now: now))
    XCTAssertTrue(stamp.milliseconds)
    XCTAssertEqual(stamp.local, "2026-12-24 11:15:00.123  UTC+08:00")
    XCTAssertEqual(stamp.utc, "2026-12-24 03:15:00.123  UTC")
    for name in ["timestamp_ms", "events.created_at", "lastLoginAt", "utime", "eventTimeMs", "时间戳"] {
      XCTAssertNotNil(CellTimestamp("1798082100000", column: name, zone: hk, now: now), name)
    }
    for name in ["id", "time_id", "order_no", "amount", "phone", "timeout", "runtime", "size"] {
      XCTAssertNil(CellTimestamp("1798082100", column: name, zone: hk, now: now), name)
    }
    for invalid in ["0", "0000000000", "+1798082100", " 1798082100", "1798082100.5",
      "1798082100x", "13800138000", "9999999999", "1798082100123456"] {
      XCTAssertNil(CellTimestamp(invalid, column: "created_at", zone: hk, now: now), invalid)
    }
  }

  func testTimestampUsesOffsetAtTheEventAndOmitsDuplicateUTC() throws {
    let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
    let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let now = Date(timeIntervalSince1970: 1710054000)
    let before = CellTimestamp("1710053999", column: "ctime", zone: ny, now: now)
    let after = CellTimestamp("1710054000", column: "ctime", zone: ny, now: now)
    XCTAssertEqual(before?.local, "2024-03-10 01:59:59  UTC-05:00")
    XCTAssertEqual(after?.local, "2024-03-10 03:00:00  UTC-04:00")
    let stamp = try XCTUnwrap(CellTimestamp("1710054000", column: "time", zone: utc, now: now))
    XCTAssertNil(stamp.utc)
    XCTAssertEqual(stamp.local, "2024-03-10 07:00:00  UTC")
    XCTAssertEqual(CellTimestamp.offset(20700), "UTC+05:45")
  }

  func testHoverDistinguishesEmptyNullAndDeferredValues() {
    func preview(_ value: Any, pretty: Bool = true) -> CellPreview {
      CellPreview(value, name: "notes", zone: TimeZone(secondsFromGMT: 0)!, prettyJSON: pretty)
    }
    XCTAssertTrue(preview(NSNull()).placeholder)
    XCTAssertFalse(preview("NULL").placeholder)
    XCTAssertTrue(preview("").placeholder)
    XCTAssertEqual(preview("字").body, "字")
    XCTAssertEqual(preview(SQLiteNumber.integer(0)).body, "0")
    XCTAssertEqual(preview("a\t1\r\nb\0c").body, "a\t1\nb␀c")
    let json = #"{"code":1,"code":2,"txt":"中文"}"#
    XCTAssertTrue(preview(json).body.contains("\n"))
    XCTAssertEqual(preview(json, pretty: false).body, json)
    XCTAssertEqual(preview("[1,]").body, "[1,]")
    let long = preview(String(repeating: "🍎", count: 10_000))
    XCTAssertEqual(long.body.unicodeScalars.count, 2048)
    XCTAssertEqual(long.footnote, L("preview.more"))
    let ref = DeferredCell(row: 7, column: 1, bytes: 1 << 30, kind: .binary)
    XCTAssertEqual(preview(ref).body, ref.description)
    XCTAssertEqual(preview(ref).footnote, L("preview.open"))
    XCTAssertEqual(preview("base64:AP8=").body, "base64:AP8=")
    XCTAssertEqual(preview(BinaryCell(description: "base64:AP8=")).body, "00FF")
    XCTAssertEqual(preview(BinaryCell(description: "base64:QUI=", textStorage: true)).body, "AB")
    XCTAssertTrue(preview(BinaryCell(description: "base64:")).placeholder)
    let large = BinaryCell(description: "base64:" + String(repeating: "AQID", count: 360_000))
    XCTAssertEqual(preview(large).body, String(repeating: "010203", count: 8))
    XCTAssertEqual(preview(large).footnote, L("preview.more"))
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
    let staged = FieldEdit(
      target: "t", column: "x", lite: true, original: .text("t"), keys: [], nullable: true,
      type: .json)
    XCTAssertTrue(staged.fits(.text("{}")))
    XCTAssertNil(staged.statement(.text("{}")))
    XCTAssertFalse(staged.fits(.binary(Data(count: FieldCodec.fileLimit + 1))))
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
    let original = "\u{feff}é 中文\n"
    XCTAssertEqual(FieldValue.encodedText(Data(original.utf8)).readable, original)
    try Data(original.utf8).write(to: utf8, options: .withoutOverwriting)
    XCTAssertEqual(try FieldCodec.load(utf8, asBinary: false), .text(original))
    let large = dir.appendingPathComponent("large")
    let text = String(repeating: "a", count: 5 << 20)
    try Data(text.utf8).write(to: large, options: .withoutOverwriting)
    XCTAssertEqual(try FieldCodec.load(large, asBinary: false), .text(text))
    let change = FieldEdit(target: "t", column: "txt", lite: true, original: .text("a"),
      keys: [("id", .number(.integer(1)))], nullable: false, type: .text, inlineLimit: 131072)
    XCTAssertNotNil(change.statement(.text(text)))
    XCTAssertNil(change.statement(.text(String(repeating: "'", count: 5 << 20))))
    let huge = dir.appendingPathComponent("oversize")
    try Data(repeating: 1, count: FieldCodec.fileLimit + 1).write(
      to: huge, options: .withoutOverwriting)
    XCTAssertThrowsError(try FieldCodec.load(huge, asBinary: true))
  }
}
