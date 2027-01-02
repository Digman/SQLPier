import XCTest
@testable import SQLPier

final class TransferStreamTests: XCTestCase {
  private var files = [URL]()
  override func tearDownWithError() throws {
    for file in files { try FileManager.default.removeItem(at: file) }
    files.removeAll()
  }

  private func source(_ data: Data) throws -> TransferFile {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try data.write(to: file, options: .withoutOverwriting)
    files.append(file)
    return try TransferFile(file)
  }

  func testLargeStructuredStreamsValidateAllRowsBeforeMapping() throws {
    let text = String(repeating: "港x", count: 3000)
    let shape = TableShape(database: "main", table: "items", lite: true, view: false)
    let fields: Cells = [["a", "TEXT", "0", "", NSNull(), ""], ["late", "TEXT", "0", "", NSNull(), ""]]
    let target = ImportTarget(shape: shape, columns: try DelimitedImport.schema(fields, lite: true).columns,
      mapping: [0, 1], policy: .insert)
    for format in [ImportFormat.json, .xml] {
      let json = format == .json
      let row = json ? "{\"a\":\"\(text)\"}," : "<row><a>\(text)</a></row>"
      let last = json ? #"{"late":9007199254740993.00}]"# : "<row><late>9007199254740993.00</late></row></data>"
      let data = Data(((json ? "[" : "<data>") + String(repeating: row, count: 380) + last).utf8)
      let file = try source(data)
      XCTAssertGreaterThan(file.size, Int64(TransferFile.inlineLimit))
      let token = Progress(totalUnitCount: -1)
      let spool = try StructuredStream.scan(file, format: format, tag: "row", progress: token)
      let sample = try spool.preview()
      XCTAssertEqual(sample.names, ["a", "late"])
      XCTAssertEqual(sample.rows.first, [text, nil])
      XCTAssertLessThanOrEqual(sample.rows.count, 100)
      let stream = TransferSource(file: file, target: target, input: sample, stream: nil, structured: spool)
      var batches = 0, total = 0
      while let batch = try stream.next() {
        XCTAssertEqual(batch.first, total + 1)
        total = batch.last
        batches += 1
        if total == 381 { XCTAssertTrue(batch.sql.contains("9007199254740993.00")) }
      }
      XCTAssertEqual(total, 381)
      XCTAssertGreaterThan(batches, 2)
      var offset: UInt64 = 0
      token.cancel()
      XCTAssertThrowsError(try spool.next(file, offset: &offset, progress: token))
      XCTAssertThrowsError(try StructuredStream.scan(try source(data.dropLast()), format: format,
        tag: "row", progress: Progress(totalUnitCount: -1)))
      try Data().write(to: file.url, options: .atomic)
      XCTAssertThrowsError(try spool.next(file, offset: &offset, progress: Progress(totalUnitCount: -1)))
    }
  }

