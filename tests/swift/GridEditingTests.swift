import Foundation
import XCTest

@testable import SQLPier

final class GridEditingTests: XCTestCase {
  private let mysql: Cells = [
    ["tenant", "INT", "NO", "PRI", NSNull(), ""],
    ["id", "BIGINT", "NO", "PRI", NSNull(), ""],
    ["name", "VARCHAR(128)", "YES", "", "default", ""],
    ["price", "DECIMAL(18,2)", "NO", "", "0.00", ""],
    ["memo", "LONGTEXT", "NO", "", NSNull(), ""],
    ["document", "JSON", "YES", "", NSNull(), ""],
    ["attachment", "BLOB", "YES", "", NSNull(), ""],
    ["total", "DECIMAL", "YES", "", NSNull(), "STORED GENERATED"],
  ]

  private func record(_ name: String = "original") throws -> RowMutation {
    try RowMutation(
      action: .update, target: "`catalog`.`orders`", lite: false,
      fields: mysql, keys: [0, 1],
      row: [
        "7", "993833", name, "12.00", "short", "{}", BinaryCell(description: "base64:AP8="),
        "24.00",
      ])
  }

  func testMySQLStagesOneStatementUsingExactOldKeysAndOldValues() throws {
    var row = try record()
    row.stage(.init(mode: .text, text: "O'Neil"), at: 2)
    row.stage(.init(mode: .text, text: "14.25"), at: 3)
    XCTAssertEqual(row.displayValue(at: 3), .text("14.25"))
    let plan = try row.plan()
    XCTAssertEqual(plan.expected, 1)
    XCTAssertTrue(plan.sql.hasPrefix("UPDATE `catalog`.`orders`"))
    XCTAssertTrue(plan.sql.contains("`name` = 'O''Neil'"))
    XCTAssertTrue(plan.sql.contains("`price` = '14.25'"))
    XCTAssertTrue(plan.sql.contains("`tenant` = '7'"))
    XCTAssertTrue(plan.sql.contains("`id` = '993833'"))
    XCTAssertTrue(plan.sql.contains("CAST('original' AS BINARY)"))
    XCTAssertTrue(plan.sql.contains("CAST('12.00' AS BINARY)"))
    XCTAssertTrue(plan.sql.contains("COUNT(*)"))
    XCTAssertFalse(plan.sql.contains("COMMIT"))
    XCTAssertFalse(plan.sql.contains("OFFSET"))
    row.stage(.init(mode: .text, text: "original"), at: 2)
    row.stage(.init(mode: .text, text: "12.00"), at: 3)
    XCTAssertFalse(row.dirty)
    XCTAssertThrowsError(try row.plan())
  }

  func testShortTextStaysInlineAndStructuredOrLongFieldsUseSheet() throws {
    let row = try record()
    XCTAssertFalse(row.needsSheet(2))
    XCTAssertFalse(row.needsSheet(3))
    XCTAssertTrue(row.needsSheet(4))
    XCTAssertTrue(row.needsSheet(5))
    XCTAssertTrue(row.needsSheet(6))
    XCTAssertTrue(try record("one\ntwo").needsSheet(2))
    XCTAssertTrue(try record("{\"id\":7}").needsSheet(2))
    XCTAssertTrue(try record(String(repeating: "表", count: 172)).needsSheet(2))
    XCTAssertFalse(try record("{unfinished").needsSheet(2))
  }

