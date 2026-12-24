#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// Synthetic profile, explicit mock transport for every query and write.
    /// No files are opened and no DDL is forwarded to the service.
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
                "rows": [["CREATE TABLE records (id INTEGER PRIMARY KEY)", "3.51.0"]],
              ]))
          } else if sql.contains("pragma_table_xinfo") {
            done(
              .success([
                "columns": ["name", "type", "null", "key", "default", "extra"],
                "rows": [["id", "INTEGER", "NO", "PRI", NSNull(), ""] as [Any]],
              ]))
          } else {
            preconditionFailure(sql)
          }
        default: preconditionFailure(frame.str("op"))
        }
      }

      verifyViewChoices(owner, ws: ws, tab: tab)
      ws.newTab(sql: "SELECT 2;")
      source.submit(try! .rename(model, to: "later"), rejected: { _ in changeRejected = true })
      precondition(changeRejected && starts.isEmpty && ws.tableWrite == nil)
      ws.select(0)
      ws.designTable()
      ws.designTable()
      guard let panel = owner.toolsOpen.first, let designer = panel.controller as? TableDesigner
      else { preconditionFailure() }
      precondition(owner.toolsOpen.count == 1 && panel.source === tab && panel.sheetParent == nil)
      precondition(panel.isMovable && panel.styleMask.contains([.titled, .resizable, .closable]))
      precondition(panel.standardWindowButton(.closeButton)?.isHidden == false)
      let origin = panel.frame.origin
      panel.setFrameOrigin(.init(x: origin.x + 8, y: origin.y - 8))
      precondition(panel.frame.origin != origin)
      panel.setContentSize(NSSize(width: 940, height: 525))
      precondition(designer.body.frame.width == 940)
      designer.tableName.stringValue = "records"
      designer.fields[1] = ColumnDraft(name: "note", type: "TEXT")
      designer.reload(1)
      precondition(
        (designer.grid.view(atColumn: 1, row: 1, makeIfNecessary: true) as? InlineFieldCell)?
          .textField?.stringValue == "note")
      precondition(designer.apply.isEnabled && designer.apply.title == L("database.create"))
      precondition(!owner.mayReleaseTools(for: [ws], only: [tab]))
      precondition(owner.mayReleaseTools(for: [ws], only: [ws.tabs[1]]))
      let preview = designer.preview.string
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
      ws.presentStructure(model, adding: true)
      guard let column = inspector.columnDesigner else { preconditionFailure() }
      column.name.stringValue = "item"
      column.refresh()
      precondition(column.apply.title == L("ui.save") && column.apply.isEnabled)
      column.accept()
      precondition(starts.count == 3 && starts.last?.str("sql") == column.preview.string)
      respond?(.success(["done": true, "sets": 0, "error": "duplicate column name: item"]))
      precondition(inspector.columnDesigner === column && column.name.stringValue == "item")
      column.accept()
      respond?(.success(["done": true, "sets": 1, "affected": 0, "error": NSNull()]))
      precondition(starts.count == 4 && inspector.columnDesigner == nil && inspector.ready)
      inspector.panel.performClose(nil)
      precondition(ws.inspector == nil && owner.toolsOpen.isEmpty)
      ws.duplicateTable(model)
      guard let copy = owner.toolsOpen.last else { preconditionFailure() }
      precondition(copy.isMovable && !copy.styleMask.contains(.resizable))
      copy.cancelOperation(nil)
      precondition(!copy.presented && starts.count == 4)

      ws.composeQuery()
      guard let builder = owner.toolsOpen.last, builder.styleMask.contains(.resizable)
      else { preconditionFailure() }
      builder.setContentSize(.init(width: 780, height: 575))
      builder.contentView?.layoutSubtreeIfNeeded()
      snapshot(builder.contentView!, "query-builder", folder)
      builder.performClose(nil)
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
      let receipt = uncertain.panel.contentView!
      let statement = receipt.subviews.compactMap {
        ($0 as? NSScrollView)?.documentView as? NSTextView
      }.first
      precondition(statement?.isEditable == false && statement?.string.hasSuffix(submitted) == true)
      uncertain.accept()
      precondition(starts.count == 5)
      snapshot(receipt, "table-unconfirmed", folder)
      uncertain.panel.performClose(nil)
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
      verifyMySQLTools(owner, folder: folder)
      verifySampleCatalog(owner)
      ws.schemaSender = nil
      ws.catalogSender = nil
      print("QA: movable tools, close routing, direct DDL, refusal and refresh, view states OK")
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
      var anchors = [String]()
      ws.directorySender = { request, reply in
        switch request.str("op") {
        case "catalogOpen":
          precondition(request.flag("refresh") && request.str("database") == "sales")
          reply(.success(["catalog": UUID().uuidString]))
        case "catalogPage":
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
      ws.designTable()
      guard let designer = owner.toolsOpen.last?.controller as? TableDesigner else {
        preconditionFailure()
      }
      precondition(designer.options.server != nil)
      designer.tableName.stringValue = "ledger"
      designer.fields[1] = ColumnDraft(
        name: "amount", type: "DECIMAL(12,2)", required: true, value: "0.00")
      designer.reload(1)
      let preview = designer.preview.string
      precondition(preview.contains("CREATE TABLE " + SQL.qualified("sales", "ledger")))
      precondition(designer.panel.titleVisibility == .visible)
      let required =
        designer.grid.view(atColumn: 4, row: 0, makeIfNecessary: true)?.subviews.first as? NSButton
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
      ws.stopBrowser()
      ws.schemaSender = nil
      ws.directorySender = nil
      ws.catalogSender = nil
      print(
        "QA: MySQL create, copy, clear and cancel with mock transport and catalog anchor 38000 OK")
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
