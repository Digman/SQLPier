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
    XCTAssertTrue(plan.sql.contains("`price` = 14.25"))
    XCTAssertTrue(plan.sql.contains("`tenant` = 7"))
    XCTAssertTrue(plan.sql.contains("`id` = 993833"))
    XCTAssertTrue(plan.sql.contains("CAST('original' AS BINARY)"))
    XCTAssertTrue(plan.sql.contains("CAST(`price` AS BINARY) = '12.00'"))
    XCTAssertTrue(plan.sql.contains("WHERE `tenant` = 7 AND `id` = 993833)"))
    XCTAssertFalse(plan.sql.contains("CONVERT(`id`"))
    XCTAssertFalse(plan.sql.contains("CONVERT(`price`"))
    XCTAssertTrue(plan.sql.contains("COUNT(*)"))
    XCTAssertFalse(plan.sql.contains("COMMIT"))
    XCTAssertFalse(plan.sql.contains("OFFSET"))
    row.stage(.init(mode: .text, text: "original"), at: 2)
    row.stage(.init(mode: .text, text: "12.00"), at: 3)
    XCTAssertFalse(row.dirty)
    XCTAssertThrowsError(try row.plan())
  }

  func testMySQLExactNumbersDoNotCoerceUntrustedTextOrLosePrecision() throws {
    let signed = try XCTUnwrap(MySQLNumber("bigint(20)"))
    let unsigned = try XCTUnwrap(MySQLNumber("bigint unsigned"))
    let decimal = try XCTUnwrap(MySQLNumber("DECIMAL(65,30)"))
    let precise = "-" + String(repeating: "9", count: 35) + "." + String(repeating: "8", count: 30)
    XCTAssertEqual(signed.literal(.text(String(Int64.min))), String(Int64.min))
    XCTAssertEqual(unsigned.literal(.text(String(UInt64.max))), String(UInt64.max))
    XCTAssertNil(signed.literal(.text(String(UInt64.max))))
    XCTAssertNil(unsigned.literal(.text("-1")))
    XCTAssertNil(unsigned.literal(.text("18446744073709551616")))
    XCTAssertEqual(decimal.literal(.text(precise)), precise)
    XCTAssertNil(decimal.literal(.text(precise + "7")))
    XCTAssertNil(decimal.literal(.text(String(repeating: "9", count: 36))))
    for type in ["FLOAT", "double", "real", "bit(1)", "int(8) unsigned zerofill", "intx", "varchar(9)"] {
      XCTAssertNil(MySQLNumber(type), type)
    }
    for text in ["", "1.", ".1", "--1", "02", "1.2.3", "-", "1e3", "1\n", "1 OR 1", "1' --", "９", "1\0", "1\\2", "12; SELECT 1"] {
      XCTAssertNil(signed.literal(.text(text)))
      XCTAssertNil(decimal.literal(.text(text)))
      var row = try record()
      row.stage(.init(mode: .text, text: text), at: 3)
      let sql = try row.statement()
      XCTAssertTrue(sql.contains("SET `price` = " + FieldValue.text(text).literal(lite: false) + "\nWHERE"))
      XCTAssertEqual(SQLScript(sql, lite: false).statements.count, 1)
    }
  }

  func testDecimalSpellingSkipsOnlyUnchangedStoredValues() throws {
    let decimal = try XCTUnwrap(MySQLNumber("decimal(18,2)"))
    XCTAssertNil(MySQLNumber("decimal(40,31)"))
    XCTAssertTrue(decimal.sameDecimal(.text("-0.00"), .text("0")))
    XCTAssertFalse(decimal.sameDecimal(.text("10"), .text("1.00")))
    XCTAssertFalse(decimal.sameDecimal(.text("12.01"), .text("12.00")))
    XCTAssertFalse(decimal.sameDecimal(.text("12.001"), .text("12.00")))
    XCTAssertTrue(decimal.sameDecimal(.text("12.000"), .text("12.00")))
    XCTAssertNil(decimal.literal(.text("12.000")))
    for text in ["12.", "12..00", "12e0", "12.00 ", "12.0x0", "012.00", "12.0010"] {
      XCTAssertFalse(decimal.sameDecimal(.text(text), .text("12.00")), text)
    }
    let tiny = try XCTUnwrap(MySQLNumber("DECIMAL(30,30)"))
    XCTAssertEqual(tiny.literal(.text("0.1")), "0.1")
    XCTAssertNil(tiny.literal(.text("1.1")))
    XCTAssertFalse(tiny.sameDecimal(.text("0." + String(repeating: "0", count: 29) + "1"), .text("0")))
    let fields: Cells = [mysql[1], mysql[3]]
    let rows: Cells = [["1", "12.00"], ["2", "11.00"]]
    let writer = RowStatements(target: "t", names: ["id", "price"], keys: [0], lite: false,
      types: ["BIGINT", "DECIMAL(18,2)"])
    let edit = FieldEdit(target: "t", column: "price", lite: false, original: .text("12.00"),
      keys: [("id", .text("1"))], nullable: false, type: .decimal, number: decimal)
    XCTAssertFalse(decimal.sameDecimal(.text("12.1.00"), .text("12.10")))
    for text in ["12", "12.0", "12.000"] {
      var row = try record("12.00")
      row.stage(.init(mode: .text, text: text), at: 3)
      XCTAssertFalse(row.dirty)
      XCTAssertThrowsError(try row.plan())
      XCTAssertNil(edit.statement(.text(text)))
      row.stage(.init(mode: .text, text: text), at: 2)
      XCTAssertTrue(try row.statement().contains("SET `name` = '\(text)'"))
      var batch = try RowMutation(action: .update, target: "t", lite: false, fields: fields,
        keys: [0], row: rows[0], additionalRows: [rows[1]])
      batch.stage(.init(mode: .text, text: text), at: 1)
      let plan = try batch.plan()
      XCTAssertEqual(plan.expected, 1)
      XCTAssertTrue(plan.sql.contains("WHERE (`id` = 2"))
      let pasted = try writer.rectangle(.init(names: [], rows: [[.text(text)], [.text(text)]]),
        positions: [1], records: rows, fields: fields)
      XCTAssertEqual(pasted.sql, plan.sql)
      XCTAssertEqual(pasted.expected, 1)
    }
  }

  func testMySQLKeyAndOldValueBudgetIncludesTheActualPredicate() throws {
    let exact = MySQLNumber("bigint unsigned")
    let key = String(UInt64.max)
    let check = RowMatch(target: "t", lite: false, keyCount: 2, terms: [
      .init("id", .text(key), number: exact), .init("ref", .text("Ab ' ")),
      .init("v", .text("02"), number: exact), .init("memo", .null),
    ])
    XCTAssertEqual(check.keySize, check.key.utf8.count)
    XCTAssertTrue(check.fits(bytes: check.sql.utf8.count))
    XCTAssertFalse(check.fits(bytes: check.sql.utf8.count - 1))
    XCTAssertTrue(check.sql.contains("`id` = " + key))
    XCTAssertTrue(check.sql.contains("CONVERT(`ref` USING utf8mb4)"))
    XCTAssertTrue(check.sql.contains("CONVERT(`v` USING utf8mb4)"))
    XCTAssertTrue(check.sql.contains("`memo` IS NULL"))
    let edit = FieldEdit(target: "t", column: "v", lite: false, original: .text("9"),
      keys: [("id", .text(key))], nullable: false, type: .integer, number: exact, keyNumbers: [exact])
    let sql = try XCTUnwrap(edit.statement(.text("55")))
    XCTAssertTrue(sql.contains("SET `v` = 55\nWHERE `id` = " + key))
    XCTAssertFalse(sql.contains("CONVERT"))
    XCTAssertTrue(sql.contains("COUNT(*)"))
    XCTAssertNil(edit.statement(.null))
  }

  func testMySQLUpdateAndCopyUseTheSameShortGuardWithinBudget() throws {
    let writer = RowStatements(target: "`d`.`items`", names: ["id", "n"], keys: [0], lite: false,
      types: ["INT", "BIGINT UNSIGNED"])
    let rows: [[FieldValue]] = [[.text("2"), .text("9")]]
    let changes: [(Int, RowMutation.Assignment)] = [(1, .literal(.text("98888")))]
    let sql = try writer.update(changes, records: rows)
    XCTAssertEqual(sql, """
      UPDATE `d`.`items`
      SET `n` = 98888
      WHERE (`id` = 2 AND CAST(`id` AS BINARY) = '2' AND CAST(`n` AS BINARY) = '9' AND (SELECT n FROM (SELECT COUNT(*) AS n FROM `d`.`items` WHERE `id` = 2) AS sqlpier_key) = 1);
      """)
    XCTAssertEqual(try writer.update(changes, records: rows, budget: sql.utf8.count), sql)
    XCTAssertThrowsError(try writer.update(changes, records: rows, budget: sql.utf8.count - 1))
    XCTAssertEqual(try writer.copyUpdates(rows, columns: [1]), sql.replacingOccurrences(of: "98888", with: "9"))
    XCTAssertTrue(try writer.delete(rows).contains("CAST(`n` AS BINARY) = '9'"))
    let fallback = RowStatements(target: "t", names: ["id", "n"], keys: [0], lite: false)
    XCTAssertTrue(try fallback.update(changes, records: rows).contains("CONVERT(`id` USING utf8mb4)"))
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
    let shape = TableShape(database: "catalog", table: "orders", lite: true, view: false)
    let source = RowVerification(shape: shape, fields: mysql, keys: [0, 1])
    let target = GridEditing.Destination(row: 1, column: 2, edit: true)
      .anchored(in: numbers, source: source)
    func resolve(_ rows: Cells) -> GridEditing.Destination? {
      target.resolved(in: rows, source: source)
    }
    let reordered = resolve([numbers[1], numbers[0]])
    XCTAssertEqual(reordered?.row, 0)
    XCTAssertEqual(reordered?.edit, true)
    XCTAssertNil(resolve([numbers[1], numbers[1]]))
    XCTAssertNil(resolve([]))
    XCTAssertEqual(resolve([numbers[0]])?.edit, false)
    XCTAssertEqual(resolve([["1", "B"]])?.edit, false)
    XCTAssertEqual(resolve([[SQLiteNumber.integer(1), "b"]])?.edit, false)
    let missing = GridEditing.Destination(row: 2, column: 1, edit: true)
      .anchored(in: numbers, source: source)
    XCTAssertFalse(missing.edit)
  }

  func testDestinationRequiresOriginalSourceFieldsAndKeys() {
    let shape = TableShape(database: "catalog", table: "orders", lite: false, view: false)
    let fields = [mysql[1], mysql[3], mysql[2]]
    let source = RowVerification(shape: shape, fields: fields, keys: [0])
    let rows: Cells = [["1", "2", "one"], ["2", "7", "two"]]
    let next = GridEditing.Destination(row: 1, column: 2, edit: true).anchored(in: rows, source: source)
    let swapped: Cells = [["2", "1", "one"], ["7", "2", "two"]]
    let moved = RowVerification(shape: shape, fields: [fields[1], fields[0], fields[2]], keys: [1])
    XCTAssertNil(next.resolved(in: swapped, source: moved))
    XCTAssertNil(next.resolved(in: rows, source: nil))
    XCTAssertNil(next.resolved(in: rows, source: RowVerification(shape: shape, fields: fields, keys: [1])))
    var renamed = fields
    renamed[2][0] = "region"
    XCTAssertNil(next.resolved(in: rows, source: RowVerification(shape: shape, fields: renamed, keys: [0])))
    XCTAssertEqual(next.resolved(in: rows.reversed(), source: source)?.row, 0)
  }

  func testDeferredTablePageUsesPhysicalOriginAndReleasesAfterLastReader() throws {
    for borrowed in [false, true] {
      let done = expectation(description: "两个物理块")
      var calls = [String]()
      var rows = Cells()
      var snapshot: TablePreview?
      let reader = CatalogReader(profile: ["id": "fixture"], database: "shop", sql: "SELECT * FROM orders",
        borrowing: borrowed ? ("tab", "lease") : nil, typed: true) { frame, reply in
        let op = frame.str("op")
        calls.append(op)
        switch op {
        case "start":
          XCTAssertEqual(frame.strictFlag("confirmed"), false)
          XCTAssertEqual(frame.flag("transient"), !borrowed)
          XCTAssertTrue(frame.flag("tableCells"))
          reply(.success(["job": "preview", "lease": borrowed ? "lease" : ""]))
        case "page":
          let i = frame.num("page")
          XCTAssertTrue(frame.flag("typed"))
          XCTAssertEqual(frame.str("job"), "preview")
          let cell: Object = ["row": 0, "column": 1, "kind": "text", "bytes": 5000000,
            "preview": "片段\(i)", "sourcePage": 99]
          let data: Object = ["done": true, "pages": 2, "page": i, "count": 2,
            "columns": ["id", "body"], "rows": [[String(i), ""]], "inlineLimit": 131072,
            "binaryCells": [], "deferredCells": [cell]]
          reply(.success(data))
        case "release":
          XCTAssertEqual(frame.str("job"), "preview")
          reply(.success(true))
        default: XCTFail(op)
        }
      }
      reader.start { batch, last, error in
        XCTAssertNil(error)
        rows += batch
        guard last else { return }
        let shape = TableShape(database: "shop", table: "orders", lite: false, view: false)
        var request = TablePreviewRequest(shape: shape, revision: 1, refresh: 0, offset: 500, limit: 100)
        request.navigation = TableNavigation(order: "", predicate: nil, backwards: true)
        snapshot = try? request.page(["columns": reader.headers, "rows": rows, "typed": true])
        snapshot?.cache = reader.tableCache
        done.fulfill()
      }
      wait(for: [done], timeout: 3)
      XCTAssertEqual(reader.inlineLimit, 131072)
      XCTAssertEqual(calls, ["start", "page", "page"])
      var source = snapshot?.source
      let ref = try XCTUnwrap(snapshot?.rows[0][1] as? DeferredCell)
      XCTAssertEqual(ref.preview, "片段1")
      XCTAssertEqual(ref.sourcePage, 1)
      snapshot = nil
      XCTAssertEqual(calls.last, "page")
      let chunk = try FieldStream(source: XCTUnwrap(source), ref: ref).data(0..<3) { frame in
        XCTAssertEqual(frame.str("job"), "preview")
        XCTAssertEqual(frame.num("page"), 1)
        XCTAssertEqual(frame.num("row"), 0)
        XCTAssertEqual(frame.num("column"), 1)
        return ["offset": 0, "bytes": ref.bytes, "data": "YWJj"] as Object
      }
      XCTAssertEqual(chunk, Data("abc".utf8))
      source = nil
      XCTAssertEqual(calls, ["start", "page", "page", "release"])
    }
  }

  func testRejectedTablePageNeverHandsOffItsCache() {
    for mode in ["cancel", "error", "origin", "limit", "lost"] {
      let done = expectation(description: mode)
      var calls = [String]()
      let reader = CatalogReader(profile: ["id": "fixture"], database: "shop", sql: "SELECT * FROM orders",
        borrowing: ("tab", "lease"), typed: true) { frame, reply in
        let op = frame.str("op")
        calls.append(op)
        switch op {
        case "start": reply(.success(["job": "preview", "lease": "lease"]))
        case "page":
          let i = frame.num("page")
          let marker: Object = ["row": 0, "column": 0, "kind": "text", "bytes": 5000000]
          var data: Object = ["done": i == 1, "page": i, "pages": i + 1, "columns": ["note"],
            "inlineLimit": 131072, "binaryCells": [], "deferredCells": [marker], "rows": [[""]]]
          if i == 1 {
            if mode == "error" { data["error"] = "read failed" }
            if mode == "origin" { data["page"] = 0 }
            if mode == "limit" { data["inlineLimit"] = "bad" }
            if mode == "lost" { data["sessionLost"] = true }
          }
          reply(.success(data))
        case "cancel", "release": reply(.success(true))
        default: XCTFail(op)
        }
      }
      reader.onFinish = { _ in done.fulfill() }
      reader.start { _, last, error in
        if last {
          XCTAssertNotEqual(mode, "cancel")
          XCTAssertNotNil(error)
          XCTAssertNil(reader.tableCache)
        } else if mode == "cancel" { reader.cancel() }
      }
      wait(for: [done], timeout: 3)
      XCTAssertEqual(calls.filter { $0 == "release" }.count, 1)
      XCTAssertEqual(calls.last, "release")
      XCTAssertEqual(reader.lostLease, mode == "lost")
    }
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