  func testNullEmptyDefaultAndInvalidValuesStayDistinct() throws {
    var row = try record()
    row.stage(.init(mode: .null), at: 2)
    XCTAssertEqual(row.displayValue(at: 2), .null)
    XCTAssertTrue(try row.statement().contains("`name` = NULL"))
    row.stage(.init(mode: .text, text: ""), at: 2)
    XCTAssertEqual(row.displayValue(at: 2), .text(""))
    XCTAssertTrue(try row.statement().contains("`name` = ''"))
    row.stage(.init(mode: .databaseDefault), at: 2)
    XCTAssertNil(row.displayValue(at: 2))
    XCTAssertTrue(try row.statement().contains("`name` = DEFAULT"))
    row.stage(.init(mode: .hex, text: "00 ff"), at: 6)
    XCTAssertEqual(row.inputs[6].mode, .omit)
    row.stage(.init(mode: .emptyBytes), at: 6)
    XCTAssertEqual(row.displayValue(at: 6), .binary(Data()))
    row.stage(.init(mode: .text, text: "{"), at: 5)
    XCTAssertEqual(row.displayValue(at: 5), .text("{"))
    XCTAssertThrowsError(try row.statement())
    row.stage(.init(mode: .text, text: "{}"), at: 5)
    XCTAssertEqual(row.inputs[5].mode, .omit)
    row.stage(.init(mode: .text, text: "123"), at: 7)
    XCTAssertThrowsError(try row.statement())
  }

  func testResumeRequiresTheUniqueTypedCompositeKey() {
    let numbers: Cells = [[SQLiteNumber.integer(1), "A"], [SQLiteNumber.integer(1), "B"]]
    let target = GridEditing.Destination(row: 1, column: 2, edit: true)
      .anchored(in: numbers, keys: [0, 1])
    let reordered = target.resolved(in: [numbers[1], numbers[0]])
    XCTAssertEqual(reordered?.row, 0)
    XCTAssertEqual(reordered?.edit, true)
    XCTAssertNil(target.resolved(in: [numbers[1], numbers[1]]))
    XCTAssertNil(target.resolved(in: []))
    XCTAssertEqual(target.resolved(in: [numbers[0]])?.edit, false)
    XCTAssertEqual(target.resolved(in: [["1", "B"]])?.edit, false)
    XCTAssertEqual(target.resolved(in: [[SQLiteNumber.integer(1), "b"]])?.edit, false)
    let missing = GridEditing.Destination(row: 2, column: 1, edit: true)
      .anchored(in: numbers, keys: [0, 1])
    XCTAssertFalse(missing.edit)
  }

  func testTypedPreviewReleasesOnlyTheReadAndNeverAggregatesPageTags() {
    let done = expectation(description: "two typed pages")
    var calls = [String]()
    let reader = CatalogReader(
      profile: ["id": "demo"], database: "main", sql: "SELECT * FROM orders",
      borrowing: ("original", "same-lease"), typed: true
    ) { frame, reply in
      let op = frame.str("op")
      calls.append(op)
      switch op {
      case "start":
        XCTAssertFalse(frame.flag("confirmed"))
        XCTAssertFalse(frame.flag("transient"))
        XCTAssertEqual(frame.str("lease"), "same-lease")
        reply(.success(["job": "read", "lease": "same-lease"]))
      case "page":
        XCTAssertTrue(frame.flag("typed"))
        XCTAssertNil(frame["take"])
        let i = frame.num("page")
        XCTAssertLessThan(i, 2)
        let marks: [[Int]] = i == 0 ? [[0, 1]] : []
        let data: Object = [
          "done": true, "pages": 2, "columns": ["key", "value"],
          "rows": [[String(i), "base64:AP8="]], "sqliteTypes": [i == 0 ? "ib" : "it"],
          "binaryCells": marks,
        ]
        reply(.success(data))
      case "release":
        XCTAssertEqual(frame.str("job"), "read")
        reply(.success(true))
      default: XCTFail(op)
      }
    }
    var rows: Cells = []
    reader.start { batch, last, error in
      XCTAssertNil(error)
      rows += batch
      if last { done.fulfill() }
    }
    wait(for: [done], timeout: 3)
    XCTAssertEqual(calls, ["start", "page", "page", "release"])
    XCTAssertTrue(reader.hasCellTypes)
    XCTAssertEqual(reader.headers, ["key", "value"])
    XCTAssertEqual(
      rows.map { $0.map(FieldValue.init) },
      [
        [.number(.integer(0)), .binary(Data([0, 255]))],
        [.number(.integer(1)), .text("base64:AP8=")],
      ])
  }
}
