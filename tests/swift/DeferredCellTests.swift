import Foundation
import XCTest

@testable import SQLPier

final class DeferredCellTests: XCTestCase {
  let source = ResultPage(job: "demo-results", set: 3, page: 7)
  let ref: Object = ["row": 0, "column": 1, "bytes": 131_072, "kind": "text"]
  var batch: Object {
    [
      "rows": [["3", "", "", NSNull()]], "columns": ["id", "payload", "empty", "nullable"],
      "binaryCells": [], "sqliteTypes": ["ittn"], "deferredCells": [ref],
    ]
  }

  func testTypedRowsRejectMalformedMarkers() throws {
    let typed = TypedRows(batch, lite: true)
    XCTAssertTrue(typed.reliable && typed.validWidth)
    let row = try XCTUnwrap(typed.rows.first)
    let field = try XCTUnwrap(row[1] as? DeferredCell)
    XCTAssertEqual(field.bytes, 131_072)
    XCTAssertEqual(field.kind, .text)
    XCTAssertEqual(row[2] as? String, "")
    XCTAssertTrue(row[3] is NSNull)
    XCTAssertThrowsError(try ComparedValue(field))
    XCTAssertThrowsError(try SQL.export("CSV", batch.columns, [row], table: "t", lite: true))
    func reject(_ updates: Object, line: UInt = #line) {
      let page = TypedRows(batch.merging(updates) { _, v in v }, lite: true)
      XCTAssertFalse(page.reliable || page.validWidth, line: line)
      XCTAssertTrue(page.rows.isEmpty, line: line)
    }
    for (key, raw): (String, Any) in [
      ("bytes", -1), ("bytes", 0), ("bytes", (512 << 20) + 1), ("column", false),
      ("row", true), ("row", 1), ("column", -1), ("column", 0), ("column", 3), ("column", 4),
      ("kind", "binary"), ("kind", "invalid"), ("column", 1.5), ("bytes", "42"),
    ] {
      reject(["deferredCells": [ref.merging([key: raw]) { _, v in v }]])
    }
    for invalid: Object in [
      ["preview": String(repeating: "中", count: 43)], ["preview": "a\0b"],
      ["preview": "x", "kind": "encodedText"], ["preview": "ab", "bytes": 1],
    ] {
      reject(["deferredCells": [ref.merging(invalid) { _, v in v }]])
    }
    reject(["deferredCells": [ref, ref]])
    reject(["deferredCells": []])
    reject(["deferredCells": NSNull()])
    reject(["binaryCells": [[0, 1]]])
    reject(["binaryCells": false])
    reject(["sqliteTypes": ["ibtn"]])
    reject(["rows": [["3", "text", "", NSNull()]]])
    XCTAssertTrue(TypedRows(batch, lite: false).reliable)
  }

  private func make(_ bytes: Data, kind: DeferredCell.Kind = .text) -> FieldStream {
    FieldStream(source: source, ref: .init(row: 3, column: 1, bytes: bytes.count, kind: kind))
  }
  private func reply(_ bytes: Data, _ request: Object) -> Object {
    XCTAssertEqual(request.str("op"), "cell")
    XCTAssertEqual(request.str("job"), source.job)
    XCTAssertEqual(request.num("set"), source.set)
    XCTAssertEqual(request.num("page"), source.page)
    XCTAssertEqual(request.num("row"), 3)
    XCTAssertEqual(request.num("column"), 1)
    XCTAssertTrue((1...262_144).contains(request.num("length")))
    let from = request.num("offset")
    let to = from + request.num("length")
    return ["offset": from, "bytes": bytes.count, "data": bytes[from..<to].base64EncodedString()]
  }

  func testUTF8PreviewDoesNotSplitScalars() throws {
    let input = String(repeating: "中🍂á", count: 70_003) + "终"
    let sample = Data(input.utf8)
    let stream = make(sample)
    let count = (sample.count + FieldStream.textPage - 1) / FieldStream.textPage
    var concatenated = ""
    for i in 0..<count {
      concatenated += try stream.preview(page: i, hex: false) { self.reply(sample, $0) }
    }
    XCTAssertEqual(Data(concatenated.utf8), sample)
    XCTAssertThrowsError(
      try stream.preview(page: count, hex: false) { _ in
        XCTFail()
        return [:]
      })
    let value = try stream.value { self.reply(sample, $0) }
    XCTAssertEqual(value as? String, input)
    let hex = try stream.preview(page: 1, hex: true) { self.reply(sample, $0) }
    XCTAssertEqual(hex, FieldCodec.dump(sample, page: 1))
    XCTAssertTrue(hex.hasPrefix("00004000"))
  }

  func testTextRetainsLeadingScalarAcrossPreviewPagesAndExport() throws {
    let marker = "\u{feff}"
    let text = marker + String(repeating: "x", count: FieldStream.textPage - 3) + marker + "末尾"
    let bytes = Data(text.utf8)
    let stream = make(bytes)
    let first = try stream.preview(page: 0, hex: false) { self.reply(bytes, $0) }
    let second = try stream.preview(page: 1, hex: false) { self.reply(bytes, $0) }
    XCTAssertEqual(Data((first + second).utf8), bytes)
    let full = try stream.value { self.reply(bytes, $0) }
    XCTAssertEqual(FieldValue(full).data, bytes)
    XCTAssertEqual(try SQL.export("CSV", ["data"], [[full]], table: "t", lite: true),
      "\"data\"\r\n\"" + text + "\"")
  }

