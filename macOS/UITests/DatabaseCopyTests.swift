#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// The engine runner supplies only its temporary service PID and the two
    /// synthetic profile IDs. Refuse non-fixture hosts and stored credentials.
    func checkCopyEngine() {
      let env = ProcessInfo.processInfo.environment
      guard backgroundTests, NSApp.activationPolicy() == .prohibited,
        Bundle.main.bundleIdentifier == "app.sqlpier.desktop.uitests",
        let folder = previewFolder, folder == env["SQLPIER_HOME"],
        URL(fileURLWithPath: folder).lastPathComponent.hasPrefix("pier-copy-"),
        let ping = try? RPC.call(["op": "ping"]) as? Object,
        String(ping.num("pid")) == env["SQLPIER_COPY_PID"], ping.num("databaseCopy") == 1,
        let profiles = try? RPC.call(["op": "list"]) as? [Object]
      else { exit(91) }
      installMenus()
      func wait(_ label: String, _ ready: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !ready() && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        precondition(ready(), label)
      }
      func profile(_ field: String, suffix: String) -> Object {
        guard let p = profiles.first(where: { $0.str("id") == env[field] }),
          p.str("host") == "127.0.0.1", p.str("database") == "sqlpier_ci", p.str("user") == "pier",
          p.str("name").hasPrefix("sqlpier-copy-"), p.str("name").hasSuffix(suffix),
          !p.flag("remember"), !p.flag("mcp"), p.str("ssh").isEmpty else { exit(92) }
        return p
      }
      let selected = [profile("SQLPIER_COPY_SOURCE", suffix: "-a"), profile("SQLPIER_COPY_TARGET", suffix: "-b")]
      final class Bindings { var values = [WorkspaceConnection]() }
      let pair = Bindings()
      DispatchQueue.global(qos: .userInitiated).async {
        guard let bindings = try? selected.map(WorkspaceConnection.bind) else { exit(92) }
        DispatchQueue.main.async { pair.values = bindings }
      }
      wait("bind") { pair.values.count == 2 }
      let owner = MainWindow()
      windows.append(owner)
      menuTestWindow = owner
      owner.window?.alphaValue = 0
      owner.window?.ignoresMouseEvents = true
      // Install the two intended workspaces before the asynchronous start
      // screen can open the sample database and leave its session alive.
      func attach(_ binding: WorkspaceConnection) -> Workspace {
        let ws = Workspace(binding.profile, owner: owner, restore: true)
        ws.connectionOwner = binding
        ws.newTab(sql: "SELECT 31;")
        owner.workspaces.append(ws)
        return ws
      }
      let source = attach(pair.values[0])
      let target = attach(pair.values[1])
      pair.values.removeAll()
      owner.activate(source)
      wait("startup") { !owner.loadingStart }
      precondition(owner.workspaces.count == 2 && owner.active === source)
      owner.window?.makeKeyAndOrderFront(nil)
      source.openDatabaseCopy(database: "sqlpier_ci", table: "batch_rows")
      let page = owner.toolsOpen.last?.controller as! DatabaseCopy
      wait("base table catalog") { page.catalog == nil }
      guard let tables = page.names else { preconditionFailure("Missing base table catalog") }
      precondition(page.problem.isEmpty && tables.contains("batch_rows") && !tables.contains("sample_view"))
      precondition(page.active?.selectedCount == 1 && page.target?.executionID == target.profile.executionID)
      page.mode.selectItem(at: 2)
      page.conflict.selectItem(at: 1)
      page.changed()
      page.primary.performClick(nil)
      wait("review") { page.job?.busy == false }
      guard let job = page.job, job.canStart, job.items.count == 1, let item = job.items.first,
        item.str("from") == "sqlpier_ci", item.str("to") == "sqlpier_ci",
        item.str("table") == "batch_rows", item.str("action") == "merge", item.str("conflict") == "update",
        !job.status.flag("destructive") else { exit(93) }
      page.primary.performClick(nil)
      wait("execute") { !job.busy }
      guard job.phase == .finished, let row = job.items[0]["report"] as? Object,
        row.flag("verified"), row.num("updated") == 1, row.num("unchanged") == 722
      else { exit(94) }
      page.close()
      precondition(source.current?.editor.string == "SELECT 31;")
      for ws in [source, target] {
        ws.stopBrowser()
        ws.current?.close()
        ws.connectionOwner = nil
      }
      wait("workspace release") { self.pendingCloses == 0 }
      print("Desktop database copy verified", Language.current.locale)
    }

    /// Private, background-only AppKit fixture. All catalog and copy frames
    /// are answered in memory. No user profile or SQL statement is submitted.
    func checkDatabaseCopy(_ folder: String) {
      precondition(backgroundTests && NSApp.activationPolicy() == .prohibited)
      let owner = MainWindow()
      let window = owner.window!
      window.alphaValue = 0
      window.ignoresMouseEvents = true
      windows.append(owner)
      defer {
        window.orderOut(nil)
        windows.removeAll { $0 === owner }
      }
      func workspace(_ name: String, _ readOnly: Bool) -> Workspace {
        let profile: Object = [
          "id": UUID().uuidString, "name": name, "host": "localhost", "port": 3306,
          "user": "fixture", "revision": 3, "mode": "Manual", "readonly": readOnly,
          "database": "sales", "databases": ["sales", "support"],
        ]
        let ws = Workspace(profile, owner: owner, restore: true)
        ws.newTab(sql: "SELECT 31;")
        owner.workspaces.append(ws)
        return ws
      }
      let ws = workspace("Studio", true)
      let target = workspace("Sandbox", false)
      owner.activate(ws)
      window.makeKeyAndOrderFront(nil)
      precondition(owner.permits("menu.databaseCopy") && !owner.permits("menu.copyToDatabase"))
      let token = UUID().uuidString
      var calls = [String]()
      var accepted = ""
      var action = "merge"
      var callback: ((Result<Any, Error>) -> Void)?
      let names = ["customers", "orders", "order_lines", "returns"]
      var support = ["customers", "tickets"]
      var holdPage = false, failPage = false
      var latePage: (() -> Void)?
      func response(_ state: String) -> Object {
        let completed = state == "finished"
        let items: [Object] = ["orders", "order_lines"].map { name in
          ["from": "sales", "to": "archive", "table": name,
            "action": action, "conflict": name == "orders" ? "update" : "skip", "createDatabase": false,
            "report": ["inserted": completed ? 17 : 0, "updated": completed ? 2 : 0,
              "created": completed && action == "rebuild", "dropped": completed && action == "rebuild" && name == "orders",
              "unknown": state == "unknown",
              "skipped": completed ? 4 : 0, "verified": completed, "done": completed] as Object]
        }
        return ["items": items, "phase": state, "offset": 0, "total": 2, "complete": completed ? 2 : 0,
          "destructive": action == "rebuild", "actionable": action != "skip", "stage": "rows", "current": 0]
      }
      ws.catalogSender = { request, reply in
        let op = request.str("op")
        calls.append(op)
        switch op {
        case "catalogOpen":
          precondition(request.flag("refresh"))
          reply(.success(["catalog": request.str("database")]))
        case "catalogPage":
          if failPage { reply(.failure(PierError("offline"))); return }
          let list = request.str("catalog") == "support" ? support : names
          let base: Object = ["names": list, "start": 0, "total": list.count]
          let empty: Object = ["names": [String](), "start": 0, "total": 0]
          let page: Object = ["groups": [base, empty, empty], "version": 2, "count": list.count,
            "finished": true, "cached": false, "namesReady": true, "verified": true]
          if holdPage { latePage = { reply(.success(page)) } }
          else { reply(.success(page)) }
        case "catalogRelease", "copyRelease": reply(.success(true))
        case "copyPlan":
          let spec = request["spec"] as! Object
          let mappings = spec["mappings"] as! [Object]
          precondition(mappings.count == 1 && mappings[0].str("to") == "archive")
          precondition((spec["source"] as! Object).str("id") == ws.profile.executionID)
          precondition((spec["target"] as! Object).str("id") == target.profile.executionID)
          precondition(mappings[0]["tables"] as? [String] == ["order_lines", "orders"])
          if action == "merge" {
            precondition((mappings[0]["conflicts"] as? [String: String]) == ["orders": "update"])
          }
          reply(.success(["job": token]))
        case "copyStatus":
          if request["detail"] != nil {
            reply(.success(["sql": "DROP TABLE `archive`.`orders`;\nCREATE TABLE `archive`.`orders` (`id` INT);"]))
          } else {
            reply(.success(response("ready")))
          }
        case "copyStart":
          precondition(accepted.isEmpty && !request.flag("rebuild") && request.flag("confirmed"))
          accepted = request.str("requestID")
          callback = reply
        case "copyReceipt":
          precondition(request.str("requestID") == accepted)
          reply(.success(response("finished")))
        default: preconditionFailure(op)
        }
      }
      defer { ws.catalogSender = nil }
      let connection = owner.connectionMenu(ws)
      let command = connection.items.first { $0.identifier?.rawValue == "menu.databaseCopy" } as! CommandItem
      command.invoke()
      guard let tool = owner.toolsOpen.last?.controller as? DatabaseCopy else { preconditionFailure() }
      precondition(tool.targets.count == 1 && tool.target?.executionID == target.profile.executionID)
      precondition(!tool.primary.isEnabled && tool.names == names)
      precondition(tool.dbTable.numberOfRows == 2)
      tool.allDatabases.performClick(nil)
      precondition(tool.mappings.allSatisfy(\.included))
      tool.noDatabases.performClick(nil)
      func selectDatabase(_ index: Int) {
        tool.dbTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
      }
      selectDatabase(1)
      precondition(tool.active?.source == "support" && tool.names == support)
      selectDatabase(0)
      precondition(tool.active?.source == "sales" && tool.names == names)
      precondition(calls.filter { $0 == "catalogOpen" }.count == 2)
      tool.retry.performClick(nil)
      precondition(calls.filter { $0 == "catalogOpen" }.count == 3)
      func enter(_ tool: DatabaseCopy, _ input: NSTextField, _ value: String) {
        input.stringValue = value
        tool.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: input))
      }
      enter(tool, tool.database, "archive")
      tool.tables.selectRowIndexes(IndexSet(integersIn: 1...2), byExtendingSelection: false)
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: tool.panel.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
        isARepeat: false, keyCode: 49)!
      tool.tables.keyDown(with: event)
      precondition(tool.active?.selectedCount == 2)
      enter(tool, tool.tableSearch, "return")
      tool.actions[2].performClick(nil)
      precondition(tool.active?.selectedCount == 3)
      tool.actions[1].performClick(nil)
      precondition(tool.active?.selectedCount == 2)
      enter(tool, tool.tableSearch, "")
      tool.root.layoutSubtreeIfNeeded()
      let policy = tool.tables.view(atColumn: 2, row: 1, makeIfNecessary: true) as! NSPopUpButton
      policy.selectItem(at: 2)
      precondition(policy.sendAction(policy.action, to: policy.target))
      precondition(tool.active?.policy("orders") == .update)
      precondition(tool.active?.policy("order_lines") == nil)
      let sales = tool.active!
      holdPage = true
      tool.retry.performClick(nil)
      guard let latePage, tool.catalog != nil else { preconditionFailure() }
      holdPage = false
      selectDatabase(1)
      latePage()
      precondition(tool.names == support && tool.visible == support && tool.active?.selectedCount == 0)
      failPage = true
      selectDatabase(0)
      precondition(tool.active === sales && tool.names == nil && tool.visible.isEmpty && tool.retry.isEnabled)
      precondition(tool.tableHint.stringValue == L("catalog.incomplete") && tool.detail.stringValue == "offline")
      precondition(sales.selectedCount == 2 && sales.policy("orders") == .update)
      failPage = false
      selectDatabase(1)
      precondition(tool.names == support && tool.problem.isEmpty)
      selectDatabase(0)
      precondition(tool.active === sales && tool.names == names && tool.problem.isEmpty)
      precondition(sales.contains("orders") && sales.contains("order_lines") && sales.policy("orders") == .update)
      precondition(calls.filter { $0 == "catalogOpen" }.count == 6)
      precondition(calls.filter { $0 == "catalogRelease" }.count == 6)
      selectDatabase(1)
      support = []
      tool.retry.performClick(nil)
      selectDatabase(0)
      selectDatabase(1)
      precondition(tool.names == [] && tool.problem.isEmpty && tool.active?.total == 0)
      precondition(tool.tableHint.stringValue == L("copy.tableCount", ["n": "0", "total": "0", "shown": "0"]))
      precondition(calls.filter { $0 == "catalogOpen" }.count == 7)
      support = ["customers", "tickets"]
      tool.retry.performClick(nil)
      precondition(tool.names == support && tool.active?.total == support.count)
      selectDatabase(0)
      precondition(tool.active === sales && tool.names == names && sales.selectedCount == 2)
      precondition(calls.filter { $0 == "catalogRelease" }.count == 8)
      func capture(_ tool: DatabaseCopy, _ suffix: String, _ size: NSSize, _ appearance: NSAppearance.Name) {
        tool.panel.appearance = NSAppearance(named: appearance)
        tool.panel.setContentSize(size)
        tool.root.layoutSubtreeIfNeeded()
        let current = tool.job == nil ? tool.selection : tool.review
        for view in [tool.header, current, tool.footer] {
          for child in view.subviews where !child.isHidden {
            precondition(view.bounds.contains(child.frame), "Control outside copy form \(child.frame)")
          }
        }
        precondition(tool.detail.frame.maxX < tool.cancel.frame.minX)
        if let job = tool.job, !job.items.isEmpty {
          precondition(!tool.destinationName.isHidden && !tool.direction.isHidden)
          precondition(tool.origin.frame.maxX < tool.direction.frame.minX)
          precondition(tool.direction.frame.maxX < tool.destinationName.frame.minX)
          precondition(tool.reviewLabel.frame.maxX < tool.planActions.frame.minX)
          precondition(tool.planActions.intrinsicContentSize.width <= tool.planActions.frame.width)
          precondition(tool.detailTitle.isHidden || tool.detailTitle.frame.maxY < tool.resultBox.frame.minY)
          let visible = tool.results.tableColumns.filter { !$0.isHidden }
          precondition(visible.reduce(CGFloat(0)) { $0 + $1.width } <= tool.resultBox.frame.width)
          let single = tool.mappings.filter(\.included).count == 1
          let merge = job.items.contains { $0.str("action") == "merge" }
          precondition(tool.results.tableColumns[1].isHidden == single)
          precondition(tool.results.tableColumns[3].isHidden == !merge)
          precondition(visible.count == (tool.showingCounts ? 9 : 5) - (single ? 1 : 0) - (merge ? 0 : 1))
          for column in visible {
            let header = column.headerCell
            let reserve: CGFloat = header.alignment == .center ? 14 : 22
            let title = header.stringValue as NSString
            let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
            precondition(ceil(title.size(withAttributes: [.font: font]).width) + reserve <= column.width,
              "Truncated copy header \(title)")
          }
        }
        precondition(tool.tableBox.frame.height >= 180 && tool.dbBox.frame.maxX < tool.tableBox.frame.minX)
        snapshot(tool.root, "database-copy-" + suffix, folder)
      }
      let standard = NSSize(width: 940, height: 600)
      capture(tool, "selection", standard, .aqua)
      capture(tool, "small", tool.panel.contentMinSize, .darkAqua)
      tool.mode.selectItem(at: 1)
      tool.changed()
      precondition(!tool.conflict.isEnabled && tool.tables.tableColumns[2].isHidden)
      action = "skip"
      tool.primary.performClick(nil)
      precondition(tool.job?.phase == .ready && !tool.primary.isEnabled && tool.sqlBox.isHidden)
      precondition(tool.detail.stringValue == L("copy.allSkipped") && tool.reportText.stringValue == L("copy.skipNote"))
      capture(tool, "skip", tool.panel.contentMinSize, .darkAqua)
      let skipped = tool.results.view(atColumn: 4, row: 0, makeIfNecessary: true) as! ComparisonCell
      precondition(skipped.textField?.stringValue == L("copy.noAction") && tool.primary.style == .action)
      tool.back.performClick(nil)
      tool.existing.selectItem(at: 2)
      tool.changed()
      action = "rebuild"
      tool.primary.performClick(nil)
      precondition(tool.job?.canStart == true && !tool.destination.isEnabled)
      precondition(tool.primary.keyEquivalent.isEmpty && tool.primary.title == L("copy.rebuildNow"))
      precondition(tool.sql.string.hasPrefix("DROP TABLE") && !tool.sqlBox.isHidden)
      precondition(tool.primary.hasDestructiveAction && tool.detail.stringValue == L("copy.rebuildWarning"))
      precondition(tool.sharedName.isHidden && tool.targetLabel.stringValue.contains("Sandbox"))
      capture(tool, "rebuild", standard, .aqua)
      respondToAlert(false)
      tool.primary.performClick(nil)
      precondition(!calls.contains("copyStart") && tool.job?.canStart == true)
      owner.workspaces.removeAll { $0 === target }
      tool.primary.performClick(nil)
      precondition(tool.detail.stringValue == L("copy.changed") && !tool.primary.isEnabled)
      precondition(!calls.contains("copyStart"))
      owner.workspaces.append(target)
      tool.back.performClick(nil)
      precondition(tool.job == nil && tool.active?.selectedCount == 2)
      precondition(tool.direction.isHidden && tool.origin.stringValue == tool.caption(ws.profile))
      tool.mode.selectItem(at: 2)
      tool.changed()
      precondition(!tool.create.isEnabled && tool.options.existing == .keep && tool.conflict.isEnabled)
      action = "merge"
      tool.primary.performClick(nil)
      precondition(tool.job?.canStart == true && !tool.sql.string.contains("DROP TABLE"))
      precondition(tool.sqlBox.isHidden && tool.previewGrip.isHidden && !tool.primary.hasDestructiveAction)
      precondition(tool.reportText.stringValue == L("copy.note.update"))
      capture(tool, "merge", tool.panel.contentMinSize, .darkAqua)
      tool.primary.performClick(nil)
      precondition(tool.panel.submitting && tool.primary.isHidden && tool.cancel.isEnabled)
      precondition(tool.detailRow == nil && tool.sqlBox.isHidden && tool.detailTitle.isHidden)
      capture(tool, "running", standard, .aqua)
      callback?(.failure(PierError("offline")))
      callback = nil
      precondition(!tool.panel.submitting && tool.job?.phase == .missing && tool.back.isHidden)
      precondition(tool.primary.isEnabled && tool.primary.title == L("copy.checkReceipt"))
      tool.primary.performClick(nil)
      precondition(tool.job?.phase == .finished && tool.summary.stringValue.contains("34"))
      capture(tool, "finished", standard, .aqua)
      capture(tool, "finished-small", tool.panel.contentMinSize, .darkAqua)
      tool.cancel.performClick(nil)
      precondition(!tool.panel.presented && owner.toolsOpen.isEmpty)
      precondition(calls.filter { $0 == "copyStart" }.count == 1)
      precondition(calls.filter { $0 == "copyReceipt" }.count == 1)
      precondition(calls.filter { $0 == "copyRelease" }.count == 3)
      ws.openDatabaseCopy(database: "support", table: "customers")
      let single = owner.toolsOpen.last?.controller as! DatabaseCopy
      precondition(single.active?.source == "support" && single.active?.selectedCount == 1)
      precondition(single.active?.contains("customers") == true)
      single.close()

      // Reproduce a same-connection copy without touching a stored workspace.
      owner.activate(target)
      var examples = ["accounts", "customers", "invoices", "order_lines", "orders",
        "payment_methods", "products", "shipments", "suppliers"]
      var multiple = false
      var planning: ((Result<Any, Error>) -> Void)?
      var delayed: ((Result<Any, Error>) -> Void)?
      var details = [Int]()
      var retryingPreview = true
      var cleanup = [String]()
      target.catalogSender = { request, reply in
        let op = request.str("op")
        if retryingPreview && op.hasPrefix("copy") {
          cleanup.append(op)
          if op != "copyPlan" {
            precondition(request.str("job") == token)
            if cleanup.count <= 3 { reply(.failure(PierError("offline"))) }
            else if op == "copyStatus" { reply(.success(["phase": "cancelled"])) }
            else { reply(.success(true)) }
            return
          }
        }
        switch op {
        case "copyPlan":
          let spec = request["spec"] as! Object
          let mappings = spec["mappings"] as! [Object]
          precondition(mappings.count == (multiple ? 2 : 1))
          precondition((spec["source"] as! Object).str("id") == (spec["target"] as! Object).str("id"))
          planning = reply
        case "copyStatus":
          if let index = request["detail"] as? Int {
            details.append(index)
            if index == 1 { delayed = reply; return }
            let ddl = """
              CREATE TABLE \(SQL.qualified("sales_archive", examples[index])) (
                `id` bigint unsigned NOT NULL AUTO_INCREMENT,
                `order_id` bigint unsigned NOT NULL,
                `description` varchar(128) NOT NULL,
                `quantity` int NOT NULL DEFAULT 1,
                `unit_price` decimal(10,2) NOT NULL,
                PRIMARY KEY (`id`)
              ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
              """
            reply(.success(["sql": ddl]))
            return
          }
          let items: [Object] = examples.enumerated().map { i, table in
            let other = multiple && i > 4
            return ["from": other ? "support" : "sales", "to": other ? "support_archive" : "sales_archive",
              "table": table, "action": other ? "merge" : "create", "conflict": i == 5 ? "update" : "skip",
              "createDatabase": false, "report": Object()]
          }
          reply(.success(["items": items, "phase": "ready", "offset": 0, "total": items.count,
            "destructive": false, "actionable": true] as Object))
        default: ws.catalogSender!(request, reply)
        }
      }
      defer { target.catalogSender = nil }
      target.openDatabaseCopy(database: "sales")
      let page = owner.toolsOpen.last?.controller as! DatabaseCopy
      enter(page, page.database, "sales_archive")
      page.primary.performClick(nil)
      planning?(.success(["job": token]))
      precondition(page.job?.phase == .cleanupPending && page.back.isHidden && !page.primary.isHidden)
      precondition(page.primary.title == L("copy.retryCleanup") && page.primary.isEnabled)
      precondition(!page.emptyMessage.isHidden && page.emptyMessage.stringValue.contains(token))
      page.primary.performClick(nil)
      precondition(cleanup == ["copyPlan", "copyStatus", "copyCancel", "copyCancel", "copyStatus", "copyRelease"])
      precondition(page.job?.phase == .failed && !page.back.isHidden && page.primary.isHidden)
      retryingPreview = false
      page.back.performClick(nil)
      page.primary.performClick(nil)
      precondition(page.job?.phase == .planning && page.resultBox.isHidden && page.sqlBox.isHidden)
      planning?(.success(["job": token]))
      precondition(page.origin.stringValue == "sales" && page.destinationName.stringValue == "sales_archive")
      precondition(!page.sharedName.isHidden && page.sharedName.stringValue.contains("Sandbox"))
      precondition(page.planActions.stringValue == L("copy.action.create") + " × 9")
      precondition(page.results.tableColumns[0].title == L("ui.table"))
      precondition(page.primary.keyEquivalent.isEmpty && page.primary.style == .primary)
      precondition(page.primary.accessibilityLabel() == L("copy.start"))
      precondition(details == [0])
      page.results.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
      precondition(page.sql.string.isEmpty && delayed != nil)
      page.results.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
      delayed?(.success(["sql": "late"]))
      delayed = nil
      precondition(page.sql.string.hasPrefix("CREATE TABLE `sales_archive`.`order_lines`"))
      precondition(page.detailPath.stringValue.contains("`sales`.`order_lines`"))
      capture(page, "create", standard, .aqua)
      precondition(page.resultBox.contentSize.height >= page.results.rect(ofRow: 8).maxY)
      precondition(page.sql.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0,
        effectiveRange: nil) != nil)
      capture(page, "create-small", page.panel.contentMinSize, .darkAqua)
      capture(page, "create-compact", NSSize(width: 1024, height: 680), .aqua)
      capture(page, "create-compact-dark", NSSize(width: 1024, height: 680), .darkAqua)
      capture(page, "create-desktop-light", NSSize(width: 1440, height: 900), .aqua)
      capture(page, "create-desktop", NSSize(width: 1440, height: 900), .darkAqua)
      let height = page.sqlBox.frame.height
      page.previewGrip.resize(42)
      precondition(page.sqlBox.frame.height == height + 42 && page.results.selectedRow == 3)
      precondition(details == [0, 1, 3])
      page.back.performClick(nil)
      multiple = true
      page.allDatabases.performClick(nil)
      page.dbTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
      enter(page, page.database, "support_archive")
      page.primary.performClick(nil)
      planning?(.success(["job": token]))
      precondition(page.results.tableColumns[0].title == L("copy.table"))
      precondition(!page.sharedName.isHidden && page.origin.stringValue == "sales, support")
      precondition(page.destinationName.stringValue == "sales_archive, support_archive")
      precondition(page.planActions.stringValue.contains(L("copy.action.merge") + " × 4"))
      page.results.selectRowIndexes(IndexSet(integer: 5), byExtendingSelection: false)
      precondition(page.sqlBox.isHidden && page.sql.string.isEmpty && page.reportText.stringValue == L("copy.note.update"))
      capture(page, "multiple", page.panel.contentMinSize, .darkAqua)
      precondition(page.results.tableColumns[0].width >= 200 && page.results.tableColumns[1].width >= 200)
      page.results.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
      precondition(!page.sqlBox.isHidden && page.sql.string.contains("order_lines"))
      capture(page, "multiple-sql", standard, .aqua)
      page.back.performClick(nil)
      page.primary.performClick(nil)
      planning?(.failure(PierError("copy.columns")))
      planning = nil
      precondition(page.job?.phase == .failed && page.resultBox.isHidden && !page.emptyMessage.isHidden)
      precondition(page.emptyMessage.stringValue == L("copy.columns") && page.sqlBox.isHidden)
      capture(page, "failed", standard, .aqua)
      page.back.performClick(nil)
      precondition(page.job == nil && page.active?.target == "support_archive")
      page.close()
      multiple = false
      examples = ["orders"]
      target.openDatabaseCopy(database: "sales", table: "orders")
      let one = owner.toolsOpen.last?.controller as! DatabaseCopy
      enter(one, one.database, "sales_archive")
      one.primary.performClick(nil)
      planning?(.success(["job": token]))
      planning = nil
      precondition(one.reviewLabel.stringValue.hasSuffix(L("copy.oneTable")))
      precondition(one.sql.string.hasPrefix("CREATE TABLE `sales_archive`.`orders`"))
      capture(one, "single", standard, .aqua)
      one.close()
      // Same display name and endpoint, distinct live bindings and SSH routes.
      var remote = target.profile
      remote["id"] = UUID().uuidString
      remote["ssh"] = "archive-tunnel"
      remote["environment"] = "Production"
      remote["database"] = "archive"
      remote["databases"] = ["archive"]
      let archive = Workspace(remote, owner: owner, restore: true)
      archive.newTab()
      var directoryOpens = 0
      archive.catalogSender = { _, _ in preconditionFailure("Unexpected database or data page read") }
      archive.directorySender = { frame, reply in
        switch frame.str("op") {
        case "catalogOpen":
          precondition(frame.str("database") == "archive")
          directoryOpens += 1
          reply(.success(["catalog": UUID().uuidString]))
        case "catalogPage":
          let tables: Object = ["names": ["orders", "order_lines", "customers"], "start": 0, "total": 3]
          let empty: Object = ["names": [String](), "start": 0, "total": 0]
          reply(.success(["groups": [tables, empty, empty], "version": 1, "count": 3,
            "finished": true, "cached": false, "namesReady": true, "verified": true] as Object))
        case "catalogRelease": reply(.success(true))
        default: preconditionFailure(frame.str("op"))
        }
      }
      owner.workspaces.append(archive)
      archive.installDatabases(["archive"])
      archive.loadTables(force: true)
      guard let unrelated = archive.nodes.first?.children.first(where: { $0.title == "customers" }),
        let orders = archive.nodes.first?.children.first(where: { $0.title == "orders" })
      else { preconditionFailure("Missing archive fixture") }
      let before = TableMeasurement(.exact(81))
      unrelated.measurement = before
      orders.measurement = before
      archive.columnOptions.prefetched = ["order_only", "customer_only"]
      archive.columnOptions.replace(["order_only"], for: orders.title)
      let store = SchemaStore.shared
      action = "rebuild"
      for outcome in ["unknown", "finished", "missing"] {
        var operations = [String]()
        let opens = directoryOpens
        let copy = DatabaseCopy(target, database: "sales", table: nil) { request, reply in
          operations.append(request.str("op"))
          switch request.str("op") {
          case "copyPlan":
            let spec = request["spec"] as! Object
            precondition((spec["target"] as! Object).str("id") == remote.executionID)
            reply(.success(["job": token]))
          case "copyStart":
            precondition(request.flag("rebuild") && !store.canReuse(in: archive, tab: archive.current!))
            reply(.failure(PierError("offline")))
          case "copyReceipt": reply(.success(response(outcome)))
          default: ws.catalogSender!(request, reply)
          }
        }
        copy.show(owner, tab: target.current!)
        let caption = copy.destination.titleOfSelectedItem!
        precondition(caption.hasPrefix("2.") && caption.contains("SSH archive-tunnel"))
        precondition(caption.contains(profileLabel("Production")) && copy.destination.toolTip == caption)
        enter(copy, copy.database, "archive")
        copy.existing.selectItem(at: 2)
        copy.changed()
        copy.primary.performClick(nil)
        precondition(copy.targetLabel.stringValue.contains(caption) && copy.job?.canStart == true)
        let refresh = archive.refreshID
        respondToAlert(true)
        copy.primary.performClick(nil)
        precondition(copy.job?.phase == .missing && !store.canReuse(in: archive, tab: archive.current!))
        precondition(operations.last == "copyStart" && copy.detailRow == nil && copy.sqlBox.isHidden)
        precondition(store.canReuse(in: target, tab: target.current!))
        if outcome != "missing" { copy.primary.performClick(nil) }
        precondition(copy.job?.phase.rawValue == outcome && operations.filter { $0 == "copyStart" }.count == 1)
        precondition(operations.filter { $0 == "copyReceipt" }.count == (outcome == "missing" ? 0 : 1))
        if outcome != "finished" { respondToAlert(true) }
        copy.close()
        precondition(!copy.panel.presented && archive.infoNeedsVerification)
        precondition(archive.refreshID == refresh)
        precondition(directoryOpens == opens + (outcome == "finished" ? 1 : 0))
        if outcome == "finished" {
          precondition(orders.measurement == nil && archive.nodes.first?.children.contains { $0 === unrelated } == true)
          precondition(unrelated.measurement === before)
          precondition(archive.columnOptions.names == ["customer_only"])
          archive.refresh()
          precondition(store.canReuse(in: archive, tab: archive.current!))
        }
      }
      archive.stopBrowser()
      owner.workspaces.removeAll { $0 === archive }
      print("Database copy controls OK", Language.current.locale)
    }
  }
#endif
