#if SQLPIER_UI_TESTS
  import Foundation

  /// Consume only the isolated test driver's reply. This process never sends SQL,
  /// reads the user's saved connections or opens any database.
  func verifyEngineMetadata() {
    guard Bundle.main.bundleIdentifier == "app.sqlpier.desktop.uitests",
      ProcessInfo.processInfo.environment["SQLPIER_PREVIEW_BACKGROUND"] == "1",
      let folder = previewFolder, URL(fileURLWithPath: folder).lastPathComponent.hasPrefix("pier-tools-")
    else { exit(91) }
    do {
      let bytes = FileHandle.standardInput.readDataToEndOfFile()
      guard let data = try JSONSerialization.jsonObject(with: bytes) as? Object,
        let rows = data["catalog"] as? Cells, let estimate = data["estimate"] as? Object,
        let count = data["exact"] as? Object, !estimate.flag("truncated"), !count.flag("truncated")
      else { exit(92) }
      let database = "sqlpier_ci"
      _ = try TableCount.scalar(estimate.rows, reported: estimate.num("count"))
      let exact = try TableCount.scalar(count.rows, reported: count.num("count"))
      precondition(exact == 3)
      var document = SchemaDocument(database: database, lite: false)
      try document.append(rows)
      var html = Data()
      try document.render(progress: Progress(totalUnitCount: 1)) { html.append($0) }
      let markup = String(decoding: html, as: UTF8.self)
      precondition(Language.current.locale == ProcessInfo.processInfo.environment["SQLPIER_LANGUAGE"])
      for token in [L("schema.title"), "lang=\"\(Language.current.locale)\"", "pier_tool", "uq_tool",
        "港 &lt;tag&gt;&amp;", "href=\"#t1\"", "utf8mb4"] {
        precondition(markup.contains(token), "Missing schema output: \(token)")
      }
      for kind in StoredObject.Kind.allCases {
        let name = "pier_" + kind.rawValue.lowercased()
        let object = StoredObject(kind: kind, database: database, name: name, lite: false)
        guard let answer = data[kind.rawValue] as? Object else { exit(93) }
        precondition(answer.num("count") == answer.rows.count && !answer.flag("truncated"))
        let source = try object.source(answer)
        let draft = try object.draft(from: source.text)
        precondition(draft.contains(object.target))
        precondition(SQLScript(draft, lite: false).statements.count == 1)
        if kind.canRename {
          let renamed = try object.draft(from: source.text, rename: name + "_copy")
          precondition(renamed.contains(SQL.qualified(database, name + "_copy")))
        } else {
          precondition(draft.contains("-- DROP \(kind.rawValue)"))
        }
      }
      print("Desktop metadata OK", Language.current.locale, "5 definitions, drafts, counts, dictionary")
    } catch {
      print("Desktop metadata check failed", error.localizedDescription)
      exit(94)
    }
  }
#endif
