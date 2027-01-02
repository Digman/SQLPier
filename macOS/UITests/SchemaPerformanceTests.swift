#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// 使用 tests/schema_metadata.py 的私有回环服务，验证实际能力协商、请求顺序和连接释放。
    func checkSchemaConnection(saving: Bool) {
      let env = ProcessInfo.processInfo.environment
      guard backgroundTests, NSApp.activationPolicy() == .prohibited,
        Bundle.main.bundleIdentifier == "app.sqlpier.desktop.uitests",
        let folder = previewFolder, folder == env["SQLPIER_HOME"],
        URL(fileURLWithPath: folder).lastPathComponent.hasPrefix(saving ? "pier-save-" : "pier-catalog-"),
        let profiles = try? RPC.call(["op": "list"]) as? [Object],
        let profile = profiles.first(where: { $0.str("id") == env["SQLPIER_SCHEMA_FIXTURE"] }),
        profile.str("host") == "127.0.0.1", !profile.flag("remember"),
        !profile.flag("mcp"), profile.str("ssh").isEmpty else { exit(91) }
      if saving {
        guard let ping = try? RPC.call(["op": "ping"]) as? Object,
          String(ping.num("pid")) == env["SQLPIER_SCHEMA_PID"],
          profile.str("name").hasPrefix("sqlpier-save-"), profile.str("name") == env["SQLPIER_SCHEMA_NAME"],
          profile.str("user") == "pier", profile.str("database") == "sqlpier_ci", !profile.flag("readonly"),
          profile.num("port") > 0, profile.num("port") != 3306 else { exit(91) }
      } else {
        guard profile.str("database") == "fixture", profile.str("user") == "fixture",
          profile.flag("readonly") else { exit(91) }
      }
      installMenus()
      let owner = MainWindow()
      windows.append(owner)
      menuTestWindow = owner
      owner.window?.alphaValue = 0
      owner.window?.ignoresMouseEvents = true
      waitForSchema("startup") { !owner.loadingStart }
      guard owner.workspaces.isEmpty && owner.active == nil else { schemaFailure("unexpected workspace") }
      DispatchQueue.global(qos: .userInitiated).async {
        let binding = try? WorkspaceConnection.bind(profile)
        DispatchQueue.main.async {
          guard let binding, binding.profile.num("schemaRead") == 1 else { exit(92) }
          let ws = Workspace(binding.profile, owner: owner, restore: true)
          ws.connectionOwner = binding
          ws.database = profile.str("database")
          ws.newTab(sql: "SELECT 1")
          owner.workspaces.append(ws)
          owner.activate(ws)
        }
      }
      waitForSchema("connection") { owner.active != nil }
      guard let ws = owner.active, owner.workspaces.count == 1,
        ws.profile.executionID.hasPrefix("workspace:"), let tab = ws.current else { schemaFailure("workspace") }
      tab.sendSubmission = { _, _ in preconditionFailure("结构快捷键不能提交 SQL") }
      defer {
        ws.stopBrowser()
        tab.close()
        ws.connectionOwner = nil
        waitForSchema("close") { self.pendingCloses == 0 }
      }
      if saving {
        owner.window?.makeKeyAndOrderFront(nil)
        checkEngineSave(ws, tab, image: env["SQLPIER_SCHEMA_IMAGE"])
        return
      }
      let shape = TableShape(database: "fixture", table: "orders", lite: false, view: false)
      let start = ProcessInfo.processInfo.systemUptime
      func elapsed() -> Int { Int((ProcessInfo.processInfo.systemUptime - start) * 1000) }
      ws.presentStructure(shape)
      let page = ws.inspector!
      waitForSchema("first page") { page.ready }
      let first = elapsed()
      waitForSchema("DDL") { page.copySQL.isEnabled && !page.ddl.isEmpty }
      let all = elapsed()
      let column = page.grid.table.tableColumns[0]
      column.width = 203
      page.toggleAdvanced()
      let collation = page.grid.table.tableColumns.first { $0.identifier.rawValue == "2" }!
      precondition(page.advanced.selected && !collation.isHidden)
      let generation = ws.refreshID
      ws.presentStructure(shape, 1)
      waitForSchema("indexes") { page.ready && page.page == 1 }
      ws.presentStructure(shape, 4)
      let selection = NSRange(location: 7, length: 5)
      page.text.setSelectedRange(selection)
      for _ in 0..<100 {
        ws.presentStructure(shape, 0)
        precondition(page.ready && page.grid.table.tableColumns[0] === column && column.width == 203)
        precondition(page.advanced.selected && !collation.isHidden)
        ws.presentStructure(shape, 4)
        precondition(page.ready && page.text.selectedRange() == selection)
      }
      precondition(owner.window?.makeFirstResponder(page.text) == true)
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: owner.window!.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
        isARepeat: false, keyCode: 15)!
      precondition(routeViewShortcut(event) && !page.ready && !page.copySQL.isEnabled)
      waitForSchema("manual refresh") { page.ready }
      precondition(page.text.selectedRange() == selection && ws.refreshID == generation && tab.job.isEmpty)
      // Deliver a peer's notification locally. Only the read-only metadata
      // request crosses the desktop channel and the MySQL protocol fixture.
      let original = page.text.string, tree = ws.tree.fullReloads
      let change = try! TableChange.alter(shape, sql: "ALTER TABLE \(shape.target) MODIFY COLUMN `id` BIGINT;")
      ws.tableChanged(change, from: tab, reveal: false)
      precondition(!page.ready && !page.copySQL.isEnabled && page.text.string == original)
      waitForSchema("peer notification") { page.ready }
      precondition(page.text.string == original.replacingOccurrences(of: " int ", with: " bigint "))
      precondition(page.text.selectedRange() == selection && page.copySQL.isEnabled && ws.tree.fullReloads == tree)
      precondition(ws.refreshID == generation && tab.job.isEmpty && tab.editor.string == "SELECT 1")
      page.dismiss()
      print("Schema loopback first/ready ms", first, all)
    }

    private func schemaFailure(_ stage: String, line: UInt = #line) -> Never {
      fputs("Schema check failed at line \(line): \(stage)\n", stderr)
      exit(93)
    }
    private func waitForSchema(_ stage: String, line: UInt = #line, _ ready: () -> Bool) {
      let deadline = Date().addingTimeInterval(6)
      while !ready(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.002)) }
      if !ready() { schemaFailure(stage, line: line) }
    }

    /// Only run against the ephemeral engine created by tests/schema_metadata.py --engines.
    private func checkEngineSave(_ ws: Workspace, _ tab: QueryPane, image: String?) {
      func check(_ ok: Bool, _ stage: String, line: UInt = #line) {
        if !ok { schemaFailure(stage, line: line) }
      }
      let shape = TableShape(database: "sqlpier_ci", table: "pier_field_save", lite: false, view: false)
      ws.installDatabases([shape.database])
      ws.loadTables(force: true)
      waitForSchema("catalog") {
        ws.nodes.first?.children.first?.title == shape.table && ws.nodes.first?.children.first?.kind == "table"
      }
      let tables = ws.nodes.first!, node = tables.children.first!
      ws.tree.expandItem(tables)
      ws.presentStructure(shape)
      guard let page = ws.inspector else { schemaFailure("structure page") }
      waitForSchema("editable fields") { page.acceptsInlineInput }
      ws.tree.expandItem(node)
      waitForSchema("expanded fields") { node.children.first?.children.count == 3 }
      let fields = node.children.first!, remark = fields.children[1], sibling = fields.children[0]
      check(remark.title == "remark" && remark.detail.lowercased() == "varchar(64)", "initial type")
      let measurement = node.measurement
      let grid = page.grid, table = grid.table, name = table.column(withIdentifier: .init("0"))
      page.root.layoutSubtreeIfNeeded()
      page.beginInline(1, .length)
      guard let editor = page.activeCell?.textField?.currentEditor() as? NSTextView else { schemaFailure("length focus") }
      editor.selectAll(nil)
      editor.insertText("128", replacementRange: editor.selectedRange())
      page.activeCell?.finish(cancel: false)
      page.root.layoutSubtreeIfNeeded()
      // MySQL spells out the inherited collation in SHOW CREATE TABLE.
      let encoding: String
      switch image {
      case "mysql:8.4": encoding = " COLLATE utf8mb4_unicode_ci"
      case "mariadb:10.11": encoding = ""
      default: schemaFailure("unexpected fixture image")
      }
      let expected = """
        ALTER TABLE `sqlpier_ci`.`pier_field_save`
          MODIFY COLUMN `remark` VARCHAR(128)\(encoding) DEFAULT NULL COMMENT 'remark';
        """
      check(page.saveColumns.isEnabled, "save button")
      check(page.text.string == expected, "SQL preview differs from fixture")
      guard let neighbor = table.view(atColumn: name, row: 0, makeIfNecessary: true) else { schemaFailure("neighbor") }
      let position = grid.position, reloads = table.fullReloads, treeLoads = ws.tree.fullReloads
      let generation = ws.refreshID, directory = ws.directory
      table.changedRows = []
      page.saveColumns.performClick(nil)
      waitForSchema("updated draft baseline") {
        page.acceptsInlineInput && !page.hasInlineChanges && page.inlineColumns?.value(1, .length) == "128"
      }
      waitForSchema("updated tree field") { remark.detail.lowercased() == "varchar(128)" }
      page.root.layoutSubtreeIfNeeded()
      check(ws.refreshID == generation && ws.directory === directory && ws.tree.fullReloads == treeLoads, "directory")
      check(node.measurement === measurement && node.children.first === fields && ws.tree.isItemExpanded(node), "tree")
      check(fields.children[1] === remark && fields.children[0] === sibling, "field nodes")
      check(page.panel.toolContent === page.root && page.grid.table === table && table.fullReloads == reloads, "grid")
      check(table.view(atColumn: name, row: 0, makeIfNecessary: true) === neighbor && table.changedRows == [1], "rows")
      check(table.selectedRow == 1 && position.widths == grid.position.widths && position.point == grid.position.point,
        "grid selection and geometry")
      check(page.panel.visibleWindow?.firstResponder === table && tab.job.isEmpty && tab.editor.string == "SELECT 1",
        "focus and editor")
      print("Schema save grid/tree reloads", table.fullReloads - reloads, ws.tree.fullReloads - treeLoads,
        "changed rows", table.changedRows?.count ?? -1, "field", remark.detail)
      page.dismiss()
    }

    /// 两个工作区共用运行句柄。不能让请求发起者的生命周期或写入中间态污染另一个窗口。
    func checkSharedSchema(_ owner: MainWindow) {
      checkTableNotifications(owner)
      checkTransactionBoundaries(owner)
      let id = "workspace:" + UUID().uuidString
      let profile: Object = ["id": UUID().uuidString, "workspaceID": id, "database": "sales",
        "name": "Schema", "revision": 2, "schemaRead": 1, "mode": "Auto"]
      let second = Workspace(profile, owner: owner, restore: true)
      second.newTab()
      let tab = second.current!
      let shape = TableShape(database: "sales", table: "orders", lite: false, view: false)
      let fields: Object = ["columns": ["Field", "Type", "Null", "Key", "Default", "Extra"],
        "rows": [["id", "int", "NO", "PRI", NSNull(), ""]] as Cells]
      var delayed: SchemaStore.Reply?, calls = [String](), delivered = 0
      let send: StartDelivery.Sender = { request, reply in
        precondition(request.str("op") == "schemaRead" && request.str("id") == id && request["sql"] == nil)
        calls.append(request.str("kind"))
        if request.str("kind") == "ddl" { delayed = reply } else { reply(.success(fields)) }
      }
      second.schemaSender = send
      second.readPart(.ddl, shape: shape, sql: shape.query(4)) { _ in }
      weak var prior: Workspace?
      autoreleasepool {
        let first = Workspace(profile, owner: owner, restore: true)
        first.newTab()
        prior = first
        first.schemaSender = send
        first.readPart(.columns, shape: shape, sql: shape.editFieldsSQL) { answer in
          if case .success = answer { preconditionFailure("关闭的工作区不应接收回包") }
        }
        second.readPart(.columns, shape: shape, sql: shape.editFieldsSQL) { answer in
          if case .success = answer { delivered += 1 }
        }
        first.stopBrowser()
        first.current?.close()
        SchemaStore.shared.detach(first)
      }
      precondition(calls == ["ddl"] && delayed != nil)
      delayed?(.failure(CancellationError()))
      delayed = nil
      precondition(delivered == 1 && calls == ["ddl", "columns"] && prior == nil)
      let catalog = EditorCatalog(), words = SQLVocabulary.shared(SQLDialect(lite: false))
      let source = "SELECT o. FROM orders o" as NSString
      var index = SQLTextIndex()
      index.reset(source, lite: false)
      let query = SQLCompletion(source, caret: 9, index: &index, vocabulary: words)!
      func complete() {
        var received = false
        catalog.lookup(query, tab: tab, options: EditorOptions(), manual: true) { items in
          received = items.contains { $0.name == "id" }
        }
        precondition(received)
      }
      complete()
      let count = calls.count
      let store = SchemaStore.shared
      weak var closed: Workspace?
      let (completed, unknown) = autoreleasepool {
        let writer = Workspace(profile, owner: owner, restore: true)
        writer.newTab()
        closed = writer
        let completed = store.beginCleanup(writer, tab: writer.current!)
        let unknown = store.beginCleanup(writer, tab: writer.current!)
        writer.stopBrowser()
        store.detach(writer)
        return (completed, unknown)
      }
      precondition(closed == nil && !store.canReuse(in: second, tab: tab))
      complete(); complete()
      precondition(calls.count == count + 2)
      completed(true)
      precondition(!store.canReuse(in: second, tab: tab))
      unknown(false)
      precondition(second.infoNeedsVerification && !store.canReuse(in: second, tab: tab))
      complete(); complete()
      precondition(calls.count == count + 4)
      store.verifiedByUser(second)
      complete(); complete()
      precondition(calls.count == count + 5 && store.canReuse(in: second, tab: tab))
      SchemaStore.shared.invalidate(id)
      print("QA schema shared: owner release, subscriber isolation, pending write, completion cache OK")
    }

    private func checkTransactionBoundaries(_ owner: MainWindow) {
      let shape = TableShape(database: "main", table: "fixture", lite: true, view: false)
      for sql in ["END", "COMMIT; BEGIN;", "ROLLBACK; BEGIN;"] {
        let profile: Object = ["id": UUID().uuidString, "sqlite": "fixture", "name": "Fixture",
          "revision": 1, "mode": "Manual"]
        let writer = Workspace(profile, owner: owner, restore: true)
        let reader = Workspace(profile, owner: owner, restore: true)
        for ws in [writer, reader] {
          ws.database = "main"
          ws.newTab()
          ws.catalogSender = { _, _ in preconditionFailure("Unexpected table read") }
        }
        let tab = writer.current!, other = reader.current!
        let request = TablePreviewRequest(shape: shape, revision: 1, refresh: reader.refreshID, offset: 0, limit: 100)
        other.tableSnapshot = TablePreview(request: request, columns: ["id"], rows: [["1"]], more: false, typed: true)
        tab.closeRisk.accepted(job: "fixture")
        tab.closeRisk.completed(job: "fixture", success: true, transactionActive: true)
        tab.recordGridWrite(shape, changesCount: true)
        var reads = 0, starts = 0
        reader.schemaSender = { _, reply in
          reads += 1
          reply(.success(["columns": ["Field", "Type", "Null", "Key", "Default", "Extra"],
            "rows": [["id", "INTEGER", "NO", "PRI", NSNull(), ""]] as Cells] as Object))
        }
        func readFields() {
          reader.readPart(.columns, shape: shape, sql: shape.editFieldsSQL) { _ in }
        }
        readFields(); readFields()
        precondition(reads == 1)
        tab.sendSubmission = { [weak tab] request, reply in
          precondition(request.str("op") == "start" && request.str("sql") == sql)
          starts += 1
          tab?.pageLoading = true
          reply(.success(["job": "fixture", "lease": "fixture"]))
        }
        tab.runSQL(sql, origin: .editor)
        tab.pageLoading = false
        precondition(tab.running && !tab.deferredGridWrites.isEmpty)
        let chained = sql.contains("BEGIN")
        let reply: Object = ["done": true, "sets": chained ? 2 : 1, "error": NSNull(),
          "transactionActive": chained, "rows": Cells()]
        tab.showPage(reply)
        precondition(starts == 1 && tab.deferredGridWrites.isEmpty && tab.closeRisk.mayRollback == chained)
        precondition((other.staleTableRequest == nil) == sql.hasPrefix("ROLLBACK"))
        readFields()
        tab.showPage(reply)
        readFields()
        precondition(reads == 2)
      }
    }

    private func checkTableNotifications(_ owner: MainWindow) {
      let profile: Object = ["id": UUID().uuidString, "name": "Fixture", "database": "sales",
        "revision": 6, "mode": "Manual"]
      let a = TableShape(database: "sales", table: "a", lite: false, view: false)
      let b = TableShape(database: "sales", table: "b", lite: false, view: false)
      let measurement = TableMeasurement(.exact(800))
      var reads = [String]()
      func workspace(_ revision: Int = 6) -> Workspace {
        var config = profile
        config["revision"] = revision
        let ws = Workspace(config, owner: owner, restore: true)
        ws.database = "sales"
        ws.directorySender = { _, _ in preconditionFailure("unexpected catalog reopen") }
        ws.catalogSender = { _, _ in preconditionFailure("unexpected row or count read") }
        ws.schemaSender = { request, reply in
          reads.append(request.str("sql"))
          precondition(request.str("sql") == a.editFieldsSQL)
          reply(.success(["columns": ["Field", "Type", "Null", "Key", "Default", "Extra"],
            "rows": [["id", "int", "NO", "PRI", NSNull(), ""]] as Cells] as Object))
        }
        ws.newTab(sql: "SELECT 123")
        return ws
      }
      func bind(_ ws: Workspace, _ shape: TableShape) -> QueryPane {
        let tab = ws.current!
        tab.bindTable(shape)
        tab.dedicatedObject?.measurement = measurement
        tab.mode = "classic.table_data"
        tab.previewTarget = shape.target
        let filter = try! TableFilter.make(text: "1", rules: [], matchAny: false, columns: ["id"], lite: false)
        let request = TablePreviewRequest(shape: shape, revision: ws.profile.num("revision"), refresh: ws.refreshID,
          offset: 200, limit: 100, filter: filter, sort: TableSort.none.selecting(0, from: ["id"], extending: false))
        let page = TablePreview(request: request, columns: ["id"], rows: [["1"]], more: true, typed: true,
          fields: [["id", "int", "NO", "UNI", NSNull(), ""]], uniqueKey: [0])
        tab.tableSnapshot = page
        tab.tableBar.show(request, page: page)
        return tab
      }
      let writer = workspace(), reader = workspace(), another = workspace(7)
      let source = writer.current!, other = bind(reader, b), old = bind(another, a)
      let store = SchemaStore.shared
      let first = store.beginCopy(to: profile, tables: [Data(a.target.utf8)])
      let second = store.beginCopy(to: profile, tables: [Data(a.target.utf8)])
      first(true)
      first(false)
      precondition(!reader.infoNeedsVerification && !store.canReuse(in: reader, tab: other, shape: a))
      precondition(store.canReuse(in: reader, tab: other, shape: b) && store.canReuse(in: another, tab: old, shape: a))
      second(false)
      precondition(reader.infoNeedsVerification && !another.infoNeedsVerification)
      store.verifiedByUser(another)
      precondition(reader.infoNeedsVerification && store.canReuse(in: another, tab: old))
      store.verifiedByUser(writer)
      precondition(store.canReuse(in: reader, tab: other, shape: a))
      let snapshot = other.tableSnapshot!, generation = reader.refreshID
      reader.newTab()
      let peer = bind(reader, a), page = peer.tableSnapshot!
      reader.columnOptions.replace(["old_label", "shared_id"], for: a.table)
      reader.columnOptions.replace(["other_label", "shared_id"], for: b.table)
      reader.columnOptions.prefetched = ["old_label", "other_label", "not_yet_opened"]
      another.columnOptions.replace(["old_label"], for: a.table)
      func suggests(_ name: String, in tab: QueryPane) -> Bool {
        tab.editor.localObjects(name).contains { $0.kind == .column && $0.name == name }
      }
      writer.search.stringValue = "keep"
      func change(_ sql: String, _ effect: TableChange.Alteration) {
        writer.tableChanged(try! .alter(a, sql: sql, alteration: effect),
          from: source, reveal: true)
        precondition(reader.refreshID == generation && writer.search.stringValue == "keep")
        precondition(other.tableSnapshot?.snapshotID == snapshot.snapshotID && other.tableBar.request == snapshot.request)
        precondition(other.dedicatedObject?.measurement === measurement && other.staleTableRequest == nil)
        precondition(old.tableSnapshot?.uniqueKey == [0] && old.staleTableRequest == nil)
      }
      change("ALTER TABLE \(a.target) COMMENT='memo';", .comment)
      precondition(reads.isEmpty && peer.tableSnapshot?.uniqueKey == [0])
      let index = IndexDraft(shape: a, columns: [.init(name: "id", type: "int")], name: "ix")
      change(try! index.sql(), .keys)
      precondition(suggests("old_label", in: peer) && suggests("not_yet_opened", in: peer))
      precondition(reads == [a.editFieldsSQL] && peer.tableSnapshot?.uniqueKey.isEmpty == true)
      precondition(peer.tableSnapshot?.snapshotID == page.snapshotID && peer.staleTableRequest == nil)
      precondition(peer.tableSnapshot?.fields.first?[3] as? String == "PRI")
      precondition(peer.dedicatedObject?.measurement === measurement)
      func terminal(_ end: SQLScript.TransactionEnd?, success: Bool = true) {
        source.closeRisk.accepted(job: "fixture")
        source.closeRisk.completed(job: "fixture", success: success, transactionActive: true, autoCommit: true)
        source.finishGridTransaction(end)
      }
      terminal(nil)
      source.recordGridWrite(a, changesCount: true)
      terminal(nil) // ROLLBACK TO SAVEPOINT
      terminal(.commit, success: false)
      precondition(!source.deferredGridWrites.isEmpty && peer.staleTableRequest == nil)
      terminal(.rollback)
      precondition(source.deferredGridWrites.isEmpty && peer.dedicatedObject?.measurement === measurement)
      source.recordGridWrite(a, changesCount: false)
      terminal(.commit)
      precondition(source.closeRisk.mayRollback && peer.staleTableRequest == peer.requestNumber)
      precondition(peer.dedicatedObject?.measurement === measurement && old.staleTableRequest == nil)
      source.recordGridWrite(a, changesCount: true)
      terminal(.commit)
      precondition(peer.dedicatedObject?.measurement == nil && old.dedicatedObject?.measurement === measurement)
      peer.staleTableRequest = nil
      peer.dedicatedObject?.measurement = measurement
      DatabaseCopy.publish([["to": "sales", "table": "a", "report": ["updated": 1]]], to: profile)
      precondition(peer.staleTableRequest == peer.requestNumber && peer.dedicatedObject?.measurement === measurement)
      DatabaseCopy.publish([["to": "sales", "table": "a", "report": ["inserted": 1, "failed": true] as Object]],
        to: profile)
      precondition(peer.dedicatedObject?.measurement == nil && old.dedicatedObject?.measurement === measurement)
      change("ALTER TABLE \(a.target) RENAME COLUMN \(SQL.ident("old_label")) TO \(SQL.ident("label"));", .columns)
      precondition(!suggests("old_label", in: peer) && !suggests("old_label", in: other))
      precondition(suggests("shared_id", in: peer) && suggests("other_label", in: peer))
      precondition(suggests("not_yet_opened", in: peer) && suggests("old_label", in: old))
      reader.columnOptions.replace(["label", "shared_id"], for: a.table)
      precondition(suggests("label", in: other))
      precondition(peer.tableSnapshot?.catalogState == .changed && GridSource(peer) == nil)
      precondition(reads.count == 1 && peer.editor.string.isEmpty && source.editor.string == "SELECT 123")

      let paused = reader.restorePage(MainWindow.SavedTab(reader.selectedPage!), trusted: false)
      precondition(paused.pausedTitle?.stringValue == a.target)
      peer.dedicatedObject?.measurement = measurement
      writer.tableChanged(try! .rename(a, to: "after"), from: source, reveal: false)
      let renamed = TableShape(database: "sales", table: "after", lite: false, view: false)
      precondition(paused.paused != nil && paused.pausedTitle?.stringValue == renamed.target)
      precondition(suggests("label", in: peer))
      precondition(peer.tableName == renamed.table && peer.tableSnapshot == nil && peer.dedicatedObject?.measurement == nil)
      precondition(peer.tableBar.request?.shape.target == renamed.target && peer.stoppedPreview == peer.tableBar.request)
      precondition(other.tableSnapshot?.snapshotID == snapshot.snapshotID && old.tableName == a.table)
      peer.dedicatedObject?.measurement = measurement
      writer.tableChanged(try! .removeTable(renamed, empty: false), from: source, reveal: false)
      precondition(!suggests("label", in: peer) && suggests("shared_id", in: other))
      precondition(peer.dedicatedObject?.measurement == nil)
      peer.previewLoading = true
      peer.tableDefinitionChanged(renamed, keysOnly: true)
      precondition(!peer.previewLoading && !peer.detailBox.isHidden && peer.detail.string == L("structure.changed"))
      checkResultDraft(workspace(8), a)
      checkDirectoryNodes(workspace(9))
      checkReturnAfterAlter(workspace(10), a)
      for lite in [false, true] { checkDirectoryDelivery(owner, lite: lite) }
      print("QA: table-local schema, row keys, counts, cross-window transactions, revision isolation OK")
    }

    private func checkReturnAfterAlter(_ ws: Workspace, _ shape: TableShape) {
      let tab = ws.current!, page = ws.selectedPage!, grid = tab.preview, table = grid.table
      ws.frame.size = NSSize(width: 1050, height: 650)
      ws.layoutPanels()
      tab.bindTable(shape)
      let limit = tab.tableBar.limit
      let filter = try! TableFilter.make(text: "", rules: [.init("id", .greater, "0")],
        matchAny: false, columns: ["id"], lite: shape.lite)
      let request = TablePreviewRequest(shape: shape, revision: ws.profile.num("revision"), refresh: ws.refreshID,
        offset: 200, limit: limit, filter: filter, sort: TableSort.none.selecting(0, from: ["id"], extending: false))
      let rows = (201...(200 + limit)).map { [String($0)] }
      let snapshot = TablePreview(request: request, columns: ["id"], rows: rows, more: false, typed: true,
        fields: [["id", "int", "NO", "PRI", NSNull(), ""]])
      let count = TableMeasurement(.exact(UInt64(200 + limit)))
      tab.dedicatedObject?.measurement = count
      tab.tableSnapshot = snapshot
      tab.mode = "classic.table_data"
      tab.tableBar.show(request, page: snapshot)
      precondition(tab.showSection("classic.table_data", refresh: false) && tab.previewActive)
      tab.layoutSubtreeIfNeeded()
      table.tableColumns[0].width = 170
      tab.previewFind.search.stringValue = "275"
      tab.previewFind.update()
      table.scrollRowToVisible(75)
      let before = grid.position, reloads = table.fullReloads, tree = ws.tree.fullReloads
      precondition(before.point.y > 0 && table.selectedRow == 74 && GridSource(tab) != nil)
      var operations = [String]()
      var pageRows = rows
      tab.sendSubmission = { _, _ in preconditionFailure("editor SQL replayed") }
      tab.sendTableRead = { frame, reply in
        let op = frame.str("op")
        operations.append(op)
        switch op {
        case "start":
          precondition(!filter.isEmpty && frame.str("sql").contains(filter.clause))
          precondition(frame.str("sql").hasSuffix("OFFSET 200") && frame.str("sql").contains("ORDER BY"))
          reply(.success(["job": "page"]))
        case "page":
          reply(.success(["columns": ["id"], "rows": pageRows, "binaryCells": [[Int]](), "pages": 1, "done": true] as Object))
        case "release": reply(.success(true))
        default: preconditionFailure(op)
        }
      }
      ws.newTab(sql: "SELECT 12")
      let change = try! TableChange.alter(shape, sql: "ALTER TABLE \(shape.target) MODIFY COLUMN `id` INT NOT NULL;")
      ws.tableChanged(change, from: ws.current!, reveal: false)
      precondition(tab.staleTableRequest != nil && GridSource(tab) == nil && operations.isEmpty)
      ws.display(page)
      waitForControl { !tab.previewLoading }
      precondition(operations == ["start", "page", "release"] && tab.tableSnapshot?.request == request)
      precondition(tab.staleTableRequest == nil && GridSource(tab)?.keys == [0] && table.selectedRow == -1)
      precondition(tab.previewFind.search.stringValue == "275" && before.point == grid.position.point)
      precondition(before.widths == grid.position.widths && table.fullReloads == reloads)
      precondition(tab.dedicatedObject?.measurement === count && ws.tree.fullReloads == tree)
      precondition(tab.job.isEmpty && tab.editor.string == "SELECT 123")

      let owner = ws.owner!, previous = owner.active
      owner.active = ws
      defer { owner.active = previous }
      // Return a sorted page with a gap in the middle, then fill that gap.
      // Cells after the gap must follow the server's values, not the old offsets.
      tab.layoutSubtreeIfNeeded()
      table.scroll(NSPoint(x: 0, y: table.rect(ofRow: 75).midY - table.visibleRect.height / 2))
      table.layoutSubtreeIfNeeded()
      let position = grid.position.point
      precondition(table.visibleRect.contains(table.rect(ofRow: 74).origin), "missing row 74 in \(table.visibleRect)")
      let neighbor = table.view(atColumn: 0, row: 74, makeIfNecessary: false) as! GridField
      precondition(neighbor.stringValue == rows[74][0])
      func changedRow(_ kind: GridSave.Kind) {
        operations.removeAll()
        tab.gridEditing.acknowledged(GridSource(tab)!, destination: .init(row: 75, column: 0),
          message: "", affected: 1, expected: 1, kind: kind)
        precondition(tab.previewLoading && table.waitingRows != nil && GridSource(tab) == nil)
        waitForSchema("middle-row readback") { !tab.previewLoading }
        let cell = table.view(atColumn: 0, row: 75, makeIfNecessary: false) as? GridField
        precondition(grid.rows.count == pageRows.count && cell?.stringValue == pageRows[75][0])
        precondition(operations == ["start", "page", "release"] && tab.tableSnapshot?.request == request)
        precondition(table.view(atColumn: 0, row: 74, makeIfNecessary: false) === neighbor,
          "neighbor replaced on \(kind), \(position) -> \(table.visibleRect), row \(table.rect(ofRow: 74)), reloads \(table.fullReloads - reloads)")
        precondition(neighbor.stringValue == rows[74][0] && grid.position.point == position)
        precondition(table.fullReloads == reloads && ws.tree.fullReloads == tree && grid.position.widths == before.widths)
      }
      pageRows.remove(at: 75)
      changedRow(.delete)
      pageRows = rows
      changedRow(.insert)
      print("QA middle row: sorted and filtered page shifted both ways, neighbor retained, zero grid/tree reloads")

      // Deliver only the local success notification. The read is synthetic
      // and no TRUNCATE or user SQL may be submitted by this fixture.
      let cleared = try! TableChange.removeTable(shape, empty: true)
      let generation = ws.refreshID
      operations.removeAll()
      var pending: PreviewReadQueue.Completion?
      var superseded = [String]()
      tab.sendTableRead = { frame, reply in
        let op = frame.str("op")
        superseded.append(op)
        if op == "start" { pending = reply }
        else if op == "page" { reply(.success(["rows": [["stale"]], "done": true] as Object)) }
        else { reply(.success(true)) }
      }
      precondition(tab.showSection("classic.table_data", refresh: true, offset: 0))
      waitForSchema("pending navigation") { pending != nil }
      var incoming = Cells()
      tab.sendTableRead = { frame, reply in
        let op = frame.str("op")
        operations.append(op)
        switch op {
        case "start":
          let sql = frame.str("sql")
          precondition(sql.hasPrefix("SELECT ") && sql.hasSuffix("OFFSET 0"))
          precondition(sql.contains(filter.clause) && sql.contains("ORDER BY"))
          reply(.success(["job": "first-page"]))
        case "page":
          reply(.success(["columns": ["id"], "rows": incoming, "binaryCells": [[Int]](), "pages": 1,
            "done": true] as Object))
        case "release": reply(.success(true))
        default: preconditionFailure(op)
        }
      }
      func verifyReload() {
        guard tab.previewLoading else { schemaFailure("no read after empty") }
        waitForSchema("empty readback") { !tab.previewLoading }
        guard operations == ["start", "page", "release"], tab.tableSnapshot?.request.offset == 0,
          tab.tableSnapshot?.request.filter == request.filter, tab.tableSnapshot?.request.sort == request.sort,
          tab.staleTableRequest == nil, grid.rows.count == incoming.count, table.numberOfRows == incoming.count,
          table.fullReloads == reloads, ws.tree.fullReloads == tree, ws.refreshID == generation,
          grid.position.widths == before.widths, tab.editor.string == "SELECT 123", tab.job.isEmpty
        else { schemaFailure("empty table grid, reads \(operations), reloads \(table.fullReloads - reloads)") }
        operations.removeAll()
      }
      ws.tableChanged(cleared, from: tab, reveal: false)
      pending?(.success(["job": "superseded"]))
      pending = nil
      precondition(superseded == ["start", "cancel", "page", "release"])
      verifyReload()
      precondition(table.selectedRow == -1 && tab.dedicatedObject?.measurement == nil)
      incoming = [["401"]]
      ws.newTab(sql: "SELECT 12")
      ws.tableChanged(cleared, from: ws.current!, reveal: false)
      precondition(operations.isEmpty && !tab.previewLoading && tab.tableSnapshot?.emptied == true)
      ws.display(page)
      verifyReload()
      precondition(grid.rows.first?.first as? String == "401")
      precondition(tab.showSection("classic.table_data", refresh: true, offset: 0))
      tab.stopTableRead()
      ws.tableChanged(cleared, from: tab, reveal: false)
      tab.reconcilePreview(returning: true)
      precondition(!tab.previewLoading && tab.stoppedPreview != nil && operations.isEmpty)
      precondition(tab.showSection("classic.table_data", refresh: true, offset: 0))
      verifyReload()
      tab.closeRisk.accepted(job: "empty-transaction")
      tab.closeRisk.completed(job: "empty-transaction", success: true, transactionActive: true)
      ws.tableChanged(cleared, from: tab, reveal: false)
      tab.reconcilePreview(returning: true)
      precondition(!tab.previewLoading && operations.isEmpty && grid.rows.count == 1 && GridSource(tab) == nil)
      precondition(tab.gridEditing.status.stringValue == L("gridEdit.emptied"))
      print("QA empty: one filtered page, zero grid/tree reloads, late read discarded, user stop, hidden and transaction protected")
    }

    private func checkDirectoryNodes(_ ws: Workspace) {
      let kept = Node("b", "table"), group = Node(L("ui.columns"), "fields")
      let count = TableMeasurement(.exact(61))
      kept.loaded = true
      kept.measurement = count
      kept.children = [group]
      ws.nodes = [Node(L("ui.tables"), "group"), Node(L("ui.views"), "group")]
      ws.nodes[0].children = [kept]
      let browser = CatalogBrowser(workspace: ws, refresh: true, keepingDetails: true) { _, _ in
        preconditionFailure("Unexpected directory request")
      }
      func page(_ kind: Int) -> CatalogPage {
        let empty: Object = ["names": [String](), "start": 0, "total": 0]
        var groups = [empty, empty, empty]
        groups[kind] = ["names": ["b"], "start": 0, "total": 1]
        let data: Object = ["groups": groups, "version": 1, "count": 1, "finished": kind != 2,
          "cached": false, "namesReady": true, "verified": kind != 2]
        return try! CatalogPage(data, limit: CatalogPolicy.batch)
      }
      _ = browser.makeGroups(page(2), selected: nil)
      precondition(ws.nodes[0].children.first?.kind == "pending" && kept.kind == "table")
      _ = browser.makeGroups(page(0), selected: nil)
      precondition(ws.nodes[0].children.first === kept && kept.measurement === count && kept.children.first === group)
      let field = Node("kept_field", "column"), rows: Cells = [[field.title, "text"]]
      group.children = [field]
      group.columnRows = rows
      ws.columnOptions.replace([field.title], for: kept.title)
      let shape = TableShape(database: ws.database, table: kept.title, lite: false, view: false)
      var reads = 0
      ws.schemaSender = { request, reply in
        precondition(request.str("sql") == shape.editFieldsSQL)
        reads += 1
        reply(.success(["columns": ["Field", "Type"], "rows": rows] as Object))
      }
      ws.tableChanged(try! .alter(shape, sql: "ALTER TABLE \(shape.target) ROW_FORMAT=DYNAMIC;"),
        from: ws.current!, reveal: false)
      ws.requestChildren(kept)
      precondition(reads == 1 && group.children.first === field && ws.columnOptions.names == [field.title])
      _ = browser.makeGroups(page(1), selected: nil)
      precondition(ws.nodes[1].children.first?.measurement == nil && ws.nodes[1].children.first?.children.isEmpty == true)
    }

    /// Hold the catalog between the names and types replies (or before the
    /// SQLite page). No dedicated tab provides an alternate reference to b.
    private func checkDirectoryDelivery(_ owner: MainWindow, lite: Bool) {
      let database = lite ? "main" : "sales"
      var profile: Object = ["id": UUID().uuidString, "name": "Local", "revision": 2,
        "database": database, "databases": [database], "mode": "Manual"]
      if lite { profile["sqlite"] = "/fixture/isolated.sqlite" }
      let ws = Workspace(profile, owner: owner, restore: true)
      ws.newTab(sql: "SELECT 123")
      let shape = TableShape(database: database, table: "b", lite: lite, view: false)
      var reading = false, verified = false, pages = 0, offscreen = false
      var release: SchemaStore.Reply?
      let names = ["a", "b"]
      func rows(_ names: [String]) -> Object {
        ["done": true, "pages": 1, "rows": names.map { [$0, "table"] }]
      }
      ws.catalogSender = { request, reply in
        precondition(lite)
        switch request.str("op") {
        case "start":
          precondition(request.str("sql") == CatalogPolicy.objects(lite: true))
          reply(.success(["job": "list"]))
        case "page":
          pages += 1
          if reading { release = reply } else { reply(.success(rows(["b"]))) }
        case "release": reply(.success(true))
        default: preconditionFailure(request.str("op"))
        }
      }
      ws.directorySender = { request, reply in
        precondition(!lite)
        switch request.str("op") {
        case "catalogOpen": reply(.success(["catalog": UUID().uuidString]))
        case "catalogPage":
          pages += 1
          let pending = reading && !verified
          let list = offscreen ? ["a"] : reading ? names : ["b"]
          let empty: Object = ["names": [String](), "start": 0, "total": 0]
          var groups = [empty, empty, empty]
          groups[pending ? 2 : 0] = ["names": list, "start": 0, "total": list.count]
          reply(.success(["version": verified ? 2 : 1, "count": list.count, "groups": groups,
            "cached": false, "namesReady": true, "verified": !pending, "finished": !pending] as Object))
        case "catalogWait": release = reply
        case "catalogExact":
          precondition(offscreen && request.str("name") == "b" && release == nil)
          release = reply
        case "catalogRelease": reply(.success(true))
        default: preconditionFailure(request.str("op"))
        }
      }
      ws.installDatabases([database])
      ws.loadTables(force: true)
      guard let b = ws.nodes.first?.children.first, b.title == "b" else { preconditionFailure() }
      let fields = Node(L("ui.columns"), "fields")
      fields.loaded = true
      b.loaded = true
      b.children = [fields]
      b.measurement = TableMeasurement(.exact(13))
      ws.tree.reloadItem(b, reloadChildren: true)
      ws.tree.expandItem(b)
      let row = ws.tree.row(forItem: b)
      precondition(row >= 0 && ws.tree.isItemExpanded(b))
      ws.tree.selectRowIndexes([row], byExtendingSelection: false)
      reading = true
      ws.reloadTableDirectory()
      precondition(release != nil && ws.selected === b && ws.tree.isItemExpanded(b))
      GridWrite(shape: shape, changesCount: true).publish(to: profile)
      precondition(b.measurement == nil)
      verified = true
      if lite { release?(.success(rows(names))) }
      else { release?(.success(["version": 2, "finished": true])) }
      release = nil
      precondition(ws.nodes.first?.children.map(\.title) == names && ws.selected === b)
      precondition(ws.tree.isItemExpanded(b) && b.children.first === fields && b.measurement == nil)
      precondition(pages == (lite ? 2 : 3))
      if !lite {
        checkCachedTableKeys(ws, shape)
        let tab = ws.current!, page = tab.tableSnapshot!
        tab.bindTable(shape)
        tab.catalogObject = b
        b.measurement = TableMeasurement(.exact(14))
        var reads = 0
        ws.schemaSender = { request, done in
          precondition(request.str("sql") == shape.editFieldsSQL)
          reads += 1
          done(.success(["rows": page.fields]))
        }
        offscreen = true
        ws.search.stringValue = "a"
        ws.reloadTableDirectory()
        precondition(release != nil && tab.catalogObject == nil && tab.tableSnapshot?.catalogState == .checking)
        GridWrite(shape: shape, changesCount: true).publish(to: profile)
        tab.tableDefinitionChanged(shape, keysOnly: true)
        precondition(b.measurement == nil && reads == 0 && tab.tableSnapshot?.keys == .stale)
        release?(.success(["name": "b", "kind": "table"]))
        release = nil
        precondition(tab.catalogObject === b && ws.browserNode?.measurement == nil && ws.directory?.retained.isEmpty == true)
        precondition(tab.tableSnapshot?.catalogState == .current && tab.tableSnapshot?.keys == .current)
        precondition(tab.tableSnapshot?.snapshotID == page.snapshotID && reads == 1 && GridSource(tab)?.keys == [0])
        precondition(pages == 4 && tab.job.isEmpty && tab.editor.string == "SELECT 123")
      }
      ws.stopBrowser()
    }

    private func checkCachedTableKeys(_ ws: Workspace, _ shape: TableShape) {
      let tab = ws.current!
      let request = TablePreviewRequest(shape: shape, revision: ws.profile.num("revision"),
        refresh: ws.refreshID, offset: 0, limit: tab.tableBar.limit)
      let page = TablePreview(request: request, columns: ["id"], rows: [["1"]], more: false, typed: true,
        fields: [["id", "int", "NO", "UNI", NSNull(), ""]], uniqueKey: [0])
      tab.tableSnapshot = page
      var reads = 0
      ws.schemaSender = { request, done in
        precondition(request.str("sql") == shape.editFieldsSQL)
        reads += 1
        done(.success(["rows": [["id", "int", "NO", "PRI", NSNull(), ""]] as Cells]))
      }
      precondition(tab.showSection("ui.history"))
      tab.tableDefinitionChanged(shape, keysOnly: true)
      precondition(tab.tableSnapshot?.keys == .stale && reads == 0)
      precondition(tab.showSection("classic.table_data") && reads == 1)
      precondition(tab.tableSnapshot?.snapshotID == page.snapshotID && GridSource(tab)?.keys == [0])
      precondition(tab.editor.string == "SELECT 123" && tab.job.isEmpty)
    }

    private func checkResultDraft(_ ws: Workspace, _ shape: TableShape) {
      let tab = ws.current!
      tab.tableName = shape.table
      tab.job = "fixture"
      tab.lease = "fixture"
      tab.tableResult = true
      tab.typedPage = true
      tab.cols = ["id"]
      tab.fields = [["id", "int", "NO", "PRI", NSNull(), ""]]
      tab.pk = [0]
      tab.rows = [["1"]]
      tab.display = tab.rows
      tab.sendSubmission = { _, _ in preconditionFailure("Unexpected SQL submission") }
      let source = GridSource(tab)!
      var model = try! source.mutation(.update, row: tab.rows[0])
      model.stage(.init(mode: .text, text: "2"), at: 0)
      let editing = tab.gridEditing
      editing.draft = .init(source: source, row: 0, model: model)
      var requests = [String](), delayed = [SchemaStore.Reply]()
      ws.schemaSender = { request, done in
        requests.append(request.str("sql"))
        delayed.append(done)
      }
      tab.tableDefinitionChanged(shape, keysOnly: true)
      precondition(editing.visible && editing.hasEdits && editing.revert.isEnabled && !editing.save.isEnabled)
      precondition(tab.fetchingFields && !source.matches(tab) && requests == [shape.editFieldsSQL])
      delayed.removeFirst()(.success(["rows": [["id", "int", "NO", "UNI", NSNull(), ""]] as Cells]))
      precondition(requests == [shape.editFieldsSQL, shape.query(1)])
      delayed.removeFirst()(.success(["rows": Cells()]))
      precondition(tab.pk.isEmpty && editing.draft?.metadataChanged == true)
      precondition(!editing.save.isEnabled && editing.status.stringValue == L("row.stale"))
      tab.tableDefinitionChanged(shape, keysOnly: true)
      delayed.removeFirst()(.success(["rows": source.fields]))
      precondition(editing.draft?.metadataChanged == false && source.matches(tab))
      tab.tableDefinitionChanged(shape, keysOnly: true)
      delayed.removeFirst()(.success(["rows": [["id", "int", "NO", "UNI", NSNull(), ""]] as Cells]))
      tab.tableDefinitionChanged(shape)
      delayed.removeFirst()(.success(["rows": Cells()]))
      precondition(!tab.fetchingFields && tab.fields.isEmpty && tab.pk.isEmpty && !source.matches(tab))
      precondition(editing.visible && editing.hasEdits && !editing.sql.isHidden && editing.revert.isEnabled)
      editing.discard()
      precondition(!editing.pending && editing.canLeave() && tab.rows.first?.first as? String == "1")
      tab.fields = source.fields
      tab.pk = source.keys
      precondition(tab.showSection("ui.history"))
      tab.tableDefinitionChanged(shape, keysOnly: true)
      precondition(tab.resultKeys == .stale && delayed.isEmpty)
      precondition(tab.showResult(tab.set) && delayed.count == 1)
      tab.reconcilePreview()
      precondition(delayed.count == 1 && requests.last == shape.editFieldsSQL)
      delayed.removeFirst()(.success(["rows": source.fields]))
      precondition(GridSource(tab)?.keys == [0] && tab.job == "fixture")
    }

    /// 只统计界面应用合成回包的成本。延迟、握手和实际 SQL 次数由独立后台夹具测量。
    func measureSchemaPages(_ ws: Workspace, _ shape: TableShape, fields: Object, keys: Object, ddl: Object) {
      SchemaStore.shared.invalidate(ws.profile.executionID)
      let original = ws.schemaSender, selected = ws.selectedPage!, previous = ws.workPages
      var reads = 0
      ws.schemaSender = { request, reply in
        let sql = request.str("sql")
        reads += 1
        if sql == shape.query(0) { reply(.success(fields)) }
        else if sql == shape.query(1) { reply(.success(keys)) }
        else if sql == shape.query(4) { reply(.success(ddl)) }
        else if sql == InfoSection.comment.query(shape) {
          reply(.success(["columns": ["TABLE_COMMENT"], "rows": [["Daily ledger"]]] as Object))
        } else { preconditionFailure("Unexpected benchmark fetch") }
      }
      func memory(_ label: String) {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &info) { pointer in
          pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
          }
        }
        precondition(rc == KERN_SUCCESS)
        print("QA schema RSS KiB", label, info.resident_size / 1024, "reads", reads)
      }
      ws.showStructure(0)
      let page = ws.inspector!
      precondition(page.reload.style == .icon && page.reload.iconSize == 14 && !page.reload.isBordered)
      precondition(page.reload.frame.size == NSSize(width: 28, height: 28))
      precondition(abs(page.reload.frame.midY - page.segment.frame.midY) <= 0.5)
      precondition(page.reload.toolTip?.contains(L("ui.refreshView")) == true)
      guard ws.activeTool === page.panel, let owner = ws.owner else { preconditionFailure() }
      let save = owner.toolbar(owner.nativeBar, itemForItemIdentifier: .init("ui.save_sql"),
        willBeInsertedIntoToolbar: true)!
      precondition(save.view?.accessibilityLabel() == L("ui.save"))
      precondition(save.toolTip == Shortcuts.shared.help(["ui.save_sql_2"], title: L("ui.save")))
      func select(_ index: Int) {
        page.segment.selectedSegment = index
        page.selectSection()
        page.root.layoutSubtreeIfNeeded()
        page.root.displayIfNeeded()
        precondition(page.ready && (index == 4 ? !page.text.string.isEmpty : !page.grid.rows.isEmpty))
      }
      select(1); select(4); select(0)
      let initial = reads
      var samples = [UInt64]()
      for i in 0..<100 {
        autoreleasepool {
          let start = DispatchTime.now().uptimeNanoseconds
          select([4, 0, 1, 0][i % 4])
          samples.append((DispatchTime.now().uptimeNanoseconds - start) / 1000)
        }
      }
      print("QA schema switches 100, reads", reads - initial, "median µs", samples.sorted()[50], "p95 µs", samples.sorted()[94])
      precondition(initial == 3 && reads == initial)
      page.dismiss()
      memory("start")
      for i in 1...30 {
        autoreleasepool {
          ws.newTab(title: "Schema \(i)")
          let tab = ws.current!
          tab.showSection("classic.info")
          precondition(tab.infoPane?.data.fields.count == 3 && tab.infoPane?.data.indexes.count == 2)
          tab.infoPane?.toggle(.ddl)
          precondition(tab.infoPane?.data.ddl.isEmpty == false)
          tab.bottom.layoutSubtreeIfNeeded()
        }
        if i == 10 || i == 30 { memory("tabs-\(i)") }
      }
      precondition(ws.tabs.compactMap(\.infoPane).count == 1 && reads == initial)
      ws.display(selected)
      for tab in ws.tabs where tab !== selected.tab { tab.close() }
      ws.workPages = previous
      ws.refreshPageStrip()
      ws.schemaSender = original
      memory("closed")
    }
  }
#endif
