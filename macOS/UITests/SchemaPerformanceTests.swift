#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// 使用 tests/schema_metadata.py 的私有回环服务，验证实际能力协商、请求顺序和连接释放。
    func checkSchemaConnection() {
      let env = ProcessInfo.processInfo.environment
      guard backgroundTests, NSApp.activationPolicy() == .prohibited,
        Bundle.main.bundleIdentifier == "app.sqlpier.desktop.uitests",
        let folder = previewFolder, folder == env["SQLPIER_HOME"],
        URL(fileURLWithPath: folder).lastPathComponent.hasPrefix("pier-catalog-"),
        let profiles = try? RPC.call(["op": "list"]) as? [Object],
        let profile = profiles.first(where: { $0.str("id") == env["SQLPIER_SCHEMA_FIXTURE"] }),
        profile.str("host") == "127.0.0.1", profile.str("database") == "fixture",
        profile.str("user") == "fixture", profile.flag("readonly"), !profile.flag("remember"),
        !profile.flag("mcp"), profile.str("ssh").isEmpty else { exit(91) }
      installMenus()
      func wait(_ condition: () -> Bool) {
        let limit = Date().addingTimeInterval(6)
        while !condition() && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.002)) }
        precondition(condition())
      }
      let owner = MainWindow()
      windows.append(owner)
      menuTestWindow = owner
      owner.window?.alphaValue = 0
      owner.window?.ignoresMouseEvents = true
      wait { !owner.loadingStart }
      precondition(owner.workspaces.isEmpty && owner.active == nil)
      DispatchQueue.global(qos: .userInitiated).async {
        let binding = try? WorkspaceConnection.bind(profile)
        DispatchQueue.main.async {
          guard let binding, binding.profile.num("schemaRead") == 1 else { exit(92) }
          let ws = Workspace(binding.profile, owner: owner, restore: true)
          ws.connectionOwner = binding
          ws.database = "fixture"
          ws.newTab(sql: "SELECT 1")
          owner.workspaces.append(ws)
          owner.activate(ws)
        }
      }
      wait { owner.active != nil }
      let ws = owner.active!
      precondition(owner.workspaces.count == 1 && ws.profile.executionID.hasPrefix("workspace:"))
      let tab = ws.current!, shape = TableShape(database: "fixture", table: "orders", lite: false, view: false)
      tab.sendSubmission = { _, _ in preconditionFailure("结构快捷键不能提交 SQL") }
      let start = ProcessInfo.processInfo.systemUptime
      func elapsed() -> Int { Int((ProcessInfo.processInfo.systemUptime - start) * 1000) }
      ws.presentStructure(shape)
      let page = ws.inspector!
      wait { page.ready }
      let first = elapsed()
      wait { page.copySQL.isEnabled && !page.ddl.isEmpty }
      let all = elapsed()
      let column = page.grid.table.tableColumns[0]
      column.width = 203
      page.toggleAdvanced()
      let collation = page.grid.table.tableColumns.first { $0.identifier.rawValue == "2" }!
      precondition(page.advanced.selected && !collation.isHidden)
      let generation = ws.refreshID
      ws.presentStructure(shape, 1)
      wait { page.ready && page.page == 1 }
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
      wait { page.ready }
      precondition(page.text.selectedRange() == selection && ws.refreshID == generation && tab.job.isEmpty)
      page.dismiss()
      ws.stopBrowser()
      tab.close()
      ws.connectionOwner = nil
      precondition(ws.connectionOwner == nil && pendingCloses == 0)
      print("Schema loopback first/ready ms", first, all)
    }

    /// 两个工作区共用运行句柄。不能让请求发起者的生命周期或写入中间态污染另一个窗口。
    func checkSharedSchema(_ owner: MainWindow) {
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
