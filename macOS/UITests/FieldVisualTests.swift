#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    private func checkDecimalShortcut() {
      let owner = MainWindow()
      defer { owner.window?.orderOut(nil) }
      let profile: Object = ["id": UUID().uuidString, "name": "Fixture", "revision": 1,
        "mode": "Manual", "database": "db"]
      let ws = Workspace(profile, owner: owner, restore: true)
      ws.catalogSender = { _, _ in preconditionFailure("Unexpected catalog fetch") }
      ws.database = "db"
      ws.newTab(sql: "")
      owner.workspaces.append(ws)
      owner.activate(ws)
      let tab = ws.current!
      tab.sendSubmission = { _, _ in preconditionFailure("A draft must not execute") }
      tab.tableName = "items"
      tab.job = "offline"
      tab.cols = ["id", "price"]
      tab.fields = [["id", "bigint", "NO", "PRI", NSNull(), ""], ["price", "decimal(18,2)", "NO", "", NSNull(), ""]]
      tab.pk = [0]
      tab.tableResult = true
      tab.typedPage = true
      tab.rows = [["1", "12.00"]]
      tab.display = tab.rows
      tab.inspect(row: 0, column: 1)
      let viewer = tab.fieldSheet!
      let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: viewer.panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
        isARepeat: false, keyCode: 36)!
      for text in ["12", "12.0", "12.000"] {
        viewer.replace(.text(text))
        precondition(!viewer.apply.isEnabled && viewer.dirty && viewer.value == .text(text))
        precondition(viewer.panel.performKeyEquivalent(with: key))
        let labels = viewer.previous.superview!.subviews.compactMap { $0 as? NSTextField }
        precondition(labels.contains { $0.stringValue.contains(L("row.noChange")) && $0.textColor != .systemRed })
        precondition(ws.current === tab && viewer.panel.presented)
      }
      viewer.replace(.text("12.01"))
      precondition(viewer.apply.isEnabled && viewer.panel.performKeyEquivalent(with: key))
      let draft = ws.current!
      precondition(!viewer.panel.presented && draft !== tab && !draft.running && draft.job.isEmpty)
      precondition(draft.editor.string.contains("SET `price` = 12.01"))
      print("QA: decimal shortcut ignores equal values and opens one changed draft OK")
    }

    func checkFields(
      _ w: MainWindow, _ folder: String, original: QueryPane, _ phase: Int = -3, _ attempt: Int = 0
    ) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
        func retry() {
          guard attempt < 70 else {
            print("Field window timeout", phase)
            exit(133)
          }
          self.checkFields(w, folder, original: original, phase, attempt + 1)
        }
        func next() { self.checkFields(w, folder, original: original, phase + 1) }
        guard let ws = w.active, let tab = ws.current else { exit(134) }
        switch phase {
        case -3:
          guard ws.nodes.count >= 2,
            let view = ws.nodes[1].children.first(where: { $0.title == "sales" }),
            let group = ws.selectedDB?.children.dropFirst().first
          else { return retry() }
          ws.tree.expandItem(group)
          let n = ws.tree.row(forItem: view)
          guard n >= 0 else { return retry() }
          ws.activateObject(at: n)
        case -2:
          guard tab === original, tab.previewActive, tab.tableSnapshot?.request.shape.view == true
          else { return retry() }
          let job = tab.job
          let history = tab.history
          let number = tab.requestNumber
          let row = tab.display.first.map { $0.map(cellText) }
          ws.browseSelection()
          precondition(tab.requestNumber == number && tab.previewActive)
          tab.showResult(tab.set)
          precondition(
            tab.job == job && tab.history == history
              && tab.display.first.map { $0.map(cellText) } == row)
          ws.browseSelection()
          precondition(tab.previewActive && tab.tableBar.request?.offset == 0)
          tab.showResult(tab.set)
          ws.openSelected(separate: true)
        case -1:
          if tab.isTablePage {
            guard tab.previewActive, let snapshot = tab.tableSnapshot else { return retry() }
            precondition(tab !== original && tab.top.isHidden && tab.resultBand.isHidden)
            precondition(!tab.acceptsEditorCommands && tab.mode == "classic.table_data")
            precondition(tab.editor.string.isEmpty && tab.job.isEmpty && snapshot.request.shape.view)
            precondition(SQL.sameName(snapshot.request.shape.table, "sales"))
            let session = tab.session
            ws.togglePin()
            precondition(ws.pagePinned && ws.pageIndex == 0)
            ws.togglePin()
            ws.closeCurrent()
            precondition(ws.current === original && ws.canReopenPage)
            ws.reopenLastPage()
            guard let restored = ws.current, restored.isTablePage else { exit(134) }
            precondition(restored.session != session && restored.job.isEmpty && restored.isView)
            ws.closeCurrent()
            ws.openTableResult(snapshot.request.shape)
            return retry()
          }
          guard tab !== original, tab.canUseGrid, tab.tableName == "sales", !tab.fields.isEmpty
          else { return retry() }
          precondition(tab.isView && FieldSelection(tab: tab, row: 0, column: 0)?.edit == nil)
          ws.closeCurrent()
          precondition(ws.current === original)
          print("QA: object activation opens read-only view contents OK")
        case 0:
          guard let detail = FieldSelection(tab: original, row: 0, column: 5) else {
            return retry()
          }
          self.checkDecimalShortcut()
          precondition(detail.edit == nil && original.typedPage)
          original.inspect(row: 0, column: 5)
        case 1:
          guard let viewer = original.fieldSheet else { return retry() }
          precondition(!viewer.text.isEditable && viewer.apply.isHidden && !viewer.open.isEnabled)
          precondition(viewer.text.string.contains("verified"))
          viewer.show(.json)
          self.checkFieldActions(viewer)
          self.snapshot(viewer.root, "field-read", folder)
          viewer.cancel()
        case 2:
          guard original.fieldSheet == nil, w.window?.attachedSheet == nil else { return retry() }
          guard let item = ws.nodes.first?.children.first(where: { $0.title == "orders" }) else {
            exit(135)
          }
          ws.tree.selectRowIndexes([ws.tree.row(forItem: item)], byExtendingSelection: false)
          ws.openSelected(separate: true)
        case 3:
          if tab.isTablePage {
            guard tab.previewActive, let snapshot = tab.tableSnapshot, !tab.previewLoading else { return retry() }
            precondition(tab !== original && tab.gridEditing.visible && tab.gridEditing.browsing)
            precondition(snapshot.typed && snapshot.columns.count == 6 && !snapshot.fields.isEmpty)
            precondition(tab.gridEditing.ready && !tab.isView && tab.editor.string.isEmpty)
            precondition(!ws.pagePinned && tab.job.isEmpty)
            if snapshot.request.offset == 0 {
              tab.showSection("classic.table_data", refresh: true, offset: 1000)
              return retry()
            }
            precondition(snapshot.request.offset == 1000 && !snapshot.rows.isEmpty)
            if let sales = ws.nodes[1].children.first(where: { $0.title == "sales" }),
              ws.tree.row(forItem: sales) >= 0 {
              ws.tree.selectRowIndexes([ws.tree.row(forItem: sales)], byExtendingSelection: false)
              precondition(ws.shape?.table == "sales" && ws.browserShape?.table == "orders")
              precondition(tab.tableBar.isCurrent(snapshot.request))
              let sender = ws.schemaSender
              var copied = ""
              ws.schemaSender = { request, _ in copied = request.str("sql") }
              let copy = ws.tabMenu(tab).items.first { $0.identifier?.rawValue == "structure.copy" } as! CommandItem
              copy.invoke()
              ws.schemaSender = sender
              precondition(copied == snapshot.request.shape.query(4))
            }
            self.snapshot(ws.right, "table-browser-page", folder)
            let prior = self.menuTestWindow, number = tab.requestNumber, generation = ws.refreshID
            self.menuTestWindow = w
            w.focus(.output)
            precondition(tab.canRefreshView && !w.editorHasFocus)
            Shortcuts.shared.invoke(Shortcuts.refreshView)
            self.menuTestWindow = prior
            precondition(tab.requestNumber == number + 1 && tab.previewLoading && tab.job.isEmpty)
            precondition(ws.refreshID == generation && tab.browserShape?.table == "orders")
            self.waitForLayout("dedicated table refresh") { !tab.previewLoading && tab.previewActive } then: {
              precondition(tab.tableSnapshot?.request == snapshot.request && tab.job.isEmpty)
              ws.closeCurrent()
              precondition(ws.current === original)
              ws.openTableResult(snapshot.request.shape)
              retry()
            }
            return
          }
          guard tab !== original, tab.tableName == "orders", !tab.running, !tab.fields.isEmpty,
            tab.canUseGrid, tab.typedPage
          else { return retry() }
          guard tab.pk == [0], tab.cols.count == 6 else { exit(136) }
          tab.typedPage = false
          precondition(FieldSelection(tab: tab, row: 0, column: 5)?.edit == nil)
          tab.typedPage = true
          precondition(tab.rows[0][0] is SQLiteNumber)
          let keys = tab.pk
          tab.pk = []
          precondition(FieldSelection(tab: tab, row: 0, column: 5)?.edit == nil)
          tab.pk = keys
          tab.isView = true
          precondition(FieldSelection(tab: tab, row: 0, column: 5)?.edit == nil)
          tab.isView = false
          tab.grid.selectRowIndexes([0], byExtendingSelection: false)
          tab.grid.cellColumns = [5]
          let menu = tab.rowMenu(0, 5)
          guard
            let inspect = menu.items.first(where: { $0.title == L("ui.inspect_field") })
              as? CommandItem
          else { exit(137) }
          inspect.invoke()
        case 4:
          guard let viewer = tab.fieldSheet else { return retry() }
          precondition(
            viewer.selection.edit != nil && viewer.selection.column == 5
              && viewer.selection.name == "details")
          precondition(!viewer.dirty && !viewer.apply.isEnabled && viewer.text.isEditable)
          let source = viewer.value
          viewer.show(.json)
          precondition(viewer.text.string.contains("\n") && viewer.value == source)
          viewer.search.stringValue = "verified"
          viewer.find()
          precondition(viewer.text.selectedRange().length == 8)
          viewer.show(.text)
          viewer.convert("ui.base64_encode")
          precondition(viewer.text.string == source.data.base64EncodedString() && !viewer.dirty)
          viewer.show(.text)
          viewer.convert("ui.unicode_decode")
          precondition(!viewer.dirty && !viewer.text.isEditable && viewer.value == source)
          viewer.show(.text)
          viewer.move(-1)
          precondition(viewer.selection.name == "status")
          viewer.move(1)
          precondition(viewer.selection.name == "details" && viewer.nullButton.isEnabled)
          viewer.nullButton.performClick(nil)
          precondition(viewer.value == .null && viewer.dirty && !viewer.text.isEditable)
          viewer.nullButton.performClick(nil)
          precondition(viewer.value == source && !viewer.dirty)
          let escaped = #"{"message":"\u6210\u529f","detail":{"description":"\u6b63\u5e38"}}"#
          viewer.replace(.text(escaped))
          viewer.show(.json)
          let before = viewer.text.string
          precondition(before.contains(#"\u6210"#) && viewer.apply.isEnabled)
          viewer.convert("ui.unicode_decode")
          let decoded = viewer.text.string
          precondition(decoded.contains("\n  \"message\": \"成功\"") && decoded.contains("正常"))
          precondition(!viewer.text.isEditable && !viewer.apply.isEnabled && !viewer.nullButton.isEnabled)
          precondition(!viewer.open.isEnabled && viewer.copy.isEnabled && viewer.value == .text(escaped))
          let key = (decoded as NSString).range(of: "message")
          precondition(viewer.text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: key.location,
            effectiveRange: nil) as? NSColor == Design.keyword)
          viewer.preview()
          precondition(viewer.panel.presented && viewer.dirty && viewer.selection.value == source)
          viewer.show(.json)
          precondition(viewer.text.string == before && viewer.text.isEditable && viewer.apply.isEnabled)
          viewer.show(.text)
          precondition(viewer.text.string == escaped)
          let json =
            #"{"order_id":10241,"customer":"林青","region":"香港","items":[{"sku":"J-018","name":"手冲咖啡壶","price":129.90,"qty":1},{"sku":"M-042","name":"白瓷杯","price":55.00,"qty":2}],"payment":{"currency":"HKD","paid":true,"reference":123456789012345678901234567890},"note":null}"#
          viewer.replace(.text(json))
          viewer.show(.json)
          precondition(
            viewer.dirty && viewer.apply.isEnabled && viewer.text.string.contains("129.90"))
          self.checkFieldActions(viewer)
          viewer.panel.setContentSize(NSSize(width: 880, height: 616))
          for (key, mode) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            viewer.panel.appearance = NSAppearance(named: mode)
            self.snapshot(viewer.root, "field-json-" + key, folder)
          }
          viewer.panel.appearance = NSAppearance(named: .aqua)
          viewer.show(.hex)
          self.snapshot(viewer.root, "field-hex", folder)
          self.respondToAlert(false)
          viewer.cancel()
          precondition(tab.fieldSheet === viewer && viewer.value == .text(json))
          guard let icon = NSApp.applicationIconImage.tiffRepresentation else { exit(138) }
          viewer.replace(.binary(icon))
          viewer.show(.image)
          precondition(
            !viewer.picture.isHidden && viewer.image.image != nil && viewer.value.data == icon)
          self.snapshot(viewer.root, "field-image", folder)
          viewer.show(.hex)
          if icon.count > FieldCodec.hexPage {
            viewer.page(1)
            precondition(viewer.text.string.hasPrefix("00004000"))
          }
          viewer.replace(.text("中文与 English · O'Neil"))
          tab.generation += 1
          viewer.preview()
          precondition(ws.current === tab && viewer.panel.presented && viewer.panel.sheetParent == nil)
          tab.generation -= 1
          viewer.preview()
          guard let draft = ws.current else { exit(139) }
          precondition(draft !== tab && draft.changed && !draft.running && draft.job.isEmpty)
          precondition(
            draft.editor.string.contains("`details` = '中文与 English · O''Neil'")
              && draft.editor.string.contains("WHERE `id` = ")
              && draft.editor.string.contains(" AND `details` = ")
              && draft.editor.string.contains("typeof(`id`) = 'integer'"))
        case 5:
          guard w.window?.attachedSheet == nil else { return retry() }
          tab.changed = false
          ws.closeCurrent()
          precondition(ws.current?.tableName == "orders")
          self.checkRows(w, folder) {
            if ws.current?.closeRisk.mayRollback == true { self.respondToAlert(true) }
            ws.closeCurrent()
            precondition(ws.current === original)
            print(
              "QA: field JSON/hex/image, Unicode, find, copy preview, NULL, read-only, stale result, cancel, guarded draft and row-menu dispatch OK"
            )
            self.checkLargeFields(w, folder) { self.checkComparison(w, folder) }
          }
          return
        default: exit(140)
        }
        next()
      }
    }
  }
#endif
