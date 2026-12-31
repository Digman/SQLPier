import Foundation
import SQLite3
import XCTest

@testable import SQLPier

extension SQL {
  static func export(
    _ fmt: String, _ cols: [String], _ rows: Cells, table: String, lite: Bool, typed: Bool = false
  ) throws -> String {
    var file = ResultFile(try XCTUnwrap(ResultFormat(rawValue: fmt)), columns: cols, target: table, lite: lite)
    return try file.start() + file.append(rows, typed: typed) + file.finish()
  }
}

final class ResultFileTests: XCTestCase {
  private let headers = ["id", "title", "payload", "note"]
  private let projection = IndexSet([0, 1, 2, 3])
  private let source = ResultPage(job: "identity", set: 1, page: 0)
  private let fileName = "报告 · sample"
  private let sample = "x\",a\r\n中文 & <script>alert('bad')</script> |"
  private var rows: Cells {
    [
      [SQLiteNumber.integer(3), sample, BinaryCell(description: "base64:AP8="), NSNull()],
      [SQLiteNumber.integer(5), "=1+2", "base64:AP8=", ""],
    ]
  }

  private func disk(_ body: (URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try body(root)
  }
  func testAllFileFormats() throws {
    let request = ResultExport(
      source: source, names: headers, indexes: projection, snapshot: rows,
      typed: true, allPages: nil, expected: 2, truncated: false)
    try disk { root in
      for format in ResultFormat.allCases {
        let url = root.appendingPathComponent(fileName + format.rawValue + "." + format.suffix)
        let file = ResultFile(format, columns: headers, target: "records", lite: true)
        let progress = Progress(totalUnitCount: 0)
        XCTAssertEqual(try request.write(file, to: AtomicOutput(url), progress: progress), 2)
        XCTAssertEqual(progress.completedUnitCount, 2)
        let data = try Data(contentsOf: url)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.isEmpty)
        switch format {
        case .csv, .tsv:
          let decoded = try SQL.csv(text, delimiter: format == .csv ? 44 : 9)
          XCTAssertEqual(decoded[0], headers)
          XCTAssertEqual(decoded[1], ["3", sample, "base64:AP8=", nil])
          XCTAssertEqual(decoded[2], ["5", "'=1+2", "base64:AP8=", ""])
        case .json:
          let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? Object)
          XCTAssertEqual(object.columns, headers)
          XCTAssertEqual(object.rows[0][1] as? String, sample)
          XCTAssertTrue(object.rows[0][3] is NSNull)
          XCTAssertEqual(object.rows[1][3] as? String, "")
        case .sql:
          let doc = try SQLDocument.open(url)
          var db: OpaquePointer?
          XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
          defer { sqlite3_close(db) }
          let sql = "CREATE TABLE records(id,title,payload,note);\n" + doc.sql
          XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
          XCTAssertEqual(sqlite3_changes(db), 2)
          let check =
            "DELETE FROM records WHERE (id=3 AND payload=X'00FF' AND note IS NULL AND title=\(SQL.literal(sample,lite:true))) OR (id=5 AND payload='base64:AP8=' AND note='')"
          XCTAssertEqual(sqlite3_exec(db, check, nil, nil, nil), SQLITE_OK)
          XCTAssertEqual(sqlite3_changes(db), 2)
        case .html, .markdown:
          XCTAssertFalse(text.contains("<script>"))
          XCTAssertTrue(text.contains("&lt;script&gt;"))
          if format == .markdown { XCTAssertTrue(text.contains("\\|")) }
        case .xml, .spreadsheet:
          let parser = XMLParser(data: data)
          XCTAssertTrue(parser.parse(), parser.parserError?.localizedDescription ?? "")
          XCTAssertFalse(text.contains("<script>"))
          XCTAssertFalse(text.contains("ss:Formula="))
          XCTAssertTrue(text.contains("=1+2"))
        }
      }
    }
  }

  func testSeparatedFilesAndSafeCells() throws {
    let values = ["\\N", "", "1|2", "a;\t\"b", "   =1", "+1+2", "\t=5", "-41.2", "＠SUM(A1)", "12"]
    for separator in FileDelimiter.allCases {
      var encoder = ResultFile(.csv, columns: values.map { _ in "x" }, target: "", lite: true)
      encoder.delimiter = separator
      encoder.header = false
      encoder.crlf = false
      encoder.bom = true
      let text =
        try encoder.start() + encoder.append([values], typed: true)
        + encoder.append([values], typed: true) + encoder.finish()
      let records = try SQL.csv(text, delimiter: UInt8(separator.rawValue))
      let expected: [String?] = [
        "\\N", "", "1|2", "a;\t\"b", "'   =1", "'+1+2", "'\t=5", "-41.2", "'＠SUM(A1)", "12",
      ]
      XCTAssertEqual(records, [expected, expected])
    }
    XCTAssertThrowsError(
      try SQL.export("SQL", ["a", "A"], [["1", "2"]], table: "t", lite: true, typed: true))
    XCTAssertThrowsError(try SQL.export("XML", ["a"], [["a\u{07}"]], table: "", lite: true))
    XCTAssertThrowsError(
      try SQL.export(
        "Excel XML", ["a"], [[String(repeating: "a", count: 32768)]], table: "", lite: true))
  }

  func testGuardOutputPath() throws {
    try disk { root in
      let url = root.appendingPathComponent("result")
      let token = Progress(totalUnitCount: 1)
      for mode in ["created", "modified", "replaced"] {
        let target = try AtomicOutput(url)
        let theirs = Data(("someone else's " + mode).utf8)
        XCTAssertThrowsError(
          try target.save(progress: token) { file in
            try file.write(contentsOf: Data("ours".utf8))
            try theirs.write(to: url, options: mode == "replaced" ? .atomic : [])
          })
        XCTAssertEqual(try Data(contentsOf: url), theirs)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["result"])
      }
      let link = root.appendingPathComponent("link")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
      XCTAssertThrowsError(try AtomicOutput(link))
      XCTAssertThrowsError(try AtomicOutput(root))
      try AtomicOutput(url).save(progress: token) { try $0.write(contentsOf: Data("saved".utf8)) }
      let mode =
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
      XCTAssertEqual(mode?.intValue, 0o600)
    }
  }

  func testStagedFileAndParentRemainBoundToOriginalHandles() throws {
    try disk { home in
      let fm = FileManager.default
      let dir = home.appendingPathComponent("output")
      let moved = home.appendingPathComponent("moved")
      try fm.createDirectory(at: dir, withIntermediateDirectories: false)
      let url = dir.appendingPathComponent("destination")
      let token = Progress(totalUnitCount: 1)
      let original = try AtomicOutput(url)
      try fm.moveItem(at: dir, to: moved)
      try fm.createDirectory(at: dir, withIntermediateDirectories: false)
      XCTAssertThrowsError(try original.save(progress: token) { _ in XCTFail() })
      XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), [])
      XCTAssertEqual(try fm.contentsOfDirectory(atPath: moved.path), [])
      for fail in [false, true] {
        try disk { temp in
          let path = temp.appendingPathComponent("destination")
          let output = try AtomicOutput(path)
          let other = Data("other".utf8)
          var file: URL?
          XCTAssertThrowsError(
            try output.save(progress: token) { handle in
              try handle.write(contentsOf: Data("first".utf8))
              let folder = try XCTUnwrap(
                try fm.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil).first)
              let staged = try XCTUnwrap(
                try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
              file = staged
              try fm.moveItem(at: staged, to: temp.appendingPathComponent("held"))
              try other.write(to: staged, options: .withoutOverwriting)
              if fail { throw CancellationError() }
            })
          XCTAssertFalse(fm.fileExists(atPath: path.path))
          XCTAssertEqual(try Data(contentsOf: XCTUnwrap(file)), other)
        }
      }
    }
  }

  func testMarkdownEscapesRemoteImageAndLinkSyntax() throws {
    let text = try SQL.export(
      "Markdown", ["[name]"], [["![x](https://example.invalid/p) `x`"]], table: "", lite: true)
    XCTAssertFalse(text.contains("!["))
    XCTAssertTrue(text.contains("\\!\\[x\\](https://example.invalid/p)"))
    XCTAssertTrue(text.contains("\\`x\\`"))
  }

  func testTableExportReadsOriginalColumnsBeforeReordering() throws {
    let cache = TableCellCache(job: "table-read") { _, callback in callback(.success(true)) }
    let origin = ResultPage(job: cache.job, set: 0, page: 6, tableCache: cache)
    let text = DeferredCell(row: 3, column: 1, bytes: 6, kind: .text, sourcePage: 1, preview: "片段")
    let skipped = DeferredCell(row: 3, column: 2, bytes: 90 << 20, kind: .binary, sourcePage: 1)
    let export = ResultExport(source: origin, names: ["id", "body", "bytes"], indexes: [0, 1],
      snapshot: [["9", text, skipped], ["8", "", NSNull()]], typed: true, allPages: nil,
      expected: 2, truncated: false, columnOrder: [1, 0])
    let file = ResultFile(.json, columns: ["body", "id"], target: "", lite: true)
    var reads = 0
    let result = try export.clipboardText(file, progress: Progress(totalUnitCount: 2)) { frame in
      reads += 1
      XCTAssertEqual(frame.str("op"), "cell")
      XCTAssertEqual(frame.str("job"), "table-read")
      XCTAssertEqual([frame.num("page"), frame.num("row"), frame.num("column")], [1, 3, 1])
      return ["offset": 0, "bytes": 6, "data": Data("原值".utf8).base64EncodedString()]
    }
    XCTAssertEqual(reads, 1)
    let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(result.utf8)) as? Object)
    XCTAssertEqual(parsed.rows as? [[String]], [["原值", "9"], ["", "8"]])
  }

  func testPagedProjectionAndRollback() throws {
    let request = ResultExport(
      source: source, names: headers, indexes: [1], snapshot: [],
      typed: true, allPages: 3, expected: 3, truncated: true)
    let file = ResultFile(.json, columns: ["title"], target: "", lite: true)
    func page(_ i: Int) -> Object {
      [
        "columns": headers, "rows": [[String(i), "", "", ""]], "sqliteTypes": ["itbt"],
        "page": i, "pages": 3, "count": 3, "done": true, "sets": 2, "error": NSNull(),
        "truncated": true, "binaryCells": [],
        "deferredCells": [
          ["row": 0, "column": 1, "kind": "text", "bytes": 1],
          ["row": 0, "column": 2, "kind": "binary", "bytes": 200_000_000],
        ],
      ]
    }
    try disk { dir in
      let url = dir.appendingPathComponent("output.json")
      let old = Data("original".utf8)
      try old.write(to: url)
      for mode in ["expired", "cancel", "mismatch", "malformed", "ok"] {
        let token = Progress(totalUnitCount: 3)
        let load: FieldStream.Fetch = { request in
          let i = request.num("page")
          XCTAssertEqual(request.num("set"), 1)
          if request.str("op") == "page" {
            var response = page(i)
            if i == 2 {
              if mode == "expired" { throw PierError("expired") }
              if mode == "cancel" { token.cancel() }
              if mode == "mismatch" { response["count"] = 99 }
              if mode == "malformed" { response["deferredCells"] = NSNull() }
            }
            return response
          }
          XCTAssertEqual(request.str("op"), "cell")
          XCTAssertEqual(request.num("column"), 1)
          return ["offset": 0, "bytes": 1, "data": Data(String(i).utf8).base64EncodedString()]
        }
        if mode != "ok" {
          XCTAssertThrowsError(
            try request.write(file, to: AtomicOutput(url), progress: token, fetch: load))
          XCTAssertEqual(try Data(contentsOf: url), old)
          XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: dir.path), ["output.json"])
        } else {
          XCTAssertEqual(
            try request.write(file, to: AtomicOutput(url), progress: token, fetch: load), 3)
          let value = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
          XCTAssertEqual(value.rows as? [[String]], [["0"], ["1"], ["2"]])
        }
      }
    }
  }
}
