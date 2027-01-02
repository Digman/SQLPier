#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// Synthetic profile, explicit mock transport for every query and write.
    /// 传输测试仅读取私有目录里的合成文件，SQL 不发往服务。
    func checkSchemaTools(_ folder: String) {
      guard backgroundTests else { return }
      let owner = MainWindow()
      guard let window = owner.window else { preconditionFailure() }
      let prior = NSApp.keyWindow
      let originalTheme = Preferences.theme
      let density = Int(Preferences.rows)
      windows.append(owner)
      defer {
        Preferences.chooseTheme(originalTheme)
        Preferences.chooseRows(density)
        windows.removeAll { $0 === owner }
        window.orderOut(nil)
        prior?.makeKeyAndOrderFront(nil)
      }
      window.alphaValue = 0
      window.ignoresMouseEvents = true
      window.setContentSize(.init(width: 1024, height: 680))
      let profile: Object = [
        "id": UUID().uuidString, "revision": 5, "name": "Studio",
        "sqlite": "/fixture/isolated.sqlite", "mode": "Manual", "database": "main",
      ]
      let ws = Workspace(profile, owner: owner, restore: true)
      ws.database = "main"
      ws.newTab(sql: "SELECT 1;")
      owner.workspaces.append(ws)
      owner.activate(ws)
      window.makeKeyAndOrderFront(nil)
      window.contentView?.layoutSubtreeIfNeeded()
      guard let tab = ws.current else { preconditionFailure() }
      let source = TableTarget(ws)
      let model = TableShape(database: "main", table: "records", lite: true, view: false)
      var starts: [Object] = []
      var respond: ((Result<Any, Error>) -> Void)?
      var changeRejected = false
      var names = ["orders"]
      var itemSaved = false
      ws.catalogSender = { request, done in
        switch request.str("op") {
        case "start":
          precondition(!request.flag("confirmed"))
          done(.success(["job": "list"]))
        case "page":
          done(.success(["done": true, "pages": 1, "rows": names.map { [$0, "table"] }]))
        case "release": done(.success(true))
        default: preconditionFailure(request.str("op"))
        }
      }
      ws.schemaSender = { frame, done in
        switch frame.str("op") {
        case "start":
          precondition(frame.str("session") != tab.session && frame.str("database") == "main")
          precondition(frame.flag("confirmed") && frame.num("revision") == 5)
          starts.append(frame)
          done(.success(["job": "schema", "lease": "private"]))
        case "page": respond = done
        case "close": done(.success(true))
        case "query":
          let sql = frame.str("sql")
          if sql.contains("sqlite_version()") {
            done(
              .success([
                "columns": ["sql", "version"],
                "rows": [["CREATE TABLE records (id INTEGER PRIMARY KEY" + (itemSaved ? ", item TEXT)" : ")"), "3.51.0"]],
              ]))
          } else if sql.contains("pragma_table_xinfo") {
            var rows: Cells = [["id", "INTEGER", "NO", "PRI", NSNull(), ""]]
            if itemSaved { rows.append(["item", "TEXT", "YES", "", NSNull(), ""]) }
            done(
              .success([
                "columns": ["name", "type", "null", "key", "default", "extra"],
                "rows": rows,
              ]))
          } else {
            preconditionFailure(sql)
          }
        default: preconditionFailure(frame.str("op"))
        }
      }

      autoreleasepool { checkCloseRequests(owner, ws, tab, folder) }
      autoreleasepool { checkCommandMatrix(owner, ws: ws, tab: tab) }
      autoreleasepool { checkAIReviews(ws, tab, folder) }
      autoreleasepool { verifyViewChoices(owner, ws: ws, tab: tab) }
      ObjectDraftPage(ws, kind: .view, table: nil).present()
      guard let draft = ws.activeTool, draft.workKind == .object,
        let body = draft.toolContent?.subviews.compactMap({
          ($0 as? NSScrollView)?.documentView as? Editor
        }).first(where: { $0.isEditable }) else { preconditionFailure() }
      let seed = body.string
      precondition(!draft.needsDraftReview)
      body.string = "SELECT 2 AS unsaved"
      precondition(draft.needsDraftReview && draft.skipsDraftChanges && draft.draftSQL?() == "")
      checkCloseDrift(whileConfirming: { body.string = "SELECT 3 AS newer" }) { owner.disconnect() }
      precondition(draft.presented && body.string == "SELECT 3 AS newer" && ws.current === tab)
      body.string = "SELECT 2 AS unsaved"
      respondToAlert(false)
      draft.cancelOperation(nil)
      precondition(draft.presented && body.string == "SELECT 2 AS unsaved")
      body.insertText(seed, replacementRange: NSRange(location: 0, length: body.string.utf16.count))
      precondition(body.string == seed)
      precondition(!draft.needsDraftReview)
      draft.cancelOperation(nil)
      precondition(!draft.presented && ws.current === tab)
      ws.newTab(sql: "SELECT 2;")
      source.submit(try! .rename(model, to: "later"), rejected: { _ in changeRejected = true })
      precondition(changeRejected && starts.isEmpty && ws.tableWrite == nil)
      ws.select(0)
      ws.designTable()
      ws.designTable()
      guard let panel = owner.toolsOpen.first, let designer = panel.controller as? TableDesigner
      else { preconditionFailure() }
      precondition(owner.toolsOpen.count == 1 && panel.source === tab && panel.sheetParent == nil)
      precondition(ws.activeTool === panel && panel.workKind == .design)
      precondition(panel.toolContent === designer.body && designer.body.window === window)
      precondition(!tab.acceptsEditorCommands && ws.pageCount == 3 && ws.tabs.count == 2)
      precondition(designer.grid.headerView is GridHeader)
      precondition(designer.grid.tableColumns.allSatisfy { $0.headerCell is ColumnTitle && !$0.title.isEmpty })
      precondition(designer.apply.toolTip?.contains("⌘S") == true
        && designer.apply.toolTip?.contains("⌘↩") == true)
      let submit = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\r",
        charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
      precondition(!Shortcuts.shared.handleAlternate(submit, workspace: ws))
      precondition(Shortcuts.shared.change("ui.save_sql_2", Shortcuts.clear) == nil)
      precondition(designer.apply.toolTip?.contains("⌘S") == false &&
        designer.apply.toolTip?.contains("⌘↩") == true)
      precondition(Shortcuts.shared.change("ui.save_sql_2", nil) == nil)
      ws.togglePin()
      precondition(ws.pageIndex == 0 && ws.pagePinned)
      ws.select(1)
      precondition(ws.activeTool == nil && ws.current === ws.tabs[1])
      precondition(panel.visibleWindow == nil && designer.body.window == nil)
      precondition(!panel.canSubmit(in: ws))
      panel.displayTool()
      precondition(ws.current === tab && ws.activeTool === panel && panel.canSubmit(in: ws))
      precondition(!panel.needsDraftReview)
      designer.fields[1] = ColumnDraft(name: "note", type: "TEXT")
      designer.reload(1)
      precondition(panel.needsDraftReview && panel.skipsDraftChanges && panel.draftSQL?() == "")
      ws.detachPage()
      precondition(panel.surface == nil && panel.visibleWindow === panel && designer.body.window === panel)
      precondition(designer.apply.toolTip?.contains("⌘S") == false
        && designer.apply.toolTip?.contains("⌘↩") == true)
      precondition(panel.needsDraftReview && MainWindow.SavedWorkspace(ws).tabs.count == ws.tabs.count)
      respondToAlert(false)
      panel.cancelOperation(nil)
      precondition(panel.presented && designer.fields[1].name == "note")
      precondition(ws.current === tab && ws.activeTool == nil && ws.pageCount == 2)
      precondition(panel.isMovable && panel.styleMask.contains([.titled, .resizable, .closable]))
      precondition(panel.standardWindowButton(.closeButton)?.isHidden == false)
      let origin = panel.frame.origin
      panel.setFrameOrigin(.init(x: origin.x + 8, y: origin.y - 8))
      precondition(panel.frame.origin != origin)
      panel.setContentSize(NSSize(width: 940, height: 525))
      precondition(designer.body.frame.width == 940)
      designer.tableName.stringValue = "records"
      designer.reload(1)
      let forms = MainWindow.SavedWorkspace(ws).tabs
      precondition(!panel.needsDraftReview && !panel.skipsDraftChanges)
      precondition(CloseRequest(owner, [ws]).review?.message == L("close.structures", ["count": "1"]))
      respondToAlert(false)
      owner.disconnect()
      precondition(panel.presented && panel.source === tab && designer.tableName.stringValue == "records")
      precondition(forms.count == ws.tabs.count + 1 && forms.last?.draft == true)
      precondition(forms.last?.sql == designer.preview.string)
      precondition(
        (designer.grid.view(atColumn: 1, row: 1, makeIfNecessary: true) as? InlineFieldCell)?
          .textField?.stringValue == "note")
      precondition(designer.apply.isEnabled && designer.apply.title == L("database.create"))
      respondToAlert(true)
      precondition(!owner.mayReleaseTools(only: [tab]))
      precondition(owner.mayReleaseTools(only: [ws.tabs[1]]))
      let picker = checkInlineControl(designer.grid, 1, 2) as! NSComboBox
      picker.selectItem(withObjectValue: "VARCHAR(128)")
      let preview = designer.preview.string
      precondition(preview.contains("`note` VARCHAR(128)") && designer.prepared?.sql == preview)
      for (theme, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        panel.appearance = NSAppearance(named: theme)
        panel.effectiveAppearance.performAsCurrentDrawingAppearance {
          snapshot(designer.body, "table-direct-" + suffix, folder)
        }
      }
      designer.accept()
      designer.accept()
      panel.performClose(nil)
      precondition(panel.submitting && panel.presented && starts.count == 1 && respond != nil)
      precondition(starts[0].str("sql") == preview)
      respond?(.success(["done": true, "error": "table records already exists", "sets": 0]))
      precondition(!panel.submitting && panel.presented && ws.tableWrite == nil)
      precondition(
        designer.tableName.stringValue == "records" && designer.preview.string == preview)
      precondition(designer.status.stringValue.contains("already exists"))
      designer.accept()
      precondition(panel.submitting && starts.count == 2)
      names.append("records")
      respond?(.success(["done": true, "sets": 1, "error": NSNull(), "affected": 0]))
      precondition(!panel.presented && owner.toolsOpen.isEmpty && ws.tableWrite == nil)
      precondition(ws.tabs.count == 2 && ws.current === tab && tab.editor.string == "SELECT 1;")
      precondition(ws.tableNode?.title == "records")

      ws.presentStructure(model)
      guard let inspector = ws.inspector else { preconditionFailure() }
      precondition(inspector.ready && inspector.panel.presented)
      precondition(inspector.panel.closeState == .clean)
      precondition(CloseRequest(quitting: [owner]).review == nil)
      func addFromMenu() {
        let menu = ws.objectMenu(ws.tableNode)
        let add = menu.items.first { $0.identifier?.rawValue == "ui.add_column" } as! CommandItem
        precondition(add.validateMenuItem(add))
        add.invoke()
        precondition(ws.inspector === inspector && inspector.panel.toolContent === inspector.root)
        precondition(inspector.columnDesigner == nil && inspector.activeCell?.textField?.currentEditor() != nil)
      }
      addFromMenu()
      precondition(inspector.grid.rows.count == 2 && !inspector.hasInlineChanges && starts.count == 2)
      let editor = inspector.activeCell!.textField!.currentEditor() as! NSTextView
      editor.insertText("item", replacementRange: editor.selectedRange())
      addFromMenu()
      precondition(inspector.grid.rows.count == 3 && inspector.add.isEnabled && !inspector.add.isHidden)
      inspector.activeCell?.finish(cancel: true)
      precondition(inspector.grid.rows.count == 2 && inspector.saveColumns.isEnabled)
      precondition(!inspector.sqlBox.isHidden)
      let addition = inspector.text.string
      precondition(addition.contains("ADD COLUMN `item` TEXT") && starts.count == 2)
      inspector.saveColumnEdits()
      precondition(starts.count == 3 && starts.last?.str("sql") == addition)
      respond?(.success(["done": true, "sets": 0, "error": "duplicate column name: item"]))
      precondition(inspector.hasInlineChanges && inspector.text.string == addition)
      precondition(inspector.inlineColumns?.value(1, .name) == "item")
      let reloads = inspector.grid.table.fullReloads
      inspector.saveColumnEdits()
      itemSaved = true
      respond?(.success(["done": true, "sets": 1, "affected": 0, "error": NSNull()]))
      precondition(starts.count == 4 && starts.last?.str("sql") == addition && !inspector.hasInlineChanges && inspector.ready)
      precondition(inspector.grid.rows.count == 2 && inspector.inlineColumns?.names == ["id", "item"])
      precondition(inspector.grid.table.fullReloads == reloads && inspector.inlineColumns?.isNew(1) == false)
      print("QA: object menu adds in place, keeps edits on rejection and retries only on explicit save")
      precondition(ws.activeTool === inspector.panel && inspector.panel.workKind == .structure)
      ws.closeCurrent()
      precondition(ws.inspector == nil && owner.toolsOpen.isEmpty)
      verifyTreeColumns(ws, model)
      ws.duplicateTable(model)
      guard let copy = owner.toolsOpen.last else { preconditionFailure() }
      precondition(copy.isMovable && !copy.styleMask.contains(.resizable))
      copy.cancelOperation(nil)
      precondition(!copy.presented && starts.count == 4)

      ws.composeQuery()
      guard let builder = owner.toolsOpen.last, builder.styleMask.contains(.resizable)
      else { preconditionFailure() }
      guard let page = builder.controller as? QueryBuilderPage, builder.toolContent === page.root,
        ws.activeTool === builder, builder.workKind == .builder else { preconditionFailure() }
      page.root.layoutSubtreeIfNeeded()
      precondition(builder.closeState == .clean)
      snapshot(page.root, "query-builder", folder)
      let condition = page.composer.conditions[0]
      condition.2.stringValue = "Seattle"
      precondition((try? page.statement()) == nil && builder.needsDraftReview)
      condition.0.selectItem(at: 1)
      precondition((try? page.statement())?.contains("Seattle") == true)
      condition.2.stringValue = ""
      condition.0.selectItem(at: 0)
      page.sections.selectedSegment = 1
      page.switchPage()
      let savedSender = ws.schemaSender
      var joinReply: ((Result<Any, Error>) -> Void)?
      ws.schemaSender = { _, reply in joinReply = reply }
      let box = page.candidate.control
      box.stringValue = "first"
      box.sendAction(box.action, to: box.target)
      precondition(joinReply != nil)
      box.stringValue = "second"
      page.candidate.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: box))
      joinReply?(.failure(PierError("stale")))
      precondition(box.stringValue == "second")
      box.sendAction(box.action, to: box.target)
      joinReply?(.failure(PierError("offline")))
      precondition(box.stringValue == "second")
      joinReply = nil
      box.sendAction(box.action, to: box.target)
      precondition(joinReply != nil)
      joinReply?(.success(["rows": [["id"]]] as Object))
      page.appendLink()
      precondition(page.composer.links.count == 1)
      condition.0.selectItem(at: page.composer.fields.count)
      condition.2.stringValue = "42"
      respondToAlert(false)
      page.removeLink()
      precondition(page.composer.links.count == 1 && condition.2.stringValue == "42")
      respondToAlert(true)
      page.removeLink()
      precondition(page.composer.links.isEmpty && page.composer.conditions.count == 1)
      precondition((try? page.statement()) != nil)
      ws.schemaSender = savedSender
      page.sections.selectedSegment = 2
      page.switchPage()
      page.appendGroup()
      page.appendGroup(count: true)
      let grouped = try! page.statement()
      precondition(grouped.contains("COUNT(*)") && grouped.contains("GROUP BY"))
      precondition(builder.closeState != .clean && !builder.needsDraftReview)
      page.sections.selectedSegment = 3
      page.switchPage()
      snapshot(page.root, "query-builder-preview", folder)
      ws.closeCurrent()
      precondition(!builder.presented && ws.tabs.count == 2 && owner.toolsOpen.isEmpty)
      ws.designTable()
      guard let uncertain = owner.toolsOpen.last?.controller as? TableDesigner else {
        preconditionFailure()
      }
      uncertain.tableName.stringValue = "events"
      uncertain.refresh()
      let submitted = uncertain.preview.string
      uncertain.accept()
      precondition(starts.count == 5 && starts.last?.str("sql") == submitted)
      respond?(
        .success(
          ["done": true, "error": "connection lost", "sessionLost": true, "sets": 0] as Object))
      precondition(
        ws.tableWrite == nil && uncertain.panel.showingReceipt && uncertain.panel.presented)
      let receipt = uncertain.panel.toolContent!
      let statement = receipt.subviews.compactMap {
        ($0 as? NSScrollView)?.documentView as? NSTextView
      }.first
      precondition(statement?.isEditable == false && statement?.string.hasSuffix(submitted) == true)
      precondition(CloseRequest(quitting: [owner]).review?.message.contains(L("close.toolReceipt")) == true)
      uncertain.accept()
      precondition(starts.count == 5)
      snapshot(receipt, "table-unconfirmed", folder)
      ws.closeCurrent()
      precondition(owner.toolsOpen.isEmpty)
      let orderShape = TableShape(database: "sales", table: "orders", lite: false, view: false)
      let fk = ForeignKeyEditor(
        shape: orderShape,
        columns: ["id", "region"], preselect: "region", tables: ["regions"])
      fk.name.stringValue = "fk_orders_region"
      fk.parent.stringValue = "regions"
      fk.root.frame = NSRect(x: 0, y: 0, width: 864, height: 515)
      fk.refresh()
      fk.layout()
      precondition(fk.apply.isEnabled)
      let fkChange = try! TableChange.alter(orderShape, sql: fk.sql())
      precondition(fkChange.sql.contains("FOREIGN KEY (" + SQL.ident("region") + ")"))
      snapshot(fk.root, "foreign-key", folder)
      autoreleasepool { verifyMySQLTools(owner, folder: folder) }
      verifySampleCatalog(owner)
      ws.schemaSender = nil
      ws.catalogSender = nil
      print("QA: movable tools, close routing, direct DDL, refusal and refresh, view states OK")
    }

    private func verifyTreeColumns(_ ws: Workspace, _ shape: TableShape) {
      let table = ws.tableNode!, original = ws.schemaSender
      ws.tree.expandItem(table)
      guard let fields = table.children.first, let column = fields.children.first,
        let baseline = fields.columnRows else { preconditionFailure() }
      ws.tree.expandItem(fields)
      ws.tree.selectRowIndexes([ws.tree.row(forItem: column)], byExtendingSelection: false)
      var checks = 0, changes = 0
      var confirmedTarget: TableTarget?
      var reply: SchemaStore.Reply?
      ws.schemaSender = { frame, done in
        precondition(frame.str("op") == "query" && frame.str("sql") == shape.editFieldsSQL)
        checks += 1
        reply = done
      }
      func check() {
        ws.checkColumn(column, in: shape, valid: { true }) {
          if let checked = try? $0.get() {
            precondition(checked.change.action == .remove && checked.change.alteration == .columns)
            confirmedTarget = checked.target
            changes += 1
          }
        }
      }
      check()
      check()
      precondition(checks == 1 && changes == 0)
      reply?(.success(["rows": [["id", "TEXT", "NO", "PRI", NSNull(), ""]] as Cells]))
      check()
      reply?(.success(["rows": baseline, "truncated": true] as Object))
      check()
      reply?(.failure(PierError("offline")))
      precondition(changes == 0 && checks == 3)
      check()
      reply?(.success(["rows": baseline]))
      precondition(changes == 1 && checks == 4 && confirmedTarget?.matches == true)
      check()
      table.detailVersion += 1
      precondition(confirmedTarget?.matches == false)
      reply?(.success(["rows": baseline]))
      precondition(changes == 1 && checks == 5 && !column.loading)
      ws.schemaSender = original
      ws.tree.selectRowIndexes([ws.tree.row(forItem: table)], byExtendingSelection: false)
      ws.tree.collapseItem(table)
    }

    private func verifyMySQLTools(_ owner: MainWindow, folder: String) {
      let profile: Object = [
        "id": UUID().uuidString, "name": "Studio", "database": "sales",
        "revision": 9, "mode": "Manual", "host": "localhost", "port": 3306,
      ]
      let ws = Workspace(profile, owner: owner, restore: true)
      let options = sampleCatalogRows()
      ws.catalogSender = { request, reply in
        precondition(
          request.str("op") == "query" && request.str("sql") == MySQLCatalog.query("sales"))
        reply(.success(["rows": options]))
      }
      var anchors = [String](), suggestions = [String]()
      ws.directorySender = { request, reply in
        switch request.str("op") {
        case "catalogOpen":
          precondition(request.flag("refresh") && request.str("database") == "sales")
          reply(.success(["catalog": UUID().uuidString]))
        case "catalogPage":
          if !request.str("query").isEmpty {
            suggestions.append(request.str("query"))
            let empty: Object = ["names": [String](), "start": 0, "total": 0]
            let found: Object = ["names": ["outside_grid"], "start": 0, "total": 1]
            reply(.success(["groups": [found, empty, empty], "version": 2, "count": 38001,
              "finished": true, "cached": false, "namesReady": true, "verified": true] as Object))
            return
          }
          let anchor = request.str("anchor")
          precondition(!anchor.isEmpty && anchor == request.str("selected"))
          anchors.append(anchor)
          let empty: Object = ["names": [String](), "start": 0, "total": 0]
          let last: Object = ["names": [anchor], "start": 38000, "total": 38001]
          reply(
            .success(
              [
                "groups": [last, empty, empty], "version": 2, "count": 38001,
                "finished": true, "cached": false, "namesReady": true, "verified": true,
              ] as Object))
        case "catalogRelease", "catalogCancel": reply(.success(true))
        default: preconditionFailure(request.str("op"))
        }
      }
      ws.database = "sales"
      ws.newTab(sql: "SELECT 3;")
      owner.workspaces.append(ws)
      owner.activate(ws)
      guard let original = ws.current else { preconditionFailure() }
      var statements = [String]()
      var closures = 0
      ws.schemaSender = { request, reply in
        switch request.str("op") {
        case "start":
          precondition(request.str("session") != original.session && request.str("lease").isEmpty)
          precondition(request.str("database") == "sales" && request.num("revision") == 9)
          statements.append(request.str("sql"))
          reply(.success(["job": "mysql", "lease": "private"]))
        case "page":
          reply(.success(["done": true, "sets": 1, "error": NSNull(), "affected": 0] as Object))
        case "close":
          closures += 1
          reply(.success(true))
        default: preconditionFailure(request.str("op"))
        }
      }
      precondition(ws.createTableButton.isEnabled && ws.createTableButton.image != nil)
      precondition(ws.createTableButton.toolTip?.contains("sales") == true)
      ws.createTableButton.performAction()
      guard let designer = owner.toolsOpen.last?.controller as? TableDesigner else {
        preconditionFailure()
      }
      precondition(designer.options.server != nil)
      designer.layout()
      checkTableHeader(designer.heading, designer.tableName, designer.noteLabel, designer.tableNote)
      checkFieldInput(designer)
      designer.tableName.stringValue = "ledger"
      if Self.reviewGroup == "schema" {
        let previous = designer.body.appearance
        designer.body.appearance = NSAppearance(named: .aqua)
        designer.body.effectiveAppearance.performAsCurrentDrawingAppearance {
          checkTableHeader(designer.heading, designer.tableName, designer.noteLabel, designer.tableNote)
          snapshot(designer.body, "create-table-header", folder)
        }
        designer.body.appearance = previous
      }
      designer.fields[1] = ColumnDraft(
        name: "amount", type: "DECIMAL(12,2)", required: true, value: "0.00")
      designer.reload(1)
      let preview = designer.preview.string
      precondition(preview.contains("CREATE TABLE " + SQL.qualified("sales", "ledger")))
      precondition(designer.panel.titleVisibility == .visible)
      let required =
        designer.grid.view(atColumn: designer.grid.column(withIdentifier: .init("design.required")),
                           row: 0, makeIfNecessary: true)?.subviews.first as? NSButton
      precondition(required?.state == .on && required?.isEnabled == false)
      designer.accept()
      precondition(statements == [preview] && anchors == ["ledger"] && closures == 1)
      precondition(ws.tableNode?.title == "ledger" && ws.revealTable == nil)
      ws.tableAction("menu.duplicate")
      guard let copy = owner.toolsOpen.last?.controller as? FormDialog else {
        preconditionFailure()
      }
      snapshot(copy.root, "copy-table", folder)
      copy.accept()
      let sql =
        "CREATE TABLE " + SQL.qualified("sales", "ledger_copy") + " LIKE "
        + SQL.qualified("sales", "ledger") + ";"
      precondition(statements == [preview, sql] && closures == 2 && !copy.panel.presented)
      precondition(anchors.last == "ledger_copy" && ws.tableNode?.title == "ledger_copy")
      let catalog = ws.directory, generation = ws.refreshID, node = ws.tableNode
      for key in ["menu.emptyTable", "menu.dropTable"] {
        respondToAlert(false)
        ws.tableAction(key)
        precondition(statements.count == 2 && closures == 2)
      }
      respondToAlert(true)
      ws.tableAction("menu.emptyTable")
      precondition(
        statements.last == "TRUNCATE TABLE " + SQL.qualified("sales", "ledger_copy") + ";")
      precondition(closures == 3 && ws.tabs.count == 1 && original.editor.string == "SELECT 3;")
      precondition(ws.directory === catalog && ws.refreshID == generation && ws.tableNode === node)
      precondition(anchors == ["ledger", "ledger_copy"])
      let names = SchemaNamePicker("Target", names: ["ledger_copy"], source: TableTarget(ws))
      for name in ["out", "outside"] {
        names.control.stringValue = name
        names.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: names.control))
      }
      let limit = Date(timeIntervalSinceNow: 1)
      while suggestions.isEmpty && Date() < limit { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01)) }
      precondition(suggestions == ["outside"] && names.names == ["outside_grid"] && names.control.stringValue == "outside")
      verifyDesigners(ws)
      checkDDLMenu(ws, folder)
      checkMySQLInfo(ws, original, folder)
      // The preceding receipt test intentionally left the connection unverified.
      SchemaStore.shared.verifiedByUser(ws)
      checkFieldDraft(ws, folder)
      checkFieldSave(ws, folder)
      checkRelatedSaves(ws)
      try! checkTransferReceipts(ws)
      ws.stopBrowser()
      ws.schemaSender = nil
      ws.directorySender = nil
      ws.catalogSender = nil
      print(
        "QA: MySQL create, copy, clear and cancel with mock transport and catalog anchor 38000 OK")
    }

    private func verifyDesigners(_ ws: Workspace) {
      let shape = TableShape(database: "sales", table: "ledger_copy", lite: false, view: false)
      let fields = ["id", "account", "title"].map { IndexColumn(name: $0, type: "int") }
      let designer = IndexDesigner(shape: shape, fields: fields, existing: [], primary: false)
      designer.reload()
      designer.left.selectRowIndexes([0, 1], byExtendingSelection: false)
      designer.includeRows()
      let sql = designer.preview.string
      designer.search.stringValue = "tit"
      designer.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: designer.search))
      precondition(designer.right.selectedRow == 1 && designer.left.numberOfRows == 1 && designer.preview.string == sql)
      let previous = ws.schemaSender
      var reads = 0
      ws.schemaSender = { request, reply in
        reads += 1
        precondition(request.str("op") == "query" && request.str("sql") == ws.columnSQL("parent"))
        if reads == 1 { reply(.failure(PierError("offline"))) }
        else { reply(.success(["rows": [["parent_id"]]])) }
      }
      let fk = ForeignKeyEditor(shape: shape, columns: ["id"], preselect: nil, tables: [], source: TableTarget(ws))
      fk.parent.stringValue = "parent"
      for i in 1...3 {
        _ = fk.parent.sendAction(fk.parent.action, to: fk.parent.target)
        if i == 1 { precondition(fk.message.stringValue.contains("offline")) }
      }
      precondition(reads == 2 && !fk.message.stringValue.contains("offline"))
      ws.schemaSender = previous
    }

    private func verifySampleCatalog(_ owner: MainWindow) {
      let profile: Object = ["id": "demo", "name": "Example", "mode": "Manual"]
      let ws = Workspace(profile, owner: owner, restore: true)
      ws.database = "main"
      ws.schemaSender = { _, done in
        done(.success(["rows": [["private_table", "table"]]]))
      }
      var reads = 0
      ws.catalogSender = { request, done in
        switch request.str("op") {
        case "start":
          reads += 1
          done(.success(["job": "list"]))
        case "page": done(.success(["done": true, "pages": 1, "rows": [["fresh", "table"]]]))
        case "release": done(.success(true))
        default: preconditionFailure()
        }
      }
      owner.workspaces.append(ws)
      ws.newTab()
      ws.newTab()
      owner.activate(ws)
      ws.select(0)
      let first = TableTarget(ws)
      ws.current?.sampleChanged = true
      ws.startBrowser(force: true)
      precondition(ws.sampleCatalogSession == ws.current?.session && reads == 0)
      let original = ws.schemaSender
      var statements = [String]()
      ws.schemaSender = { frame, done in
        let sql = frame.str("sql")
        statements.append(sql)
        let rows: Cells = sql.contains("pragma_table_info")
          ? [["private_table", "id", "INTEGER", 1]] : []
        done(.success(["rows": rows]))
      }
      var names = [String]()
      SchemaMap.read(from: first, focus: "private_table", current: { true }) {
        names = (try? $0.get().names) ?? []
      }
      precondition(names == ["private_table"] && statements.count == 2)
      precondition(statements.last?.contains("pragma_foreign_key_list") == true)
      SchemaMap.read(from: first, focus: "private_table", current: { statements.count < 3 }) {
        _ in preconditionFailure("stale relationship read")
      }
      precondition(statements.count == 3 && reads == 0)
      ws.schemaSender = original
      ws.closeCurrent()
      precondition(ws.tabs.count == 1 && ws.sampleCatalogSession == nil && reads == 1)
      var stale = false
      ws.readSchema("SELECT name FROM sqlite_schema", from: first) { outcome in
        if case .failure = outcome { stale = true }
      }
      precondition(stale)
      precondition(ws.nodes.first?.children.first?.title == "fresh")
      ws.current?.sampleChanged = true
      ws.startBrowser(force: true)
      ws.closeCurrent()
      precondition(ws.tabs.count == 1 && ws.sampleCatalogSession == nil && reads == 2)
      precondition(ws.nodes.first?.children.first?.title == "fresh")

      // 手写 SQL 修改的示例在第一次展开时才使用私有会话。模拟另一节点晚于切页返回。
      let clean = ws.current!
      ws.newTab()
      let changed = ws.current!
      changed.sampleChanged = true
      let fields: Object = ["columns": ["Field", "Type"], "rows": [["private_only", "TEXT"]]]
      let late = Node("late", "table"), delayed = ws.columnSQL(late.title)
      var finish: SchemaStore.Reply?
      ws.schemaSender = { request, done in
        if request.str("sql") == delayed { finish = done } else { done(.success(fields)) }
      }
      ws.requestChildren(ws.nodes[0].children[0])
      precondition(ws.sampleCatalogSession == changed.session && ws.columnOptions.names == ["private_only"])
      precondition(changed.editor.localObjects("private_").contains { $0.kind == .column })
      precondition(clean.editor.localObjects("private_").isEmpty)
      ws.requestChildren(late)
      precondition(finish != nil)
      ws.select(0)
      finish?(.success(fields))
      precondition(ws.current === clean && reads == 3 && ws.sampleCatalogSession == nil)
      precondition(late.children.isEmpty && clean.editor.localObjects("private_").isEmpty)
    }

    private func verifyViewChoices(_ owner: MainWindow, ws: Workspace, tab: QueryPane) {
      menuTestWindow = owner
      defer { menuTestWindow = nil }
      guard
        let view = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: {
          $0.title == L("ui.view")
        })
      else {
        preconditionFailure()
      }
      func item(_ key: String) -> CommandItem {
        guard let entry = view.items.first(where: { $0.title == L(key) }) as? CommandItem else {
          preconditionFailure(key)
        }
        _ = entry.validateMenuItem(entry)
        return entry
      }
      for key in MainWindow.paneKeys {
        let entry = item(key)
        precondition(owner.viewState(key) == .on && entry.state == .on)
        entry.invoke()
        precondition(owner.viewState(key) == .off && item(key).state == .off)
        entry.invoke()
        precondition(owner.viewState(key) == .on && item(key).state == .on)
      }
      owner.togglePane("ui.editor")
      ws.newTab(sql: "SELECT 0;")
      precondition(item("ui.editor").state == .on && ws.current !== tab)
      ws.closeCurrent()
      precondition(ws.current === tab && item("ui.editor").state == .off)
      owner.togglePane("ui.results_2")
      precondition(owner.viewState("ui.editor") == .on && owner.viewState("ui.results_2") == .off)
      owner.focus(.output)
      precondition(owner.viewState("ui.results_2") == .on)
      let previousMode = owner.nativeBar.displayMode
      for mode in [NSToolbar.DisplayMode.iconOnly, .iconAndLabel] {
        owner.nativeBar.displayMode = mode
        precondition(owner.viewState("menu.iconsOnly") == (mode == .iconOnly ? .on : .off))
        precondition(owner.viewState("menu.iconsAndText") == (mode == .iconOnly ? .off : .on))
      }
      owner.nativeBar.displayMode = previousMode
      tab.textMode = true
      precondition(
        owner.viewState("classic.text") == .on && owner.viewState("classic.grid") == .off)
      tab.textMode = false
      Preferences.chooseRows(28)
      let compact = item("ui.compact_table")
      precondition(compact.state == .off)
      compact.invoke()
      precondition(item("ui.compact_table").state == .on)
      precondition(Preferences.rows == 17 && owner.viewState("ui.compact_table") == .on)
      precondition(
        tab.grid.rowHeight == Preferences.gridHeight
          && tab.preview.table.rowHeight == Preferences.gridHeight)
      compact.invoke()
      precondition(item("ui.compact_table").state == .off)
      precondition(Preferences.rows == 28 && owner.viewState("ui.compact_table") == .off)
      for (choice, key) in Preferences.themes {
        item(key).invoke()
        precondition(Preferences.theme == choice)
        precondition(Preferences.themes.filter { item($0.1).state == .on }.count == 1)
      }
    }
  }
#endif
