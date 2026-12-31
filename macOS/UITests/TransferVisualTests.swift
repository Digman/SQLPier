#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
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
