#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// 只向模拟会话提交；按实际按钮检查断线、回读和最终错误对应的语句。
    func checkTransferReceipts(_ ws: Workspace) throws {
      guard let home = ProcessInfo.processInfo.environment["SQLPIER_HOME"],
        home.hasPrefix("/tmp/sqlpier-visual."), let anchor = ws.selectedPage else { preconditionFailure() }
      let fields: Cells = [["id", "int", "NO", "PRI", NSNull(), ""]]
      let shape = TableShape(database: ws.database, table: "records", lite: false, view: false)
      for script in [true, false] {
        let url = URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString)
        let data = Data((script ? "USE Support; SELECT 1;" : "id\n1").utf8)
        try data.write(to: url, options: .withoutOverwriting)
        let file = try TransferFile(url)
        defer {
          try! file.open().close()
          try! FileManager.default.removeItem(at: url)
        }
        let source: TransferSource
        if script {
          source = TransferSource(script: file, encoding: .utf8, lite: false)
        } else {
          let columns = try DelimitedImport.schema(fields, lite: false).columns
          let target = ImportTarget(shape: shape, columns: columns, mapping: [0], policy: .insert)
          let input = try DelimitedImport(data: data, options: .init())
          source = TransferSource(file: file, target: target, input: input, stream: nil)
        }
        let page = TransferPage(ws, source: source)
        var sent = [String](), reads = 0, closed = 0
        let pending = script ? "SELECT 1;" : "COMMIT"
        let ui = page.showForTest { request, reply in
          switch request.str("op") {
          case "start":
            precondition(request.str("session") != anchor.tab.session)
            precondition(request.str("database") == (script && !sent.isEmpty ? "support" : "sales"))
            sent.append(request.str("sql"))
            reply(.success(["job": String(sent.count), "lease": "private"]))
          case "page":
            precondition(request.str("job") == String(sent.count))
            if sent.last == pending {
              reads += 1
              if reads == 1 { reply(.failure(PierError("offline"))) }
              else { reply(.success(["done": true, "error": "fixture-error"] as Object)) }
              return
            }
            let metadata = sent.last == shape.editFieldsSQL
            reply(.success(["done": true, "sets": 1, "affected": 0, "error": NSNull(),
              "sessionDatabase": "support", "pages": metadata ? 1 : 0, "rows": metadata ? fields : [],
              "transactionActive": !metadata, "autoCommit": false, "manualCommit": true] as Object))
          case "release": reply(.success(true))
          case "close": closed += 1; reply(.success(true))
          default: preconditionFailure(request.str("op"))
          }
        }
        waitForControl { !ui.start.isHidden && ui.start.isEnabled }
        func checkTarget(_ database: String) {
          let parts = ui.target.stringValue.components(separatedBy: "   /   ")
          precondition(parts.count == 3 && parts[0] == "Studio" && parts[1] == database && !parts[2].isEmpty)
          precondition(ui.target.toolTip == ui.target.stringValue && ws.database == "sales")
        }
        checkTarget(script ? "sales" : shape.target)
        let preview = ui.sql.string
        precondition(script ? preview == "USE Support;" : preview.hasPrefix("INSERT"))
        ui.start.performClick(nil)
        waitForControl { ui.start.title == L("dataRun.check") && !ui.start.isHidden }
        precondition(sent == (script ? [preview, pending] : [shape.editFieldsSQL, preview, pending]))
        checkTarget(script ? "support" : shape.target)
        precondition(ui.sql.string == pending && ui.detail.stringValue == L("dataRun.unknown"))
        let before = sent
        ui.start.performClick(nil)
        let issue = L("ui.verify_outcome") + "\nfixture-error"
        let prefix = script ? L("dataRun.scriptClosed") + "\n\n" : ""
        precondition(ui.detail.stringValue == issue && ui.sql.string == prefix + issue + "\n\n" + pending)
        precondition(sent == before && reads == 2 && closed == 1 && ui.start.isHidden)
        ui.cancel.performClick(nil)
        precondition(ws.selectedPage === anchor)
      }
      print("QA: transfer target, pending statement, original receipt and failure preview OK")
    }

    /// The companion fixture reads the file from a different connection after the app exits.
    func checkTransferJobs(_ profile: Object, fixture: URL, done: @escaping () -> Void) {
      let env = ProcessInfo.processInfo.environment
      guard let path = env["SQLPIER_TRANSFER_FIXTURE"], Self.gridFixture == fixture,
        URL(fileURLWithPath: profile.str("sqlite")).resolvingSymlinksInPath()
          == fixture.resolvingSymlinksInPath(),
        profile.lite, !profile.flag("readonly")
      else { preconditionFailure("No isolated transfer fixture") }
      let folder = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
      precondition(folder.lastPathComponent.hasPrefix("transfer-"))
      precondition(folder.deletingLastPathComponent() == fixture.resolvingSymlinksInPath().deletingLastPathComponent())
      let shape = TableShape(database: "main", table: "stream_feed", lite: true, view: false)
      let schema: Cells = [
        ["id", "INTEGER", "NO", "PRI", NSNull(), ""],
        ["note", "TEXT", "YES", "", NSNull(), ""],
      ]
      let columns = try! DelimitedImport.schema(schema, lite: true).columns
      let names = ["records.csv", "records.json", "records.xml", "fail.sql", "cancel.csv", "bulk.json", "bulk.xml"]
      func makeSource(_ name: String) throws -> TransferSource {
        let file = try TransferFile(folder.appendingPathComponent(name))
        if name.hasSuffix(".sql") { return TransferSource(script: file, encoding: .utf8, lite: true) }
        let options = DelimitedImport.Options()
        let sample: DelimitedImport
        let stream = name.hasSuffix(".csv")
        var structured: StructuredStream?
        if file.size >= TransferFile.inlineLimit {
          let reader = try StructuredStream.scan(file, format: ImportFormat(file: file.url), tag: "row",
            progress: Progress(totalUnitCount: -1))
          sample = try reader.preview()
          structured = reader
          precondition(reader.count == 360 && sample.rows.count <= 100)
        } else if stream {
          sample = try DelimitedImport(data: file.smallData(), options: options)
        } else {
          sample = try DelimitedImport(structured: StructuredRows.read(file.smallData(),
            format: ImportFormat(file: file.url), rowTag: "row"))
        }
        let mapping = sample.mapping(to: columns, byName: true)
        precondition(mapping.count == 2 && !mapping.contains(nil))
        let target = ImportTarget(shape: shape, columns: columns, mapping: mapping, policy: .insert)
        return TransferSource(file: file, target: target, input: sample, stream: stream ? options : nil,
          structured: structured)
      }
      func run(_ index: Int) {
        guard index < names.count else {
          print("QA: streaming CSV, JSON/XML mapping, SQL failure line and stop after first batch OK")
          done()
          return
        }
        let name = names[index]
        let job = TransferJob(try! makeSource(name), profile: profile, database: "main")
        let deadline = Date().addingTimeInterval(10)
        func observe() {
          precondition(Date() < deadline, "Stalled transfer \(name): \(job.phase)")
          if job.phase == .finished {
            let expected = [403, 2, 1, 1, 200, 360, 360][index]
            precondition(job.completed == expected && job.affected == expected, "Counts for \(name)")
            precondition(job.cancelled == (index == 4) && !job.uncommitted)
            if index == 3 {
              precondition(job.failure != nil && job.lastLine == 1 && job.batch?.first == 2)
            } else {
              precondition(job.failure == nil && (job.cancelled || job.progress == 1))
            }
            run(index + 1)
            return
          }
          if job.phase == .ready {
            precondition(job.canExecute && job.completed == 0 && job.batch?.first == 1)
            if index == 4 {
              job.onChange = { [weak job] in
                guard let job, job.phase == .preparing, job.completed == 200, !job.cancelled else {
                  return
                }
                job.stop()
              }
            }
            job.start()
          }
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: observe)
        }
        job.prepare()
        observe()
      }
      run(0)
    }
  }
#endif
