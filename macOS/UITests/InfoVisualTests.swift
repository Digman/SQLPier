#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    private func waitForInfo(_ condition: () -> Bool, line: UInt = #line) {
      let until = Date().addingTimeInterval(5)
      while !condition() && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
      precondition(condition(), "信息页超时", line: line)
    }

    func checkInfo(_ w: MainWindow, _ tab: QueryPane, _ folder: String) {
      guard backgroundTests, let ws = w.active, ws.current === tab, ws.profile.str("id") == "demo",
        ws.shape?.table == "orders" else { preconditionFailure("Missing info fixture") }
      let focus = w.window?.firstResponder, viewsExpanded = ws.tree.isItemExpanded(ws.nodes[1])
      let job = tab.job, selection = tab.grid.selectedRowIndexes, history = tab.history.count
      var timings = [Int](), requests = [String]()
      let original = ws.schemaSender
      SchemaStore.shared.invalidate(ws.profile.executionID, session: tab.session)
      defer { ws.schemaSender = original }
      ws.schemaSender = { request, reply in
        precondition(request.str("op") == "query" && request.str("id") == "demo")
        requests.append(request.str("sql"))
        RPC.send(request, reply)
      }
      for _ in 0..<6 {
        let start = DispatchTime.now().uptimeNanoseconds
        tab.showSection("classic.info")
        waitForInfo({ tab.previewActive && tab.preview.rows.count == 6 })
        timings.append(Int((DispatchTime.now().uptimeNanoseconds - start) / 1000))
        waitForInfo({ !tab.previewLoading })
        tab.showResult(0)
      }
      precondition(tab.job == job && tab.history.count == history && tab.grid.selectedRowIndexes == selection)
      print("QA info: cold µs", timings[0], "warm median µs", timings.dropFirst().sorted()[2], "reads", requests.count)
      precondition(requests.count == 2 && requests[0].contains("pragma_table_xinfo") && requests[1].contains("pragma_index_xinfo"))
      tab.showSection("classic.info")
      guard let pane = tab.infoPane else { preconditionFailure() }
      precondition(pane.data.errors.isEmpty && pane.data.indexes.isEmpty && pane.data.loaded == [.fields, .indexes])
      pane.toggle(.references)
      waitForInfo({ !tab.previewLoading })
      pane.toggle(.ddl)
      waitForInfo({ !tab.previewLoading })
      precondition(requests.count == 4 && pane.data.errors.isEmpty && pane.sql.string.hasPrefix("CREATE TABLE orders"))
      pane.toggle(.ddl)
      pane.toggle(.ddl)
      precondition(requests.count == 4 && !pane.sql.isEditable)
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      tab.preview.table.selectRowIndexes([0], byExtendingSelection: false)
      pane.copyDefinition(.fields, row: 0, to: board)
      precondition(board.string(forType: .string) == "id INTEGER PRIMARY KEY")
      pane.copyDefinition(.ddl, to: board)
      precondition(board.string(forType: .string) == pane.sql.string)
      let prior = menuTestWindow, generation = ws.refreshID
      menuTestWindow = w
      w.focus(.output)
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: w.window!.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
        isARepeat: false, keyCode: 15)!
      let buttons = pane.subviews.flatMap(\.subviews).compactMap { $0 as? Button }
        .filter { ["arrow.clockwise", "doc.on.doc", "tablecells"].contains($0.symbol) }
      precondition(buttons.count == 3 && buttons.allSatisfy {
        $0.style == .icon && $0.iconSize == 14 && $0.actionTint == Design.glyph
          && $0.frame.size == NSSize(width: 28, height: 28)
      })
      precondition(routeViewShortcut(event) && tab.previewLoading && pane.current)
      menuTestWindow = prior
      waitForInfo({ !tab.previewLoading })
      precondition(ws.refreshID == generation && tab.job == job && tab.history.count == history)
      precondition(requests.count == 8 && tab.infoPane === pane && pane.current)
      precondition(pane.expanded.contains(.ddl) && pane.expanded.contains(.references))
      precondition(tab.preview.table.selectedRow == 0)
      guard let orders = ws.selected, let customers = ws.nodes[0].children.first(where: { $0.title == "customers" }),
        let view = ws.nodes[1].children.first(where: { $0.title == "sales" }) else { preconditionFailure() }
      ws.tree.expandItem(ws.nodes[1])
      for node in [customers, orders, customers, view] {
        ws.tree.selectRowIndexes([ws.tree.row(forItem: node)], byExtendingSelection: false)
        tab.reconcilePreview()
      }
      waitForInfo({ !tab.previewLoading && tab.previewActive && tab.infoPane?.target.shape.view == true })
      precondition(requests.count == 9 && requests.last?.contains("'sales'") == true)
      tab.infoPane?.toggle(.ddl)
      waitForInfo({ !tab.previewLoading })
      precondition(requests.count == 10 && tab.infoPane?.data.ddl.hasPrefix("CREATE VIEW") == true)
      ws.tree.selectRowIndexes([ws.tree.row(forItem: orders)], byExtendingSelection: false)
      tab.reconcilePreview()
      waitForInfo({ !tab.previewLoading && tab.previewActive && tab.infoPane?.target.shape.table == "orders" })
      precondition(requests.count == 10)
      tab.findInPreview()
      tab.previewFind.search.stringValue = "details"
      tab.previewFind.update()
      precondition(tab.preview.table.selectedRow == 5 && tab.outputResponder === tab.preview.table)
      tab.previewFind.search.stringValue = ""
      tab.showResult(0)
      precondition(tab.preview.boxView.superview === tab.bottom && !tab.previewActive && tab.infoPane?.isHidden == true)
      tab.discardInfo()
      if !viewsExpanded { ws.tree.collapseItem(ws.nodes[1]) }
      w.window?.makeFirstResponder(focus)
      print("QA info: 5 revisits without SQL, expand once, refresh, selection and read-only DDL OK")
    }

    func checkMySQLInfo(_ ws: Workspace, _ tab: QueryPane, _ folder: String) {
      guard let shape = ws.shape, !shape.lite, !shape.view, let window = tab.window else { preconditionFailure() }
      let original = ws.schemaSender, appearance = window.appearance
      defer {
        tab.showResult(0)
        tab.discardInfo()
        ws.schemaSender = original
        window.appearance = appearance
      }
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      var fields: Object = ["columns": ["Field", "Type", "Collation", "Null", "Key", "Default", "Extra", "Privileges", "Comment"],
        "rows": [["id", "bigint unsigned", NSNull(), "NO", "PRI", NSNull(), "auto_increment", "", "Identifier"],
          ["title", "varchar(100)", "utf8mb4_bin", "YES", "MUL", NSNull(), "", "", "Item name"],
          ["created_at", "datetime", NSNull(), "NO", "", "CURRENT_TIMESTAMP", "", "", "Created"]] as Cells]
      let keys: Object = ["columns": ["Key_name", "Seq_in_index", "Column_name", "Non_unique", "Index_type", "Sub_part", "Collation"],
        "rows": [["PRIMARY", "1", "id", "0", "BTREE", NSNull(), "A"],
          ["ix_title_date", "2", "created_at", "1", "BTREE", NSNull(), "D"],
          ["ix_title_date", "1", "title", "1", "BTREE", "20", "A"]] as Cells]
      let definition = "CREATE TABLE \(SQL.ident(shape.table)) (\n  `id` bigint unsigned NOT NULL AUTO_INCREMENT,\n  `title` varchar(100) DEFAULT NULL,\n  `created_at` datetime NOT NULL,\n  PRIMARY KEY (`id`),\n  KEY `ix_title_date` (`title`(20),`created_at` DESC)\n) ENGINE=InnoDB;"
      var requests = [String](), delayed: PreviewReadQueue.Completion?
      var deny = false, hold = false
      ws.schemaSender = { request, reply in
        precondition(request.str("op") == "query" && request.num("revision") == 9 && !request.flag("confirmed"))
        let sql = request.str("sql")
        requests.append(sql)
        if sql == shape.query(0) { reply(.success(fields)) }
        else if sql == shape.query(1) {
          if hold { delayed = reply }
          else if deny { reply(.failure(PierError("Fixture permission denied"))) }
          else { reply(.success(keys)) }
        } else if sql == InfoSection.comment.query(shape) {
          reply(.success(["columns": ["TABLE_COMMENT"], "rows": [["Daily ledger"]]] as Object))
        } else if sql == shape.query(4) { delayed = reply }
        else if sql == InfoSection.references.query(shape) {
          reply(.success(["columns": ["CONSTRAINT_NAME", "COLUMN_NAME", "REFERENCED_TABLE_NAME", "REFERENCED_COLUMN_NAME", "ORDINAL_POSITION", "REFERENCED_TABLE_SCHEMA", "UPDATE_RULE", "DELETE_RULE"],
            "rows": [["fk_ledger", "id", "source", "id", "1", "sales", "CASCADE", "RESTRICT"]]] as Object))
        } else { preconditionFailure("Unexpected metadata request") }
      }
      let ddl: Object = ["columns": ["Table", "Create Table"], "rows": [[shape.table, definition]]]
      checkSharedSchema(ws.owner!)
      if ProcessInfo.processInfo.environment["SQLPIER_SCHEMA_BENCH"] == "1" {
        measureSchemaPages(ws, shape, fields: fields, keys: keys, ddl: ddl)
      }
      tab.showSection("classic.info", refresh: true)
      guard let pane = tab.infoPane else { preconditionFailure() }
      precondition(pane.current && requests.count == 3 && pane.data.comment == "Daily ledger")
      precondition(pane.data.indexes.count == 2 && pane.data.fields.count == 3 && tab.previewActive)
      let nullColumn = tab.preview.table.tableColumns[2]
      let headerFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
      precondition(nullColumn.width >= ceil((nullColumn.title as NSString).size(withAttributes: [.font: headerFont]).width) + 22)
      tab.preview.table.selectRowIndexes([2], byExtendingSelection: false)
      precondition(pane.related == [1])
      let menu = pane.menu(for: pane.indexes.table, row: 1, column: 0)!
      precondition(menu.items.contains { $0.identifier?.rawValue == "info.copyColumns" })
      let action = menu.items.first { $0.identifier?.rawValue == "structure.copyIndex" } as! CommandItem
      pane.copyDefinition(.indexes, row: 1, to: board)
      precondition(requests.count == 4 && delayed != nil)
      board.clearContents()
      board.setString("newer", forType: .string)
      delayed?(.success(ddl))
      delayed = nil
      precondition(board.string(forType: .string) == "newer")
      pane.copyDefinition(.indexes, row: 1, to: board)
      precondition(board.string(forType: .string) == "KEY `ix_title_date` (`title`(20),`created_at` DESC)")
      for theme in [NSAppearance.Name.aqua, .darkAqua] {
        window.appearance = NSAppearance(named: theme)
        pane.layoutSubtreeIfNeeded()
        snapshot(tab.bottom, theme == .aqua ? "info-light" : "info-dark", folder)
      }
      pane.toggle(.fields)
      precondition(!tab.previewActive && tab.outputResponder === pane.indexes.table)
      pane.toggle(.fields)
      precondition(tab.previewActive && tab.outputResponder === tab.preview.table)
      pane.toggle(.references)
      pane.toggle(.ddl)
      precondition(pane.data.references.count == 1 && requests.count == 5 && pane.sql.string == definition)
      pane.reveal(.ddl)
      snapshot(tab.bottom, "info-ddl", folder)
      ws.showStructure(4)
      guard let structure = ws.inspector else { preconditionFailure() }
      precondition(structure.ready && structure.text.string == definition && structure.copySQL.isEnabled)
      precondition(requests.count == 5)
      structure.dismiss()
      tab.showResult(0)
      precondition(action.available?() == false)
      tab.showSection("classic.info")
      precondition(tab.infoPane === pane && requests.count == 5)
      let changed = definition.replacingOccurrences(of: "varchar(100)", with: "varchar(200)")
      let updated: Object = ["columns": ["Table", "Create Table"], "rows": [[shape.table, changed]]]
      // A confirmed change from a second window must not tear down the
      // reader's visible panel. Hold the index response between sections.
      do {
        let other = MainWindow()
        other.window?.alphaValue = 0
        other.window?.ignoresMouseEvents = true
        let writer = Workspace(ws.profile, owner: other, restore: true)
        writer.database = shape.database
        writer.refreshID = ws.refreshID
        writer.newTab(sql: "SELECT 42")
        writer.schemaSender = { _, _ in preconditionFailure("Unexpected writer read") }
        other.workspaces.append(writer)
        other.activate(writer)
        defer {
          writer.stopBrowser()
          SchemaStore.shared.detach(writer)
          other.window?.orderOut(nil)
        }
        let grid = tab.preview, table = grid.table
        let range = NSRange(location: 7, length: 5)
        pane.sql.setSelectedRange(range)
        tab.findInPreview()
        let find = tab.previewFind
        find.search.stringValue = "varchar(100)"
        find.update()
        precondition(find.count.stringValue == "1 / 1" && table.selectedRow == 1)
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        let prior = grid.position, open = pane.expanded, loads = table.fullReloads, tree = ws.tree.fullReloads
        let before = requests.count, layouts = tab.resultLayoutCount
        var rows = fields.rows
        rows[1][1] = "varchar(200)"
        fields["rows"] = rows
        table.changedRows = []
        hold = true
        let sql = "ALTER TABLE \(shape.target) MODIFY COLUMN `title` VARCHAR(200);"
        writer.tableChanged(try! .alter(shape, sql: sql), from: writer.current!, reveal: false)
        precondition(tab.infoPane === pane && pane.current && tab.previewLoading && delayed != nil)
        precondition(grid.rows[1][1] as? String == "varchar(200)" && table.changedRows == [1])
        precondition(!find.isHidden && find.search.stringValue == "varchar(100)" && find.count.stringValue == "0")
        find.step(1)
        precondition(table.selectedRowIndexes == [0, 1])
        hold = false
        let indexes = delayed
        delayed = nil
        indexes?(.success(keys))
        precondition(delayed != nil)
        delayed?(.success(updated))
        delayed = nil
        precondition(pane.current && !tab.previewLoading && pane.expanded == open && pane.sql.string == changed)
        precondition(pane.sql.selectedRange() == range)
        precondition(table.fullReloads == loads && table.selectedRowIndexes == [0, 1] && grid.position.widths == prior.widths)
        precondition(ws.tree.fullReloads == tree && writer.current?.editor.string == "SELECT 42")
        precondition(requests.count == before + open.count + 1 && table.changedRows == [1])
        var names = [String]()
        let shared = SchemaStore.shared.reuseIndexNames(in: ws, table: shape.table, valid: { true }) { response in
          names = (try? response.get() as? Object)?.rows.compactMap { $0.first as? String } ?? []
        }
        precondition(shared && names == ["PRIMARY", "ix_title_date"])
        let priorReads = requests.count
        find.search.stringValue = "Revised"
        find.update(keepingSelection: true)
        precondition(find.count.stringValue == "0")
        rows[1][8] = "Revised"
        fields["rows"] = rows
        let noteSQL = sql.dropLast() + " COMMENT 'Revised';"
        let note = try! TableChange.alter(shape, sql: String(noteSQL), alteration: .comment)
        writer.tableChanged(note, from: writer.current!, reveal: false)
        precondition(requests.dropFirst(priorReads).elementsEqual([shape.query(0), InfoSection.comment.query(shape)!, shape.query(4)]))
        precondition(delayed != nil && grid.rows[1].contains { $0 as? String == "Revised" })
        let annotated = changed.replacingOccurrences(of: "varchar(200) DEFAULT NULL", with: "varchar(200) DEFAULT NULL COMMENT 'Revised'")
        let current: Object = ["columns": ["Table", "Create Table"], "rows": [[shape.table, annotated]]]
        delayed?(.success(current))
        delayed = nil
        precondition(table.fullReloads == loads && table.selectedRowIndexes == [0, 1])
        precondition(tab.resultLayoutCount == layouts)
        precondition(find.count.stringValue.hasSuffix("/ 1"))
        find.step(1)
        precondition(table.selectedRowIndexes == [1])
        find.search.stringValue = ""
        find.isHidden = true
        tab.layoutRegions()
        table.changedRows = nil
        // Subsequent permission and receipt cases intentionally load just
        // fields, indexes and the comment. An expanded DDL also needs a reply.
        pane.toggle(.ddl)
        pane.toggle(.references)
        precondition(pane.expanded == [.fields, .indexes])
        ws.showStructure(4)
        let visible = ws.inspector!
        precondition(visible.ready && visible.text.string == annotated)
        visible.text.setSelectedRange(range)
        let issued = requests.count
        var sharedDefinition = false
        writer.tableChanged(try! .alter(shape, sql: sql), from: writer.current!, reveal: false) {
          writer.readPart(.ddl, shape: shape, sql: shape.query(4)) { response in
            if case .success = response { sharedDefinition = true }
          }
        }
        precondition(!visible.ready && !visible.copySQL.isEnabled && visible.text.string == annotated)
        precondition(delayed != nil && requests.count == issued + 1)
        delayed?(.success(updated))
        delayed = nil
        precondition(sharedDefinition && visible.ready && visible.text.string == changed && visible.text.selectedRange() == range)
      }
      let refreshed = ws.inspector!
      refreshed.refresh()
      precondition(tab.infoPane == nil && delayed != nil && !refreshed.copySQL.isEnabled)
      delayed?(.success(updated))
      delayed = nil
      precondition(refreshed.text.string == changed)
      refreshed.dismiss()
      ws.showStructure(4)
      let reopened = ws.inspector!
      precondition(reopened.ready && reopened.text.string == changed && delayed == nil)
      ws.display(ws.page(for: tab)!)
      tab.showSection("classic.info", refresh: true)
      precondition(!reopened.ready && !reopened.copySQL.isEnabled && reopened.text.string.isEmpty)
      reopened.dismiss()
      // DDL 与字段共享一次在途读取。切走后刷新信息，再到达的旧定义不能进入编辑模型。
      ws.showStructure(4)
      let editing = ws.inspector!
      let initial = delayed
      delayed = nil
      ws.showStructure(0)
      precondition(ws.inspector === editing && editing.grid.table.window != nil)
      precondition(editing.ready && initial != nil && delayed == nil && !editing.copySQL.isEnabled)
      ws.display(ws.page(for: tab)!)
      tab.showSection("classic.info", refresh: true)
      initial?(.success(ddl))
      editing.panel.displayTool()
      precondition(!editing.acceptsInlineInput && !editing.copySQL.isEnabled && delayed != nil)
      delayed?(.success(updated))
      delayed = nil
      precondition(editing.acceptsInlineInput && editing.copySQL.isEnabled)
      ws.showStructure(4)
      precondition(editing.ready && editing.text.string == changed && delayed == nil)
      editing.dismiss()
      hold = true
      tab.showSection("classic.info", refresh: true)
      precondition(tab.previewActive && tab.previewLoading && delayed != nil)
      hold = false
      deny = true
      tab.showSection("classic.info", refresh: true)
      let newer = tab.infoPane!
      delayed?(.success(keys))
      delayed = nil
      precondition(!tab.previewLoading && newer.data.errors[.indexes] != nil && !newer.data.loaded.contains(.indexes))
      precondition(tab.previewActive && newer.data.comment == "Daily ledger" && newer.data.indexes.isEmpty)
      print("QA info: MySQL metadata, ordered composite index, selection, stale copy and partial permission failure OK")

      // 写入标签只接收合成回执；读标签在批次结束前看到的是旧字段。
      tab.showResult(0)
      deny = false
      let readerPage = ws.selectedPage!
      ws.newTab(title: "Writer")
      let writerPage = ws.selectedPage!, writer = writerPage.tab
      var calls = [String](), receipt: PreviewReadQueue.Completion?
      writer.sendSubmission = { request, reply in
        calls.append(request.str("op"))
        if request.str("op") == "start" { reply(.failure(PierError("dropped"))) }
        else { precondition(request.str("op") == "receipt"); receipt = reply }
      }
      let before = requests.count, paste = board.changeCount
      writer.runSQL("ALTER TABLE \(shape.target) ADD COLUMN amount INT", origin: .editor)
      precondition(tab.infoPane == nil && requests.count == before && calls == ["start", "receipt"])
      ws.display(readerPage)
      tab.showSection("classic.info")
      let uncertain = tab.infoPane!
      precondition(uncertain.data.fields.count == 3 && requests.count == before + 3)
      receipt?(.failure(PierError("offline")))
      precondition(writer.missingReceipt && !uncertain.current && tab.previewLoading)
      waitForInfo({ !tab.previewLoading && tab.previewActive })
      ws.display(writerPage)
      writer.showSection("classic.info")
      let own = writer.infoPane!
      precondition(own.current && requests.count == before + 9)
      writer.checkExecutionStatus()
      receipt?(.failure(PierError("offline")))
      precondition(!own.current && writer.statusUnknown && writer.previewLoading && tab.infoPane == nil)
      waitForInfo({ !writer.previewLoading && writer.previewActive })
      precondition(writer.summary.stringValue == L("query.receiptMissing") && writer.checkStatus.isEnabled)
      precondition(requests.count == before + 12)
      writer.checkExecutionStatus()
      // 模拟已在途的首屏，避免为测试任务向后台请求页面。
      writer.pageLoading = true
      receipt?(.success(["job": "fixture", "lease": "fixture"]))
      writer.pageLoading = false
      precondition(writer.running && !writer.missingReceipt)
      hold = true
      ws.display(readerPage)
      waitForInfo({ delayed != nil && tab.previewActive })
      let old = tab.infoPane!
      precondition(old.data.fields.count == 3 && requests.count == before + 14)
      old.copyDefinition(.ddl, to: board)
      fields["rows"] = fields.rows + [["amount", "int", NSNull(), "YES", "", NSNull(), "", "", "Amount"]]
      let finished: Object = ["done": true, "sets": 1, "error": NSNull(), "rows": Cells()]
      writer.showPage(finished)
      precondition(!old.current && tab.previewLoading && !tab.previewActive)
      hold = false
      delayed?(.success(keys))
      delayed = nil
      waitForInfo({ !tab.previewLoading })
      let fresh = tab.infoPane!
      precondition(fresh.current && fresh.data.fields.count == 4 && tab.preview.rows.last?[0] as? String == "amount")
      precondition(fresh.data.indexes.count == 2 && old.data.indexes.isEmpty && board.changeCount == paste)
      writer.showPage(finished)
      precondition(tab.infoPane === fresh && requests.count == before + 17 && !tab.previewLoading)
      precondition(calls == ["start", "receipt", "receipt", "receipt"] && writer.history.count == 1)
      ws.workPages.removeAll { $0 === writerPage }
      ws.refreshPageStrip()
      print("QA info: same-tab and cross-tab invalidation, recovered receipt, late index, no SQL replay OK")

      ws.newTab(title: "Reader")
      let query = ws.current!
      calls.removeAll()
      query.sendSubmission = writer.sendSubmission
      query.runSQL("SELECT 1", origin: .editor)
      receipt?(.failure(PierError("offline")))
      hold = true
      query.showSection("classic.info")
      precondition(query.previewLoading && delayed != nil)
      query.checkExecutionStatus()
      delayed?(.success(keys))
      delayed = nil
      hold = false
      receipt?(.failure(PierError("offline")))
      waitForInfo({ !query.previewLoading && query.previewActive })
      precondition(query.infoPane?.data.indexes.count == 2 && query.missingReceipt)
      precondition(calls == ["start", "receipt", "receipt"] && tab.infoPane == nil && !fresh.current)
      let resumedReads = requests.count
      ws.display(readerPage)
      ws.workPages.removeAll { $0.tab === query }
      ws.refreshPageStrip()
      waitForInfo({ tab.infoPane?.current == true && !tab.previewLoading })
      precondition(tab.infoPane?.data.fields.count == 4 && ws.tabs.count == 1 && requests.count == resumedReads)
      print("QA info: metadata resumed after lost read-only receipt, sibling cache preserved OK")
      checkInfoAfterDismissal(ws, tab, shape)
    }

    private func checkInfoAfterDismissal(_ ws: Workspace, _ tab: QueryPane, _ shape: TableShape) {
      let metadata = ws.schemaSender!
      let change = try! TableChange.alter(shape, sql: "ALTER TABLE \(shape.target) ADD COLUMN `extra` INT;")
      let closes = pendingCloses
      for released in [true, false] {
        var calls = [String](), completion: PreviewReadQueue.Completion?
        ws.schemaSender = { request, reply in
          let op = request.str("op")
          if op == "query" { metadata(request, reply); return }
          calls.append(op)
          switch op {
          case "start":
            precondition(request.str("sql") == change.sql)
            reply(.success(["job": "schema", "lease": "private"]))
          case "page":
            if calls.count == 2 { reply(.failure(PierError("offline"))) }
            else { completion = reply }
          case "close": reply(.success(released))
          default: preconditionFailure()
          }
        }
        respondToAlert(false)
        TableTarget(ws).submit(change, rejected: { _ in preconditionFailure() })
        waitForInfo({ ws.tableWrite == nil && completion != nil && tab.previewActive && !tab.previewLoading })
        let earlier = tab.infoPane!
        precondition(calls == ["start", "page", "page"] && pendingCloses == closes + 1)
        if released { completion?(.success(["done": true])) }
        else { completion?(.failure(PierError("offline"))) }
        precondition(!earlier.current && calls == ["start", "page", "page", "close"] && pendingCloses == closes)
        waitForInfo({ !tab.previewLoading && tab.previewActive })
        let after = tab.infoPane!
        tab.showResult(0)
        tab.showSection("classic.info")
        precondition(tab.previewActive && (tab.infoPane === after) == released)
      }
      ws.schemaSender = metadata
      print("QA info: dismissed schema receipt, cleanup completion and unknown result OK")
    }
  }
#endif