  func testReadBudgetAndTypeAfterSorting() throws {
    let raw = Data(repeating: 0xff, count: 271_112) + Data([0, 65, 66])
    for kind in [DeferredCell.Kind.encodedText, .binary] {
      let field = make(raw, kind: kind).ref
      var budget = 1
      let rows: Cells = [["7", "short"], ["3", field]]
      XCTAssertThrowsError(
        try source.resolve(rows, remaining: &budget, overflow: "limit") { _ in
          XCTFail("No call when over budget")
          return [:]
        })
      budget = 1 << 20
      let values = try source.resolve(rows, remaining: &budget, overflow: "limit") {
        self.reply(raw, $0)
      }
      XCTAssertEqual(values[0][1] as? String, "short")
      XCTAssertEqual(FieldValue(values[1][1]), kind == .binary ? .binary(raw) : .encodedText(raw))
      XCTAssertEqual(budget, (1 << 20) - field.inlineBytes - 7 - 4 * 24)
      let filtered = try source.resolve(rows, columns: [0], remaining: &budget, overflow: "limit") {
        _ in
        XCTFail("Unselected columns stay on disk")
        return [:]
      }
      XCTAssertEqual(filtered[1][1] as? DeferredCell, field)
    }
    XCTAssertThrowsError(try make(raw).value { self.reply(raw, $0) })
  }

  func testNulTextUsesOriginalDatabaseDialect() throws {
    let raw = Data([65, 0, 66])
    var page = batch
    page["deferredCells"] = [ref.merging(["kind": "encodedText", "bytes": 3]) { _, v in v }]
    for lite in [false, true] {
      var remaining = 1024
      let values = try source.resolve(
        TypedRows(page, lite: lite).rows, remaining: &remaining, overflow: "over"
      ) {
        XCTAssertEqual($0.num("row"), 0)
        return ["offset": 0, "bytes": 3, "data": raw.base64EncodedString()]
      }
      let value = FieldValue(values[0][1])
      XCTAssertEqual(value, lite ? .encodedText(raw) : .binary(raw))
      let sql = try SQL.export("SQL", page.columns, values, table: "t", lite: lite, typed: true)
      XCTAssertTrue(sql.contains("X'410042'"))
      XCTAssertEqual(sql.contains(" AS TEXT)"), lite)
    }
  }

  func testBadOffsetsLengthsAndChunks() throws {
    let raw = Data([1, 2, 3, 4])
    let stream = make(raw)
    for (key, value): (String, Any) in [
      ("offset", 1), ("offset", false), ("offset", NSNull()), ("bytes", 3),
      ("data", ""), ("data", "AA=="), ("data", "**"), ("data", NSNull()),
    ] {
      XCTAssertThrowsError(
        try stream.value {
          self.reply(raw, $0).merging([key: value]) { _, new in new }
        })
    }
    XCTAssertThrowsError(
      try stream.data(-1..<3) { _ in
        XCTFail()
        return [:]
      })
    XCTAssertThrowsError(
      try stream.data(0..<5) { _ in
        XCTFail()
        return [:]
      })
  }

  func testCancellationInterruptsOnlyTheWaitingClient() throws {
    let progress = Progress(totalUnitCount: 1)
    XCTAssertThrowsError(try RPC.readResult(["op": "start"], progress: progress))
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = ["8"]
    process.standardOutput = output
    let start = Date()
    try process.run()
    defer {
      if process.isRunning {
        process.terminate()
        process.waitUntilExit()
      }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { progress.cancel() }
    XCTAssertThrowsError(try RPC.readOutput(output, client: process, cancellation: progress)) {
      XCTAssertTrue($0 is CancellationError)
    }
    XCTAssertFalse(process.isRunning)
    XCTAssertLessThan(Date().timeIntervalSince(start), 4)
    XCTAssertThrowsError(try RPC.readResult(["op": "cell"], progress: progress)) {
      XCTAssertTrue($0 is CancellationError)
    }
  }

  func testSaveIsAtomicOnFailureAndCancellation() throws {
    let raw = Data(repeating: 0x31, count: 1_119_932)
    let stream = make(raw, kind: .binary)
    let fs = FileManager.default
    let dir = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fs.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fs.removeItem(at: dir) }
    let out = dir.appendingPathComponent("中文 sample.bin")
    let original = Data("original".utf8)
    try original.write(to: out)
    let progress = Progress(totalUnitCount: Int64(raw.count))
    XCTAssertThrowsError(
      try stream.save(to: AtomicOutput(out), progress: progress) {
        if $0.num("offset") > 0 { throw PierError("expired") }
        return self.reply(raw, $0)
      })
    XCTAssertEqual(try Data(contentsOf: out), original)
    XCTAssertThrowsError(
      try stream.save(to: AtomicOutput(out), progress: progress) {
        if $0.num("offset") > 0 { progress.cancel() }
        return self.reply(raw, $0)
      }
    ) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(try Data(contentsOf: out), original)
    let folder = dir.appendingPathComponent("directory")
    try fs.createDirectory(at: folder, withIntermediateDirectories: false)
    let finished = Progress(totalUnitCount: Int64(raw.count))
    XCTAssertThrowsError(
      try stream.save(to: AtomicOutput(folder), progress: finished) { self.reply(raw, $0) })
    try stream.save(to: AtomicOutput(out), progress: finished) { self.reply(raw, $0) }
    XCTAssertEqual(finished.completedUnitCount, Int64(raw.count))
    XCTAssertEqual(try Data(contentsOf: out), raw)
    XCTAssertEqual(try fs.attributesOfItem(atPath: out.path)[.posixPermissions] as? Int, 0o600)
    XCTAssertEqual(
      Set(try fs.contentsOfDirectory(atPath: dir.path)), [out.lastPathComponent, "directory"])
  }
}