  func testStructuredStreamRejectsMalformedTailAndPreservesExportPositions() throws {
    func scan(_ text: String, _ format: ImportFormat = .json) throws -> DelimitedImport {
      try StructuredStream.scan(source(Data(text.utf8)), format: format, tag: "row",
        progress: Progress(totalUnitCount: -1)).preview()
    }
    let data = try scan(#"{"columns":["x","x"],"rows":[[null,"$null"],["", "a,}\"["]]}"#)
    XCTAssertEqual(data.names, ["x", "x"])
    XCTAssertEqual(data.rows, [[nil, "$null"], ["", "a,}\"["]])
    let rowsFirst = #"{"rows":[[null,"$null"],["", "a,}\"["]],"columns":["x","x"]}"#
    let reordered = try scan(String(repeating: " ", count: TransferFile.inlineLimit) + rowsFirst)
    XCTAssertEqual(reordered.names, data.names)
    XCTAssertEqual(reordered.rows, data.rows)
    for bad in [
      #"[{"a":1},]"#, #"[{"a":1,"a":2}]"#, #"[{"a":1}]bad"#, #"[{"a":{}}]"#,
      #"{"columns":["x", ],"rows":[["a"]]}"#, #"{"columns":["x"],"rows":[["a", ]]}"#,
      #"{"rows":[["a"]],"columns":["x","y"]}"#, #"{"rows":[["a"],["b","c"]],"columns":["x"]}"#,
      #"{"rows":[["a"]],"rows":[["b"]],"columns":["x"]}"#, #"{"rows":[["a"]]}"#,
      #"{"columns":["x"],"rows":[["a"]],"version":1}"#,
      #"{"columns":["x"],"\u0063olumns":["y"],"rows":[["a"]]}"#
    ] {
      XCTAssertThrowsError(try StructuredRows.read(Data(bad.utf8), format: .json, rowTag: "row"))
      XCTAssertThrowsError(try scan(bad))
    }
    XCTAssertThrowsError(try scan(String(repeating: " ", count: 4093) + "<!DOCTYPE row><row a='1'/>", .xml))
    XCTAssertThrowsError(try scan("<?xml version='1.0' encoding='ISO-8859-1'?><row a='1'/>", .xml))
  }

  func testFieldUploadUsesVerifiedChunksAndNeverContinuesAfterFailure() throws {
    let expected = Data(repeating: 65, count: FieldStream.chunkSize - 1) + Data("港".utf8)
    let file = try source(expected)
    let params: [FieldParameter] = [.file(file, binary: false), .bytes(Data([0, 255]))]
    var received = Data()
    try FieldParameter.upload(params, frame: [:], progress: Progress(totalUnitCount: -1)) { frame in
      XCTAssertEqual(frame.num("offset"), received.count)
      if received.isEmpty {
        XCTAssertEqual(frame["sizes"] as? [Int], [expected.count, 2])
        XCTAssertEqual(frame["textParameters"] as? [Bool], [true, false])
      } else {
        XCTAssertNil(frame["textParameters"])
      }
      let bytes = try XCTUnwrap(Data(base64Encoded: frame.str("data")))
      XCTAssertLessThanOrEqual(bytes.count, FieldStream.chunkSize)
      received += bytes
      return ["next": received.count]
    }
    XCTAssertEqual(received, expected + Data([0, 255]))
    for cancel in [true, false] {
      var calls = 0
      let token = Progress(totalUnitCount: -1)
      XCTAssertThrowsError(try FieldParameter.upload(params, frame: [:], progress: token) { _ in
        calls += 1
        if cancel { token.cancel() }
        return ["next": cancel ? FieldStream.chunkSize : 1]
      })
      XCTAssertEqual(calls, 1)
    }
    let bad = try source(Data([0xff, 0xe1]))
    XCTAssertThrowsError(try FieldParameter.file(bad, binary: false).send(progress: Progress(totalUnitCount: -1)) { _ in XCTFail() })
    try Data([1]).write(to: file.url, options: .atomic)
    XCTAssertThrowsError(try FieldParameter.upload(params, frame: [:], progress: Progress(totalUnitCount: -1)) { _ in XCTFail(); return [:] as Object })
  }

  func testEncodingAndMultilineAcrossRefills() throws {
    let sample = "id,name\r\n1,\"雪人 ☃️\r\nfish\"\r\n2,\\N\r\n3,\"\\N\""
    let data = Data([255, 254]) + sample.data(using: .utf16LittleEndian)!
    let file = try source(data)
    let token = Progress(totalUnitCount: -1)
    let reader = try TransferLines(file, encoding: .auto, progress: token, chunk: 5)
    var lines = ""
    while let next = try reader.next() { lines.append(next) }
    XCTAssertEqual(lines, sample)
    XCTAssertEqual(reader.offset, Int64(data.count))
    let parts = try DelimitedStream(file, options: .init(), progress: token)
    let a = try XCTUnwrap(parts.next(limit: 1))
    let b = try XCTUnwrap(parts.next(limit: 2))
    XCTAssertEqual(a.names, ["id","name"])
    XCTAssertEqual(a.rows, [["1","雪人 ☃️\r\nfish"]])
    XCTAssertEqual(b.names, a.names)
    XCTAssertEqual(b.rows, [["2",nil],["3","\\N"]])
    XCTAssertNil(try parts.next())
    token.cancel()
    XCTAssertThrowsError(try parts.next())
  }

  func testWidthErrorUsesSourceRecordIncludingSkipAndHeader() throws {
    let data = Data("skip\nid,text\n1,\"two\nlines\"\n2\n".utf8)
    let options = DelimitedImport.Options(skip: 1)
    let expected = RecordWidthError(record: 4, found: 1, expected: 2)
    XCTAssertThrowsError(try DelimitedImport(data: data, options: options)) {
      XCTAssertEqual($0 as? RecordWidthError, expected)
    }
    let stream = try DelimitedStream(source(data), options: options, progress: Progress(totalUnitCount: -1))
    XCTAssertEqual(try stream.next(limit: 1)?.rows, [["1", "two\nlines"]])
    XCTAssertThrowsError(try stream.next()) {
      XCTAssertEqual($0 as? RecordWidthError, expected)
    }
  }

  func testFileSignatureIsNotStrippedFromDataRecords() throws {
    let marker = "\u{feff}"
    let bytes = Data((marker + "id,value\n1,ok\n" + marker + "\\N,x\n2,\"a\n" + marker + "b\"").utf8)
    let expected = try DelimitedImport(data: bytes, options: .init())
    let stream = try DelimitedStream(try source(bytes), options: .init(), progress: .init(totalUnitCount: -1))
    let input = try XCTUnwrap(stream.next())
    XCTAssertEqual(input.names, ["id", "value"])
    XCTAssertEqual(input.rows, [["1", "ok"], [marker + "\\N", "x"], ["2", "a\n" + marker + "b"]])
    XCTAssertEqual(input.rows, expected.rows)
  }

  func testTruncatedUTF16IsNotACompleteFileOrStatement() throws {
    for (encoding, bom) in [(String.Encoding.utf16LittleEndian, Data([255, 254])),
                            (.utf16BigEndian, Data([254, 255]))] {
      let bytes = try bom + XCTUnwrap("SELECT 42".data(using: encoding)) + Data([65])
      let file = try source(bytes)
      XCTAssertThrowsError(try FileEncoding.auto.decode(bytes))
      XCTAssertThrowsError(try SQLDocument.open(file.url))
      let script = try ScriptStream(file, encoding: .auto, lite: true, progress: .init(totalUnitCount: -1))
      XCTAssertThrowsError(try script.next())
    }
  }

  func testBoundedFileReadKeepsTheSelectedIdentity() throws {
    let data = Data("SELECT 1".utf8)
    let file = try source(data)
    XCTAssertEqual(try file.smallData(maxBytes: data.count), data)
    XCTAssertThrowsError(try file.smallData(maxBytes: data.count - 1))
    try Data("SELECT 2".utf8).write(to: file.url, options: .atomic)
    XCTAssertThrowsError(try file.smallData())
    XCTAssertTrue(try source(Data()).smallData().isEmpty)
  }

  func testLargeInputDoesNotLoadIntoPreviewAndDetectsEdits() throws {
    let line = "7," + String(repeating: "x", count: 2048) + "\n"
    let file = try source(Data(("id,name\n" + String(repeating: line, count: 2400)).utf8))
    XCTAssertThrowsError(try file.smallData())
    let reader = try DelimitedStream(file, options: .init(), progress: .init(totalUnitCount: -1))
    let first = try XCTUnwrap(reader.next())
    XCTAssertEqual(first.rows.count, 200)
    XCTAssertLessThan(reader.lines.offset, file.size / 2)
    let handle = try FileHandle(forWritingTo: file.url)
    try handle.truncate(atOffset: 1)
    try handle.close()
    XCTAssertThrowsError(try reader.lines.checkFile())
    XCTAssertThrowsError(try file.open())
  }

  func testScriptDelimiterAndTriggerSurviveBoundaries() throws {
    let long = String(repeating: "q", count: 33000)
    let query = "DELIMITER $$\nCREATE PROCEDURE p() BEGIN\nSELECT 'x;$$';\nSELECT '\(long)';\nEND$$\nDELIMITER ;\nSELECT 1; SELECT 2"
    let stream = try ScriptStream(try source(Data(query.utf8)), encoding: .auto, lite: false,
      progress: .init(totalUnitCount: -1))
    let procedure = try XCTUnwrap(stream.next())
    XCTAssertEqual(procedure.first, 2)
    XCTAssertEqual(procedure.last, 5)
    XCTAssertTrue(procedure.sql.hasSuffix("END;"))
    XCTAssertTrue(procedure.sql.contains("SELECT 'x;$$';"))
    XCTAssertEqual(try stream.next()?.sql, "SELECT 1;")
    XCTAssertEqual(try stream.next()?.sql, "SELECT 2")
    XCTAssertNil(try stream.next())
    let sql = "CREATE TRIGGER tr AFTER INSERT ON x BEGIN UPDATE x SET v=1; UPDATE y SET v=2; END;\nSELECT 'a;b';"
    let sqlite = try ScriptStream(try source(Data(sql.utf8)), encoding: .auto, lite: true,
      progress: .init(totalUnitCount: -1))
    XCTAssertTrue(try XCTUnwrap(sqlite.next()).sql.hasSuffix("END;"))
    XCTAssertEqual(try sqlite.next()?.sql, "SELECT 'a;b';")
    XCTAssertNil(try sqlite.next())
    XCTAssertTrue(SQLScript("USE app;", lite: false).selectsDatabase)
    XCTAssertTrue(SQLScript("-- database\nUSE /* target */ app; # yes", lite: false).selectsDatabase)
    XCTAssertFalse(SQLScript("USEFUL DATABASE;", lite: false).selectsDatabase)
    XCTAssertFalse(SQLScript("USE db; DROP TABLE x", lite: false).selectsDatabase)
  }

  func testAmbiguousStreamIsNotDeliveredAsOneStatement() throws {
    let sql = #"SELECT 'path\'; SELECT 2;"#
    let stream = try ScriptStream(try source(Data(sql.utf8)), encoding: .auto, lite: false,
      progress: .init(totalUnitCount: -1))
    XCTAssertThrowsError(try stream.next())
  }

  func testProgressFollowsStatementBoundariesInsteadOfReadAhead() throws {
    let prefix = "-- 注释\r\nSELECT '🌊';"
    let sql = prefix + " SELECT 2;\nSELECT 3;"
    for encoding in [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian] {
      let bom: [UInt8] = encoding == .utf8 ? [] : encoding == .utf16LittleEndian ? [255, 254] : [254, 255]
      let data = Data(bom) + (try XCTUnwrap(sql.data(using: encoding)))
      let stream = try ScriptStream(try source(data), encoding: .auto, lite: false,
        progress: .init(totalUnitCount: -1))
      let first = try XCTUnwrap(stream.next())
      let second = try XCTUnwrap(stream.next())
      let third = try XCTUnwrap(stream.next())
      XCTAssertEqual(first.offset, Int64(bom.count + prefix.lengthOfBytes(using: encoding)))
      XCTAssertLessThan(first.offset, second.offset)
      XCTAssertLessThan(second.offset, third.offset)
      XCTAssertEqual(third.offset, Int64(data.count))
    }
  }

  func testMissingReceiptNeverResendsSQL() throws {
    let file = try source(Data("SELECT 1; SELECT 2;".utf8))
    let stream = TransferSource(script: file, encoding: .auto, lite: false)
    var sent: [String] = []
    var reads = 0
    let job = TransferJob(stream, profile: ["id":"test","revision":1], database: "db") { frame, reply in
      sent.append(frame.str("op"))
      switch frame.str("op") {
      case "start":
        XCTAssertEqual(frame.str("sql"), "SELECT 1;")
        reply(.failure(PierError("unavailable")))
      case "receipt":
        reads += 1
        if reads == 1 { reply(.failure(PierError("unavailable"))) }
        else { reply(.success(["job":"a", "lease":"lease"])) }
      case "page": reply(.success(["done":true, "sets":1, "affected":0, "error":NSNull()]))
      case "release", "close": reply(.success(true))
      default: XCTFail("unexpected operation")
      }
    }
    let ready = expectation(description: "preview")
    job.onChange = { if job.phase == .ready { ready.fulfill() } }
    job.prepare()
    wait(for: [ready], timeout: 5)
    job.start()
    XCTAssertEqual(job.phase, .missing)
    job.start()
    XCTAssertEqual(sent, ["start","receipt"])
    var stopped = false
    let end = expectation(description: "stop between statements")
    job.onChange = {
      if job.phase == .preparing && !stopped { stopped = true; job.stop() }
      if job.phase == .finished { end.fulfill() }
    }
    job.check()
    wait(for: [end], timeout: 5)
    job.onChange = nil
    XCTAssertEqual(sent, ["start","receipt","receipt","page","release","close"])
    XCTAssertEqual(job.completed, 1)
    XCTAssertEqual(job.phase, .finished)
    XCTAssertTrue(job.cancelled)
    XCTAssertTrue(job.sessionClosed)
  }

  func testScriptUsesOnlyTheDatabaseConfirmedByItsOwnSession() throws {
    for confirmed in [true, false] {
      let file = try source(Data("USE /* target */ Sales; SELECT 1;".utf8))
      let stream = TransferSource(script: file, encoding: .auto, lite: false)
      var databases = [String]()
      let job = TransferJob(stream, profile: ["id": "test", "revision": 1], database: "old") { frame, reply in
        switch frame.str("op") {
        case "start":
          databases.append(frame.str("database"))
          reply(.success(["job": "job-\(databases.count)", "lease": "held"]))
        case "page":
          var result: Object = ["done": true, "sets": 1, "affected": 0, "error": NSNull()]
          if confirmed && databases.count == 1 { result["sessionDatabase"] = "sales" }
          reply(.success(result))
        case "release", "close": reply(.success(true))
        default: XCTFail("unexpected operation")
        }
      }
      let end = expectation(description: "closed")
      job.onChange = {
        if job.phase == .ready { job.start() }
        else if job.phase == .finished { end.fulfill() }
      }
      job.prepare()
      wait(for: [end], timeout: 5)
      job.onChange = nil
      XCTAssertEqual(job.currentDB, confirmed ? "sales" : "old")
      XCTAssertEqual(databases, confirmed ? ["old", "sales"] : ["old"])
      XCTAssertEqual(job.failure, confirmed ? nil : L("server.databaseUnknown"))
      XCTAssertTrue(job.sessionClosed)
    }
  }

  func testScriptNeedsACloseReceiptBeforeReportingSessionClosed() throws {
    for accepted in [false, true] {
      let file = try source(Data("SELECT 1;".utf8))
      let stream = TransferSource(script: file, encoding: .auto, lite: false)
      var sent = [String]()
      let job = TransferJob(stream, profile: ["id": "test", "revision": 1], database: "db") { frame, reply in
        sent.append(frame.str("op"))
        switch frame.str("op") {
        case "start" where accepted: reply(.success(["job": "a", "lease": "held"]))
        case "page": reply(.success(["done": true, "sets": 1, "affected": 0, "error": NSNull()]))
        case "release": reply(.success(true))
        case "start", "receipt", "close": reply(.failure(PierError("offline")))
        default: XCTFail("unexpected operation")
        }
      }
      let ready = expectation(description: "ready"), end = expectation(description: "stopped")
      job.onChange = {
        if job.phase == .ready { ready.fulfill() }
        if job.phase == .finished { end.fulfill() }
      }
      job.prepare()
      wait(for: [ready], timeout: 5)
      job.start()
      if !accepted { job.abandon() }
      wait(for: [end], timeout: 5)
      job.onChange = nil
      XCTAssertEqual(sent, accepted ? ["start", "page", "release", "close"] : ["start", "receipt"])
      XCTAssertFalse(job.sessionClosed)
      XCTAssertEqual(job.failure, L(accepted ? "dataRun.cleanup" : "dataRun.unknown"))
    }
  }

  func testRecoveredReceiptStopsBeforeNextScriptStatement() throws {
    let file = try source(Data("SELECT 1; SELECT 2;".utf8))
    let stream = TransferSource(script: file, encoding: .utf8, lite: false)
    var statements = [String](), reads = 0
    let job = TransferJob(stream, profile: ["id": "test"], database: "db") { frame, reply in
      switch frame.str("op") {
      case "start":
        statements.append(frame.str("sql"))
        reply(.success(["job": "job-\(statements.count)", "lease": "lease"]))
      case "page":
        reads += 1
        if reads == 1 { reply(.failure(PierError("offline"))) }
        else { reply(.success(["done": true, "sets": 1, "affected": 0, "error": NSNull()])) }
      case "release", "close": reply(.success(true))
      default: XCTFail("unexpected operation")
      }
    }
    let preview = expectation(description: "preview"), recovered = expectation(description: "recovered")
    let end = expectation(description: "finished")
    job.onChange = {
      if job.phase == .ready && statements.isEmpty { preview.fulfill() }
      if job.phase == .ready && !statements.isEmpty { recovered.fulfill() }
    }
    job.prepare()
    wait(for: [preview], timeout: 5)
    job.start()
    XCTAssertEqual(job.phase, .missing)
    job.check()
    wait(for: [recovered], timeout: 5)
    XCTAssertEqual(statements, ["SELECT 1;"])
    XCTAssertEqual(job.completed, 1)
    XCTAssertEqual(job.batch?.sql, "SELECT 2;")
    job.onChange = { if job.phase == .finished { end.fulfill() } }
    job.start()
    wait(for: [end], timeout: 5)
    job.onChange = nil
    XCTAssertEqual(statements, ["SELECT 1;", "SELECT 2;"])
  }

  func testImportDrainsPublishedMetadataBeforeStartingTheOnlyWrite() throws {
    let fields: Cells = [["id", "int", "NO", "PRI", NSNull(), ""], ["note", "text", "YES", "", NSNull(), ""]]
    let shape = TableShape(database: "db", table: "t", lite: false, view: false)
    let target = ImportTarget(shape: shape, columns: try DelimitedImport.schema(fields, lite: false).columns,
      mapping: [0, 1], policy: .insert)
    let data = Data("id,note\n1,ok".utf8)
    let stream = TransferSource(file: try source(data), target: target,
      input: try DelimitedImport(data: data, options: .init()), stream: nil)
    var pages = [Int](), statements = [String]()
    let job = TransferJob(stream, profile: ["id": "test"], database: "db") { frame, reply in
      switch frame.str("op") {
      case "start":
        statements.append(frame.str("sql"))
        reply(.success(["job": String(statements.count), "lease": "live"]))
      case "page":
        let index = frame.num("page")
        if frame.str("job") == "1" {
          pages.append(index)
          guard index <= 2 else { XCTFail("extra metadata page"); return }
          XCTAssertEqual(frame["observed"] as? Int, index == 2 ? 2 : 0)
          reply(.success(["done": index == 2, "pages": 2, "total": 2, "sets": 1, "affected": 0,
            "rows": index == 2 ? [] : [fields[index]], "error": NSNull()]))
        } else {
          XCTAssertEqual(pages, [0, 1, 2])
          XCTAssertEqual(frame["observed"] as? Int, 0)
          reply(.success(["done": true, "sets": 1, "affected": 1, "error": NSNull(),
            "transactionActive": false, "autoCommit": true]))
        }
      case "release", "close": reply(.success(true))
      default: XCTFail("unexpected request")
      }
    }
    let ready = expectation(description: "ready"), end = expectation(description: "done")
    job.onChange = { if job.phase == .ready { ready.fulfill() } }
    job.prepare()
    wait(for: [ready], timeout: 5)
    job.onChange = { if job.phase == .finished { end.fulfill() } }
    job.start()
    wait(for: [end], timeout: 5)
    job.onChange = nil
    XCTAssertNil(job.failure)
    XCTAssertEqual(statements.first, shape.editFieldsSQL)
    XCTAssertEqual(statements.count, 2)
    XCTAssertTrue(statements.last?.hasPrefix("INSERT") == true)
    XCTAssertEqual(job.completed, 1)
  }

  func testImportReceiptNeverWritesOrCommitsOnCheck() throws {
    let fields: Cells = [["id", "int", "NO", "PRI", NSNull(), ""]]
    let columns = try DelimitedImport.schema(fields, lite: false).columns
    let shape = TableShape(database: "db", table: "t", lite: false, view: false)
    let target = ImportTarget(shape: shape, columns: columns, mapping: [0], policy: .insert)
    let data = Data("id\n1".utf8)
    let input = try DelimitedImport(data: data, options: .init())
    // lost == 0：正常在途停止仍等待当前批次提交，与回读后的暂停状态分开验证。
    for (lost, stop) in [(0, true), (1, false), (2, false), (2, true), (3, false)] {
      let source = TransferSource(file: try source(data), target: target, input: input, stream: nil)
      var statements = [String](), closed = 0, dropped = false
      var pendingWrite: (() -> Void)?
      let job = TransferJob(source, profile: ["id": "test"], database: "db") { request, reply in
        switch request.str("op") {
        case "start":
          statements.append(request.str("sql"))
          reply(.success(["job": String(statements.count), "lease": "live"]))
        case "page":
          if statements.count == lost && !dropped {
            dropped = true
            reply(.failure(PierError("offline")))
            return
          }
          let metadata = statements.last == shape.editFieldsSQL
          let writing = statements.last?.hasPrefix("INSERT") == true
          let page: Object = ["done": true, "sets": 1, "error": NSNull(), "affected": writing ? 1 : 0,
            "transactionActive": writing, "autoCommit": false, "manualCommit": true,
            "pages": metadata ? 1 : 0, "rows": metadata ? fields : []]
          if lost == 0 && writing { pendingWrite = { reply(.success(page)) } }
          else { reply(.success(page)) }
        case "release": reply(.success(true))
        case "close":
          XCTAssertEqual(request.str("lease"), "live")
          closed += 1
          reply(.success(true))
        default: XCTFail("unexpected request")
        }
      }
      var notifications = [String]()
      job.onImport = { notifications.append($0.target) }
      let ready = expectation(description: "preview"), end = expectation(description: "closed")
      job.onChange = { if job.phase == .ready { ready.fulfill() } }
      job.prepare()
      wait(for: [ready], timeout: 5)
      job.onChange = { if job.phase == .finished { end.fulfill() } }
      job.start()
      XCTAssertTrue(notifications.isEmpty)
      if lost == 0 {
        let complete = try XCTUnwrap(pendingWrite)
        job.stop()
        XCTAssertEqual(closed, 0)
        complete()
      } else {
        XCTAssertEqual(job.phase, .missing)
        XCTAssertEqual(job.reviewSQL, statements.last)
        job.check()
        XCTAssertEqual(statements.count, lost)
        if lost < 3 {
          XCTAssertTrue(job.paused)
          XCTAssertEqual(job.awaitingCommit, lost == 2)
          XCTAssertEqual(job.reviewSQL, lost == 2 ? "COMMIT" : job.batch?.sql)
          XCTAssertEqual(job.completed, 0)
          if stop { job.stop() } else { job.start() }
        }
      }
      wait(for: [end], timeout: 5)
      job.onChange = nil
      let committed = stop && lost == 2 ? 0 : 1
      XCTAssertEqual(notifications, Array(repeating: shape.target, count: committed))
      XCTAssertEqual(job.cancelled, stop)
      XCTAssertEqual(statements.filter { $0.hasPrefix("INSERT") }.count, 1)
      XCTAssertEqual(statements.filter { $0 == "COMMIT" }.count, committed)
      XCTAssertEqual(job.completed, committed)
      XCTAssertEqual(job.affected, job.completed)
      XCTAssertEqual(closed, 1)
      XCTAssertNil(job.failure)
    }
  }

  func testRecoveredCommitDoesNotAuthorizeTheNextBatch() throws {
    let fields: Cells = [["id", "int", "NO", "PRI", NSNull(), ""]]
    let target = ImportTarget(shape: TableShape(database: "db", table: "t", lite: false, view: false),
      columns: try DelimitedImport.schema(fields, lite: false).columns, mapping: [0], policy: .insert)
    let data = Data(("id\n" + (1...201).map(String.init).joined(separator: "\n")).utf8)
    let input = try DelimitedImport(data: data, options: .init())
    for legacy in [false, true] {
      let source = TransferSource(file: try source(data), target: target, input: input, stream: nil)
      var sql = "", writes = 0, commits = 0, dropped = false
      let job = TransferJob(source, profile: ["id": "test"], database: "db") { frame, reply in
        switch frame.str("op") {
        case "start":
          sql = frame.str("sql")
          if sql.hasPrefix("INSERT") { writes += 1 }
          if sql == "COMMIT" { commits += 1 }
          reply(.success(["job": frame.str("requestID"), "lease": "lease"]))
        case "page":
          let insert = sql.hasPrefix("INSERT")
          if insert && !dropped { dropped = true; reply(.failure(PierError("offline"))); return }
          var page: Object = ["done": true, "error": NSNull(), "sets": 1, "manualCommit": true,
            "affected": insert ? 200 : 0]
          if sql == target.shape.editFieldsSQL { page["pages"] = 1; page["rows"] = fields }
          if !legacy { page["transactionActive"] = insert; page["autoCommit"] = false }
          reply(.success(page))
        case "release", "close": reply(.success(true))
        default: XCTFail("unexpected request")
        }
      }
      let ready = expectation(description: "first batch")
      job.onChange = { if job.phase == .ready { ready.fulfill() } }
      job.prepare()
      wait(for: [ready], timeout: 5)
      job.onChange = nil
      job.start()
      job.check()
      if legacy {
        XCTAssertFalse(job.awaitingCommit)
        XCTAssertEqual(commits, 0)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(job.phase, .finished)
        XCTAssertEqual(job.failure, L("dataRun.unknown"))
        continue
      }
      let next = expectation(description: "next batch")
      XCTAssertTrue(job.awaitingCommit)
      XCTAssertEqual(commits, 0)
      job.onChange = { if job.paused || job.phase == .finished { next.fulfill() } }
      job.start()
      wait(for: [next], timeout: 5)
      job.onChange = nil
      XCTAssertTrue(job.paused)
      XCTAssertEqual(writes, 1)
      XCTAssertEqual(commits, 1)
      XCTAssertEqual(job.completed, 200)
      XCTAssertEqual(job.batch?.first, 201)
      job.stop()
      XCTAssertEqual(job.phase, .finished)
    }
  }

  func testReadOnlyAndSampleNeverSendWrites() throws {
    for profile: Object in [["id":"readonly", "readonly":true], ["id":"demo"]] {
      let stream = TransferSource(script: try source(Data("SELECT 1".utf8)), encoding: .auto, lite: profile.lite)
      let job = TransferJob(stream, profile: profile, database: "db") { _, _ in XCTFail("sent") }
      XCTAssertFalse(job.canExecute)
      job.start()
    }
  }
}
