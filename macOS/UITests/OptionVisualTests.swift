#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func sampleCatalogRows() -> Cells {
      let rows: Cells = [
        ["engine", "InnoDB", "DEFAULT", NSNull()],
        ["engine", "MyISAM", "YES", NSNull()],
        ["encoding", "utf8mb4", "utf8mb4_unicode_ci", "Yes"],
        ["encoding", "utf8mb4", "utf8mb4_bin", ""],
        ["encoding", "utf8mb4", "utf8mb4_general_ci", ""],
        ["encoding", "latin1", "latin1_swedish_ci", "Yes"],
        ["encoding", "latin1", "latin1_bin", ""],
        ["database", "utf8mb4", "utf8mb4_unicode_ci", NSNull()],
      ]
      return rows
    }
    func sampleCatalog() -> MySQLCatalog {
      try! MySQLCatalog(rows: sampleCatalogRows())
    }
    func checkTableOptions(_ form: TableDesigner, _ folder: String) {
      form.installOptions(sampleCatalog())
      form.select(1)
      let options = form.options
      let encoding = options.encoding
      precondition(encoding.charset.isEnabled && !encoding.collation.isEnabled)
      encoding.charset.selectItem(withTitle: "latin1")
      encoding.selectCharset()
      precondition(!encoding.collation.itemTitles.contains("utf8mb4_bin"))
      encoding.collation.selectItem(withTitle: "latin1_bin")
      encoding.selectCollation()
      precondition(form.preview.string.contains("DEFAULT CHARACTER SET latin1 COLLATE latin1_bin"))
      encoding.charset.selectItem(withTitle: "utf8mb4")
      encoding.selectCharset()
      precondition(
        !form.preview.string.contains("latin1")
          && !encoding.collation.itemTitles.contains("latin1_bin"))
      encoding.collation.selectItem(withTitle: "utf8mb4_unicode_ci")
      encoding.selectCollation()
      options.engine.selectItem(withTitle: "InnoDB")
      options.engineChanged()
      form.columnSet.charset.selectItem(withTitle: "utf8mb4")
      form.columnSet.selectCharset()
      form.columnSet.collation.selectItem(withTitle: "utf8mb4_bin")
      form.columnSet.selectCollation()
      form.fieldNote.stringValue = "Product name"
      form.saveColumnOptions()
      precondition(
        form.preview.string.contains(
          "`title` VARCHAR(150) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL COMMENT 'Product name'"
        ))
      form.tabs.selectedSegment = 1
      form.chooseSection()
      options.format.selectItem(withTitle: "COMPRESSED")
      options.engine.selectItem(at: 0)
      options.engineChanged()
      precondition(options.value.engine.isEmpty && options.value.format == "COMPRESSED")
      options.engine.selectItem(withTitle: "InnoDB")
      options.engineChanged()
      precondition(options.value.format == "COMPRESSED")
      options.engine.selectItem(withTitle: "MyISAM")
      options.engineChanged()
      precondition(
        options.value.format.isEmpty && !options.format.itemTitles.contains("COMPRESSED"))
      options.format.selectItem(withTitle: "DYNAMIC")
      options.engine.selectItem(withTitle: "InnoDB")
      options.engineChanged()
      precondition(options.value.format == "DYNAMIC")
      options.comment.stringValue = "Product catalog"
      options.format.selectItem(withTitle: "DYNAMIC")
      options.nextID.stringValue = "10001"
      options.change()
      precondition(
        form.apply.isEnabled
          && form.preview.string.contains(
            "ROW_FORMAT=DYNAMIC COMMENT='Product catalog' AUTO_INCREMENT=10001")
      )
      for (name, theme) in [
        ("table-options", NSAppearance.Name.aqua), ("table-options-dark", .darkAqua),
      ] {
        form.panel.appearance = NSAppearance(named: theme)
        snapshot(form.body, name, folder)
      }
      form.fields[0].automatic = false
      form.refresh()
      precondition(form.apply.isEnabled && !form.preview.string.contains("AUTO_INCREMENT"))
      form.fields[0].automatic = true
      form.refresh()
      precondition(form.apply.isEnabled && form.preview.string.contains("AUTO_INCREMENT=10001"))
      options.nextID.stringValue = "-1"
      options.change()
      precondition(!form.apply.isEnabled)
      options.nextID.stringValue = "10001"
      form.panel.appearance = NSAppearance(named: .aqua)
      form.tabs.selectedSegment = 0
      form.chooseSection()
      form.select(1)
      precondition(form.apply.isEnabled && form.columnSet.value.collation == "utf8mb4_bin")
      snapshot(form.body, "designer", folder)
      form.select(3)
      let readOnly = TableOptionControls()
      let existing = options.value
      readOnly.configure(sampleCatalog(), existing: existing, editable: false)
      let controls: [NSControl] = [
        readOnly.engine, readOnly.encoding.charset, readOnly.encoding.collation, readOnly.convert,
        readOnly.comment, readOnly.format, readOnly.nextID, readOnly.checksum, readOnly.delayed,
        readOnly.minimum, readOnly.maximum, readOnly.average,
      ]
      precondition(readOnly.value == existing && controls.allSatisfy { !$0.isEnabled })
      print(
        "QA: read-only table options preserve metadata and disable all edits. Engine reselect and format compatibility OK"
      )
      print(
        "QA: live table and column encoding controls, no cross-charset leak, numeric validation and option state OK"
      )
    }

    func checkOptionRecovery(_ owner: MainWindow) {
      let ws = Workspace(
        [
          "database": "shop", "id": "option-sample", "host": "127.0.0.1", "revision": 6,
          "mode": "Manual",
        ],
        owner: owner, restore: true)
      typealias Reply = (Result<Any, Error>) -> Void
      var queue: [Reply] = []
      var queries: [String] = []
      ws.catalogSender = { request, callback in
        precondition(
          request.str("op") == "query" && request.str("id") == "option-sample"
            && request.num("revision") == 6)
        queries.append(request.str("sql"))
        queue.append(callback)
      }
      defer { ws.catalogSender = nil }
      let options: Object = ["rows": sampleCatalogRows()]
      let host = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 1010, height: 670),
        styleMask: [.titled], backing: .buffered, defer: false)
      host.isReleasedWhenClosed = false
      let form = TableDesigner(database: "shop", lite: false)
      form.tableName.stringValue = "draft"
      form.fields[1] = ColumnDraft(name: "note", type: "VARCHAR(88)", comment: "Keep this")
      form.reload(1)
      host.beginSheet(form.panel)
      form.loadOptions(ws)
      precondition(queries.last == MySQLCatalog.query("shop"))
      queue.removeFirst()(.failure(PierError("offline")))
      precondition(!form.retry.isHidden && !form.options.encoding.charset.isEnabled)
      precondition(form.tableName.frame.maxX < form.target.frame.minX)
      precondition(form.target.frame.maxX < form.retry.frame.minX)
      form.retry.performAction()
      queue.removeFirst()(.success(["rows": sampleCatalogRows(), "truncated": true]))
      precondition(!form.retry.isHidden && form.options.server == nil)
      form.retry.performAction()
      let stale = queue.removeFirst()
      form.loadOptions(ws)
      queue.removeFirst()(.success(options))
      form.options.encoding.charset.selectItem(withTitle: "latin1")
      form.options.encoding.selectCharset()
      stale(.failure(PierError("stale")))
      precondition(
        form.retry.isHidden && form.optionError == nil && form.apply.isEnabled
          && form.preview.string.contains("CHARACTER SET latin1")
          && form.preview.string.contains("VARCHAR(88)")
          && form.preview.string.contains("Keep this"))
      host.endSheet(form.panel)
      let shape = TableShape(database: "shop", table: "orders", lite: false, view: false)
      let column = ColumnDesigner(shape: shape, columns: ["id"])
      host.contentView = column.root
      column.name.stringValue = "priority"
      column.type.stringValue = "VARCHAR(48)"
      column.comment.stringValue = "Unsent"
      column.load(ws)
      queue.removeFirst()(.success(["rows": sampleCatalogRows(), "error": "offline"]))
      precondition(
        !column.retry.isHidden && column.server == nil && !column.encoding.charset.isEnabled)
      column.retry.performAction()
      queue.removeFirst()(.success(options))
      precondition(
        column.encoding.charset.isEnabled && column.retry.isHidden
          && column.preview.string.contains("priority") && column.preview.string.contains("Unsent"))
      let reader = OptionReader()
      var changed = false
      reader.load(ws, table: shape) { response in
        if case .failure(let error) = response {
          changed = error.localizedDescription == L("structure.changed")
        }
      }
      queue.removeFirst()(.success(options))
      precondition(queries.last == TableOptions.query(shape))
      ws.database = "elsewhere"
      queue.removeFirst()(
        .success(["rows": [["InnoDB", "utf8mb4", "utf8mb4_bin", "Dynamic", "5", "", ""]]]))
      precondition(changed && queue.isEmpty)
      host.orderOut(nil)
      print(
        "QA: interrupted, truncated, retried, superseded and wrong-database option reads. Table and column drafts intact OK"
      )
    }
  }
#endif
