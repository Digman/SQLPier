#if SQLPIER_UI_TESTS
  import AppKit

  private func mcpViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(mcpViews) }

  extension App {
    private func checkSettingsScroll(_ folder: String) {
      let panel = Settings()
      let window = panel.window!
      let original = Int(Preferences.rows)
      defer { Preferences.chooseRows(original) }
      window.setContentSize(window.contentMinSize)
      Preferences.chooseRows(28)
      panel.display(2)
      panel.root.layoutSubtreeIfNeeded()
      let grid = panel.previewScroll!
      let table = grid.documentView as! NSTableView
      let scroll = grid.enclosingScrollView!
      let document = scroll.documentView!
      precondition(scroll.documentVisibleRect.height < document.bounds.height)
      precondition(scroll.documentVisibleRect.maxY == document.bounds.maxY)
      precondition(!grid.hasVerticalScroller && table.numberOfRows == 6)
      precondition(ceil(table.rect(ofRow: 5).maxY) <= grid.contentSize.height)
      precondition(table.rect(ofColumn: table.numberOfColumns - 1).maxX <= grid.contentSize.width)
      // 离屏窗口首次绘制前，AppKit 可能忽略第一条滚轮事件。
      window.displayIfNeeded()
      let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
        wheel1: -70, wheel2: 0, wheel3: 0)!
      grid.scrollWheel(with: NSEvent(cgEvent: wheel)!)
      RunLoop.main.run(until: Date().addingTimeInterval(0.2))
      precondition(scroll.documentVisibleRect.maxY < document.bounds.maxY)
      document.scrollToVisible(grid.frame)
      precondition(scroll.documentVisibleRect.contains(grid.frame))
      snapshot(panel.root, "settings-table-bottom", folder)
      panel.display(5)
      precondition(scroll.documentVisibleRect.maxY == document.bounds.maxY)
      panel.display(2)
      precondition(scroll.documentVisibleRect.maxY == document.bounds.maxY)
      window.setContentSize(NSSize(width: 900, height: 740))
      precondition(scroll.documentVisibleRect.height == document.bounds.height)
      window.setContentSize(window.contentMinSize)
      precondition(scroll.documentVisibleRect.maxY == document.bounds.maxY)
      print("QA: settings page scrolling, full table sample, resize and page change OK")
    }

    private func checkMCPTabs(_ folder: String) {
      let panel = Settings(), window = panel.window!
      let version = Bundle.main.infoDictionary!["CFBundleShortVersionString"] as! String
      let online: Object = ["running": true, "version": version, "pid": 4242, "desktopOwner": Int(getpid()),
        "mcpHelper": ["version": version, "bridgeProtocol": 2] as Object,
        "mcpHttp": ["enabled": false, "running": false, "sessions": 0, "port": 0,
          "revision": UUID().uuidString] as Object,
        "mcp": ["bridgeProtocol": 2], "sqlPermissions": true, "sharedCount": 0, "stdioBridges": 31]
      typealias Reply = (Result<Any, Error>) -> Void
      var pending = [String: Reply]()
      panel.access.sender = { request, reply in
        let op = request.str("op")
        precondition(pending[op] == nil)
        pending[op] = reply
      }
      var lastAuditRequest = Object()
      panel.activitySender = { request, reply in
        let op = request.str("op")
        if op == "auditPage" { lastAuditRequest = request }
        precondition(pending[op] == nil)
        pending[op] = reply
      }
      func take(_ op: String) -> Reply { pending.removeValue(forKey: op)! }
      func nav() -> NSSegmentedControl {
        mcpViews(panel.root).compactMap { $0 as? NSSegmentedControl }
          .first { $0.action == #selector(Settings.onSubpage(_:)) }!
      }
      func choose(_ tab: Int) {
        let control = nav()
        control.selectedSegment = tab
        control.sendAction(control.action, to: control.target)
        precondition(panel.subpage == tab && !panel.ready && pending.count == 1)
      }
      func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: panel.root) }
      func reports() -> [NSTextView] {
        mcpViews(panel.root).compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }
      }
      func button(_ key: String) -> Button {
        mcpViews(panel.root).compactMap { $0 as? Button }.first { $0.title == L(key) }!
      }
      let normal = panel.root.bounds.size
      let sizes = [normal, window.contentMinSize, NSSize(width: 1440, height: 900), NSSize(width: 1024, height: 680)]
      var headers = [[NSRect]]()
      panel.display(3)
      let title = mcpViews(panel.root).compactMap { $0 as? NSTextField }.first { $0.stringValue == L("settings.mcp") }!
      for tab in 0...2 {
        if tab > 0 { choose(tab) }
        take("status")(.success(online))
        if tab == 0 { take("list")(.success(settings.access.records)) }
        if tab == 2 {
          let pane = panel.activity!
          pane.refresh()
          take("audit")(.success([Object]()))
          precondition(!panel.ready && pane.tasks.message.stringValue == L("ui.loading_2"))
          take("activity")(.success([Object]()))
          take("list")(.success([Object]()))
          precondition(pane.tasks.message.stringValue == L("settings.noTasks"))
          precondition(pane.audit.message.stringValue == L("settings.noAudit"))
          pane.refreshIfVisible()
          precondition(pending.isEmpty)
        }
        precondition(panel.ready && pending.isEmpty)
        let control = nav(), header = control.superview!
        let status = header.subviews.compactMap { $0 as? NSTextField }.first!
        let actions = header.subviews.compactMap { $0 as? Button }
        let content = header.subviews.compactMap { $0 as? Panel }.first!
        precondition(actions.count == 2 && status.stringValue.contains("4242") == (tab != 1))
        let texts = reports()
        precondition(texts.count == (tab == 1 ? 1 : 0))
        for (i, size) in sizes.enumerated() {
          window.appearance = NSAppearance(named: i == 1 ? .darkAqua : .aqua)
          window.setContentSize(size)
          panel.root.layoutSubtreeIfNeeded()
          let chrome = [frame(control), frame(status)] + actions.map(frame)
          if tab == 0 {
            headers.append(chrome)
            let pane = panel.access
            precondition(pane.search.frame.maxX < pane.environment.frame.minX)
            precondition(pane.environment.frame.maxX < pane.filter.frame.minX)
            for button in [pane.environment, pane.filter] {
              precondition(button.intrinsicContentSize.width <= button.frame.width)
            }
          }
          precondition(chrome == headers[i])
          precondition(frame(control).minX == frame(title).minX && frame(control).maxX == frame(title).maxX)
          precondition(frame(content).minX == frame(control).minX && frame(content).maxX == frame(control).maxX)
          precondition(frame(content).maxY < frame(control).minY)
          for text in texts {
            let scroll = text.enclosingScrollView!
            precondition(content.bounds.contains(scroll.frame) && scroll.frame.width == content.bounds.width)
            precondition(abs(text.frame.width - scroll.contentSize.width) < 1 && text.isSelectable && !text.isEditable)
          }
          if tab == 1 {
            let buttons = content.subviews.compactMap { $0 as? Button }
            precondition(buttons.count == 4 && buttons.allSatisfy { $0.frame.maxX == content.bounds.maxX })
            let fields = content.subviews.compactMap { $0 as? NSTextField }
            let versions = fields.first { $0.identifier?.rawValue == "mcp.components" }!
            let comparison = fields.first { $0.identifier?.rawValue == "mcp.comparison" }!
            let bridges = fields.first { $0.identifier?.rawValue == "mcp.stdio" }!
            let http = fields.first { $0.identifier?.rawValue == "mcp.httpStatus" }!
            precondition(versions.stringValue.contains(version) && !versions.stringValue.contains("PID"))
            precondition(comparison.stringValue.contains(L("mcpTest.matches")))
            precondition(bridges.stringValue == L("mcpTest.bridges", ["count": "31"]))
            precondition(http.stringValue == L("mcpHttp.off"))
            precondition(versions.frame.maxX < comparison.frame.minX && comparison.frame.maxX < button("mcpTest.details").frame.minX)
            precondition(bridges.frame.maxX < http.frame.minX)
            for field in [versions, comparison, bridges, http] {
              precondition(field.intrinsicContentSize.width <= field.frame.width + 1, field.stringValue)
            }
            let controls = content.subviews.filter { $0 is NSSegmentedControl || $0 is NSSwitch || $0 is Button }
            for control in controls {
              precondition(content.bounds.contains(control.frame))
              if control is NSSwitch { precondition(control.frame.width >= control.intrinsicContentSize.width) }
              precondition(!controls.contains { $0 !== control && $0.frame.intersects(control.frame) })
            }
            for field in content.subviews.compactMap({ $0 as? NSTextField }) {
              precondition(field.cell!.cellSize(forBounds: field.bounds).height <= field.frame.height)
            }
          } else if tab == 2 {
            let pane = panel.activity!
            precondition(frame(pane.tasks.root).minY > frame(pane.audit.root).maxY)
            for list in [pane.tasks, pane.audit] {
              let table = list.table, scroll = table.enclosingScrollView!
              precondition(list.root.bounds.contains(scroll.frame) && scroll.frame.height > 50)
              precondition(table.rect(ofColumn: table.numberOfColumns - 1).maxX <= scroll.contentSize.width + 1)
              precondition(list.search.frame.maxX < list.filter.frame.minX)
            }
          }
          if i < 2 { snapshot(panel.root, "mcp-tab-\(tab)-\(i)", folder) }
        }
        if tab == 1 {
          let mode = content.subviews.first { $0.identifier?.rawValue == "mcp.format" } as! NSSegmentedControl
          let transport = content.subviews.first { $0.identifier?.rawValue == "mcp.transport" } as! NSSegmentedControl
          for format in MCPConfiguration.allCases {
            mode.selectedSegment = format.rawValue
            mode.sendAction(mode.action, to: mode.target)
            precondition(texts[0].string == format.text(for: RPC.engine))
          }
          transport.selectedSegment = 1
          transport.sendAction(transport.action, to: transport.target)
          precondition(!button("mcpHttp.copy").isEnabled && !button("mcpTest.startCheck").isEnabled)
          precondition(texts[0].string == L("mcpHttp.disabled") && pending.isEmpty)
          var http = online
          http["mcpHttp"] = ["enabled": true, "running": true, "sessions": 28, "port": 49152,
            "revision": UUID().uuidString] as Object
          choose(1)
          take("status")(.success(http))
          precondition(button("mcpHttp.copy").isEnabled && button("mcpTest.startCheck").isEnabled)
          precondition(reports()[0].string.contains("Bearer ••••••••"))
          precondition(mcpViews(panel.root).contains { ($0 as? NSSwitch)?.state == .on })
          window.setContentSize(window.contentMinSize)
          snapshot(panel.root, "mcp-http", folder)
          func text(_ id: String) -> String {
            mcpViews(panel.root).compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == id }!.stringValue
          }
          precondition(text("mcp.httpStatus") == L("mcpHttp.sessions", ["count": "28"]))
          precondition(text("mcp.stdio") == L("mcpTest.bridges", ["count": "31"]))
          button("mcpTest.details").performClick(nil)
          let popover = panel.clients!.popover
          let detail = popover.contentViewController!.view
          let lines = mcpViews(detail).compactMap { ($0 as? NSTextField)?.stringValue }
          precondition(lines.contains(L("mcpTest.helper", ["helper": version])))
          precondition(lines.contains { $0.contains("PID 4242") && $0.contains(L("mcpTest.managed")) })
          precondition(lines.contains { $0.contains(L("mcpTest.external")) })
          precondition(!lines.joined().contains("Bearer"))
          snapshot(detail, "mcp-technical-details", folder)
          popover.close()
          var legacy = online
          legacy["version"] = "0.7.0"
          legacy["desktopOwner"] = NSNull()
          legacy["stdioBridges"] = nil
          legacy["mcpHttp"] = nil
          choose(1)
          take("status")(.success(legacy))
          precondition(text("mcp.stdio") == L("mcpTest.noCount"))
          precondition(text("mcp.comparison") == L("mcpTest.differs"))
          precondition(text("mcp.httpStatus") == L("mcpHttp.unsupported"))
          precondition(text("mcp.diagnosis") == L("mcpHttp.upgrade"))
          precondition(!mcpViews(panel.root).contains { ($0 as? NSSwitch)?.isEnabled == true })
          snapshot(panel.root, "mcp-legacy", folder)
          legacy["mcp"] = ["bridgeProtocol": 1]
          legacy["version"] = version
          choose(1)
          take("status")(.success(legacy))
          precondition(text("mcp.comparison").isEmpty && text("mcp.diagnosis") == L("mcpTest.bridge"))
          precondition(pending.isEmpty)
        }
        window.setContentSize(normal)
      }

      button("ui.refresh").performClick(nil)
      precondition(panel.subpage == 2 && !panel.ready)
      take("status")(.success(online))
      take("activity")(.success([["client": "Fixture", "action": "list_tables", "age": 2, "connection": "Shop"]]))
      take("list")(.failure(PierError("list unavailable")))
      let legacy = panel.activity!.tasks
      legacy.table.selectRowIndexes([0], byExtendingSelection: false)
      precondition(!panel.ready && legacy.selectionText()!.contains("Shop\t—\t"))
      take("audit")(.failure(PierError("audit unavailable")))
      precondition(panel.ready && panel.activity!.audit.message.stringValue == "audit unavailable")
      choose(2)
      take("status")(.success(online))
      let events: [Object] = (1...50).map { ["time": $0, "ok": true, "action": "event_\($0)", "connection": "Shop"] }
      take("audit")(.success(events))
      take("activity")(.success([Object]()))
      take("list")(.success([Object]()))
      let history = panel.activity!.audit.table
      precondition(panel.ready && history.numberOfRows == 50)
      precondition(history.frame.height > history.enclosingScrollView!.contentSize.height)
      panel.activity!.refresh()
      take("activity")(.success([
        ["action": "describe_table", "client": "daffabb9", "done": true, "error": false, "age": 16, "elapsedMs": 32, "connection": "shop"],
        ["action": "run_query", "client": "5a139aac", "done": false, "error": false, "age": 23, "elapsedMs": 23010, "connection": "orders"],
        ["action": "list_indexes", "client": "2fe723f3", "done": true, "error": true, "age": 109, "elapsedMs": 8, "connection": "shop"],
      ] as [Object]))
      take("audit")(.success(["transaction_rolled_back", "transaction_committed", "transaction_unknown", "preview_execute_sql", "query"].enumerated().map { index, action -> Object in
        ["time": Int(Date().timeIntervalSince1970) - index * 30, "ok": index == 1 || index > 2,
         "action": action, "connection": index == 1 ? "shop" : "orders"]
      }))
      take("list")(.success([["id": "shop", "name": "Inventory"], ["id": "orders", "name": "Analytics"]]))
      checkActivityRows(panel, folder)
      let activity = panel.activity!
      let selection = activity.audit.selectionText()!
      activity.refresh(automatic: true)
      precondition(pending.isEmpty)
      history.deselectAll(nil)
      activity.refresh(automatic: true)
      take("activity")(.success([Object]()))
      history.selectRowIndexes([0], byExtendingSelection: false)
      take("audit")(.success([Object]()))
      precondition(panel.ready && activity.audit.selectionText() == selection)
      history.deselectAll(nil)
      activity.automatic.state = .off
      activity.refresh(automatic: true)
      precondition(pending.isEmpty)
      activity.automatic.state = .on
      activity.refresh(automatic: true)
      take("audit")(.success([Object]()))
      take("activity")(.success([Object]()))
      precondition(panel.ready && history.numberOfRows == 0 && pending.isEmpty)

      choose(2)
      precondition(displayError("SQLPier audit database is private") == L("audit.private"))
      var current = online
      current["auditPage"] = true
      take("status")(.success(current))
      let paged = panel.activity!, list = paged.audit, controls = list.paging!
      let profiles = [["id": "shop", "name": "Inventory"], ["id": "orders", "name": "Analytics"]]
      take("list")(.success(profiles))
      take("activity")(.success([[
        "action": "run_query", "connection": "orders", "client": "5a139aac", "done": true,
        "error": false, "age": 109, "elapsedMs": 46,
      ]] as [Object]))
      let now = Int(Date().timeIntervalSince1970)
      let rows: [Object] = [
        ["id": 54, "time": now, "connection": "shop", "action": "transaction_committed", "status": "committed",
         "source": "http", "client": "daffabb9", "elapsedMs": 42, "affectedRows": 12],
        ["id": 53, "time": now - 30, "connection": "orders", "action": "run_query", "status": "success",
         "source": "stdio", "client": "5a139aac", "elapsedMs": 46],
        ["id": 52, "time": now - 60, "connection": "orders", "action": "confirmed_sql", "status": "unknown",
         "source": "local", "elapsedMs": 31],
        ["id": 51, "time": now - 86400, "connection": "shop", "action": "transaction_rolled_back",
         "status": "rolled_back", "source": "http", "client": "daffabb9", "elapsedMs": 0, "affectedRows": 0],
      ]
      let first: Object = ["rows": rows, "nextBefore": 51, "degraded": false]
      precondition(lastAuditRequest.count == 1 && !controls.next.isEnabled)
      take("auditPage")(.success(first))
      precondition(panel.ready && controls.next.isEnabled && !controls.previous.isEnabled && controls.warning.isHidden)
      precondition(list.table.numberOfRows == 4 && list.table.numberOfColumns == 8)
      for (i, size) in sizes.enumerated() {
        window.appearance = NSAppearance(named: i == 1 ? .darkAqua : .aqua)
        window.setContentSize(size)
        panel.root.layoutSubtreeIfNeeded()
        let scroll = list.table.enclosingScrollView!
        precondition(list.table.rect(ofColumn: 7).maxX <= scroll.contentSize.width + 1)
        precondition(list.table.tableColumns[5].isHidden == (floor(scroll.contentSize.width) < 760))
        for (column, row) in [(0, 3), (1, 2), (2, 0)] {
          let view = list.table.view(atColumn: column, row: row, makeIfNecessary: true) as! NSTableCellView
          let field = view.textField!
          precondition(field.intrinsicContentSize.width <= field.frame.width + 1, field.stringValue)
        }
        precondition(controls.connection.frame.maxX < controls.warning.frame.minX)
        precondition(controls.next.frame.maxX <= list.root.bounds.width && scroll.frame.minY > controls.next.frame.maxY)
        let page = controls.page
        precondition(page.frame.height == ceil(page.intrinsicContentSize.height))
        for arrow in [controls.previous, controls.next] {
          precondition(abs(page.frame.midY - arrow.frame.midY) <= 0.5)
        }
        if i == 1 || i == 3 { snapshot(panel.root, i == 1 ? "audit-dark" : "audit-light", folder) }
      }
      list.tableView(list.table, didClick: list.table.tableColumns[7])
      list.table.selectRowIndexes([0], byExtendingSelection: false)
      precondition(list.selectionText()!.contains("HTTP\tdaffabb9\t< 1 ms\t0"))
      controls.next.performClick(nil)
      precondition(lastAuditRequest.strictInt("before") == 51 && !controls.next.isEnabled && !panel.ready)
      precondition(list.selectionText() == nil && list.message.stringValue == L("ui.loading_2"))
      take("auditPage")(.success(["rows": [rows[3]], "degraded": false] as Object))
      precondition(panel.ready && controls.previous.isEnabled && !controls.next.isEnabled)
      paged.refresh(automatic: true)
      take("activity")(.success([Object]()))
      precondition(panel.ready && pending.isEmpty && !controls.isFirst && list.table.numberOfRows == 1)
      controls.previous.performClick(nil)
      precondition(lastAuditRequest["before"] == nil)
      take("auditPage")(.success(first))
      controls.next.performClick(nil)
      take("auditPage")(.success(["rows": [rows[2]], "degraded": true] as Object))
      precondition(!panel.ready && controls.isFirst && lastAuditRequest["before"] == nil)
      take("auditPage")(.success(["rows": [rows[2]], "degraded": true] as Object))
      precondition(panel.ready && !controls.warning.isHidden && controls.warning.toolTip == L("audit.degradedHelp"))
      precondition(window.makeFirstResponder(list.search))
      guard let editor = list.search.currentEditor() as? NSTextView else { exit(192) }
      editor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: 0, length: 0))
      list.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: list.search))
      precondition(editor.hasMarkedText() && pending.isEmpty && panel.ready)
      editor.insertText("", replacementRange: editor.markedRange())
      precondition(!editor.hasMarkedText() && pending.isEmpty && window.firstResponder === editor)
      editor.insertText("拼", replacementRange: editor.selectedRange())
      list.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: list.search))
      precondition(!editor.hasMarkedText() && lastAuditRequest.str("search") == "拼")
      take("auditPage")(.success(first))
      window.makeFirstResponder(nil)
      list.search.stringValue = ""
      controls.period.selectItem(at: QueryHistoryFilter.Period.week.rawValue)
      controls.period.sendAction(controls.period.action, to: controls.period.target)
      precondition(lastAuditRequest.strictInt("since") != nil)
      controls.connection.selectItem(withTitle: "Inventory")
      controls.connection.sendAction(controls.connection.action, to: controls.connection.target)
      list.filter.selectItem(withTitle: L("activity.rolledBack"))
      list.filterChanged()
      list.search.stringValue = L("activity.action.transaction")
      list.filterChanged()
      take("auditPage")(.success(first))
      precondition(!panel.ready && list.table.numberOfRows == 0 && lastAuditRequest.str("connection") == "shop")
      precondition(lastAuditRequest.str("status") == "rolled_back" && lastAuditRequest["before"] == nil)
      precondition((lastAuditRequest["matchingActions"] as? [String])?.contains("transaction_rolled_back") == true)
      take("auditPage")(.success(["rows": [Object](), "degraded": false] as Object))
      precondition(panel.ready && controls.warning.isHidden && list.message.stringValue == L("field.noMatch"))
      paged.automatic.state = .off
      list.search.stringValue = "CLI"
      list.filterChanged()
      take("auditPage")(.success(first))
      controls.next.performClick(nil)
      take("auditPage")(.success(["rows": [Object](), "degraded": false] as Object))
      paged.automatic.state = .on
      button("ui.refresh").performClick(nil)
      let statusReply = take("status")
      paged.refresh(automatic: true)
      list.search.stringValue = "CL"
      list.filterChanged()
      precondition(pending.isEmpty && !button("ui.refresh").isEnabled)
      paged.automatic.state = .off
      statusReply(.failure(PierError("offline")))
      precondition(panel.ready && paged.split.isHidden && paged.automatic.isHidden)
      button("ui.refresh").performClick(nil)
      take("status")(.success(current))
      precondition(!paged.split.isHidden && !paged.automatic.isHidden && list.search.stringValue == "CL")
      list.search.stringValue = "CLI"
      list.filterChanged()
      take("activity")(.success([Object]()))
      take("list")(.success(profiles))
      precondition(panel.activity === paged && paged.automatic.state == .off && controls.isFirst)
      precondition(lastAuditRequest.str("connection") == "shop" && lastAuditRequest.str("search") == "CLI")
      precondition(lastAuditRequest.str("status") == "rolled_back" && lastAuditRequest.strictInt("since") != nil)
      precondition(lastAuditRequest["before"] == nil)
      var cli = rows[3]
      cli["source"] = "cli"
      take("auditPage")(.success(["rows": [cli], "degraded": false] as Object))
      list.table.selectRowIndexes([0], byExtendingSelection: false)
      precondition(list.selectionText()?.contains("\tCLI\t") == true && pending.isEmpty)
      list.table.deselectAll(nil)
      paged.refresh(automatic: true)
      precondition(pending.isEmpty && panel.ready)
      list.search.stringValue = "Inventory"
      list.filterChanged()
      precondition(lastAuditRequest["matchingIds"] as? [String] == ["shop"])
      take("auditPage")(.failure(PierError("read failed")))
      precondition(panel.ready && list.message.stringValue == L("audit.invalid"))
      list.search.stringValue = L("audit.local")
      list.filterChanged()
      precondition(lastAuditRequest.strictFlag("matchLocal") == true)
      take("auditPage")(.success(["rows": [Object](), "degraded": false] as Object))
      precondition(panel.ready && pending.isEmpty)
      print("QA: audit cursors, manual refresh, CLI, filters, pending replies, storage changes and recovery OK")
      window.setContentSize(normal)
      choose(2)
      take("status")(.success(online))
      let late = take("audit")
      let oldReport = panel.activity!.audit.message
      take("list")(.success([Object]()))
      take("activity")(.failure(PierError("activity unavailable")))
      precondition(!panel.ready && panel.activity!.tasks.message.stringValue == "activity unavailable")
      choose(1)
      late(.success([Object]()))
      precondition(oldReport.stringValue == L("ui.loading_2"))
      precondition(!panel.ready && !button("mcpTest.startCheck").isEnabled && button("settings.copy").isEnabled)
      take("status")(.success(["running": false]))
      precondition(panel.ready && button("mcpTest.startCheck").isEnabled)
      precondition(reports()[0].string == MCPConfiguration.json.text(for: RPC.engine))
      choose(1)
      take("status")(.failure(PierError("status unavailable")))
      precondition(panel.ready && button("mcpTest.startCheck").isEnabled && !button("profiles.relaunch").isEnabled)
      choose(2)
      take("status")(.success(["running": false]))
      precondition(panel.ready && mcpViews(panel.root).contains {
        ($0 as? NSTextField)?.stringValue == L("mcpTest.offline")
      })
      choose(0)
      var temporary = online
      temporary["mode"] = "cli"
      temporary["desktopOwner"] = NSNull()
      take("status")(.success(temporary))
      precondition(panel.ready && !panel.access.loaded && !panel.access.grant.isEnabled && pending.isEmpty)
      precondition(button("profiles.relaunch").toolTip == L("status.cliOnlyHelp"))
      choose(0)
      take("status")(.success(online))
      take("list")(.failure(PierError("list unavailable")))
      precondition(panel.ready && !panel.access.loaded && !panel.access.grant.isEnabled && pending.isEmpty)
      print("QA: MCP tabs share header and margins at four sizes. Resize, formats, offline, delayed and failed replies OK")
    }

    private func checkActivityRows(_ panel: Settings, _ folder: String) {
      let pane = panel.activity!, window = panel.window!
      let tasks = pane.tasks, audit = pane.audit
      precondition(panel.ready && tasks.table.numberOfRows == 3 && audit.table.numberOfRows == 5)
      precondition(tasks.table.numberOfColumns == 6 && audit.table.numberOfColumns == 4)
      for (name, appearance, size) in [("light", NSAppearance.Name.aqua, NSSize(width: 1024, height: 680)),
                                       ("dark", .darkAqua, window.contentMinSize)] {
        window.appearance = NSAppearance(named: appearance)
        window.setContentSize(size)
        panel.root.layoutSubtreeIfNeeded()
        snapshot(panel.root, "mcp-activity-" + name, folder)
      }
      let first = tasks.table.view(atColumn: 2, row: 0, makeIfNecessary: true)
      precondition(first?.toolTip?.contains("describe_table") == true)
      tasks.table.selectRowIndexes([0], byExtendingSelection: false)
      let text = tasks.selectionText()!
      precondition(text.contains(L("activity.action.describe_table")) && text.contains("Inventory\t32 ms\t"))
      precondition(text.contains(L("activity.seconds", ["s": "16"])))
      tasks.tableView(tasks.table, didClick: tasks.table.tableColumns[4])
      tasks.table.selectRowIndexes([0], byExtendingSelection: false)
      precondition(tasks.selectionText()!.contains("8 ms"))
      tasks.search.stringValue = "run_query"
      tasks.filterChanged()
      precondition(tasks.table.numberOfRows == 1 && tasks.selectionText() == nil)
      tasks.filter.selectItem(withTitle: L("history.failed"))
      tasks.filterChanged()
      precondition(tasks.table.numberOfRows == 0 && tasks.message.stringValue == L("field.noMatch"))
      tasks.search.stringValue = "Inventory"
      tasks.filterChanged()
      precondition(tasks.table.numberOfRows == 1 && audit.table.numberOfRows == 5)
      audit.filter.selectItem(withTitle: L("activity.rolledBack"))
      audit.filterChanged()
      precondition(audit.table.numberOfRows == 1)
      audit.table.selectRowIndexes([0], byExtendingSelection: false)
      precondition(audit.selectionText()!.contains(L("activity.rolledBack")))
      pane.split.setPosition(120, ofDividerAt: 0)
      precondition(abs(tasks.root.frame.height - 120) <= 1)
    }

    func checkMCPAccess(_ folder: String, done: @escaping () -> Void) {
      guard let window = settings.window, let view = window.contentView?.superview,
        ProcessInfo.processInfo.environment["SQLPIER_HOME"]?.hasPrefix("/tmp/sqlpier-visual.")
          == true
      else { exit(170) }
      checkSettingsScroll(folder)
      checkMCPTabs(folder)
      let pane = settings.access
      precondition(
        pane.loaded && pane.records.count == 1 && pane.records[0].str("id") == "demo")
      let original = window.contentView!.frame.size
      func fixture(_ name: String, _ host: String, _ db: String, _ environment: String) -> String {
        let profile: Object = [
          "name": name, "host": host, "database": db, "environment": environment,
          "user": "report", "remember": false, "readonly": false,
        ]
        let saved = try! RPC.call(["op": "save_locked", "profile": profile]) as! Object
        precondition(saved.flag("locked") && !saved.flag("mcp"))
        return saved.str("id")
      }
      let one = fixture("Inventory", "stock.example.test", "warehouse", "Testing")
      let two = fixture("Analytics", "db.example.test", "metrics", "Development")
      let three = fixture(profileLabel("Development") + " Store", "shop.example.test", "catalog", "Production")
      func reply(_ accept: Bool, capture: Bool = false) {
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let p = NSApp.modalWindow, let v = p.contentView?.superview else { exit(171) }
          if capture { self.snapshot(v, "mcp-review", folder) }
          NSApp.stopModal(withCode: accept ? .OK : .cancel)
        }
      }
      func next(_ action: @escaping () -> Void) {
        pane.onReady = {
          pane.onReady = nil
          DispatchQueue.main.async(execute: action)
        }
      }
      func failedReadback() {
        let mock = MCPAccess()
        let rows = pane.records
        var calls = [String]()
        mock.sender = { r, callback in
          let op = r.str("op")
          calls.append(op)
          if calls.count == 1 {
            callback(.success(rows))
          } else {
            callback(.failure(PierError("offline")))
          }
        }
        mock.load()
        mock.toggleAll()
        reply(true)
        mock.confirm(true)
        precondition(calls == ["list", "permissions", "list"])
        precondition(!mock.loaded && !mock.busy && mock.records.isEmpty && !mock.grant.isEnabled)
        mock.sender = { r, callback in
          precondition(r.str("op") == "list")
          callback(.success(rows))
        }
        mock.load()
        mock.toggleAll()
        precondition(mock.grant.isEnabled && !mock.revoke.isEnabled)
        precondition(mock.level.item(withTitle: MCPLevel.write.menuTitle)?.isEnabled == true)
        print("QA: lost MCP reply and readback disable changes without retry. Fresh read restores controls.")
      }
      func verifiedOff() {
        precondition(pane.loaded && pane.records.allSatisfy { !$0.flag("mcp") })
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 0)
        let remaining = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(remaining.shared == 0 && remaining.ready == 0)
        print("QA: bundled stdio preflight found 31 tools and confirmed revocation")
        failedReadback()
        for id in [one, two, three] {
          _ = try! RPC.call(["op": "remove", "id": id, "revision": 0])
        }
        pane.filter.selectItem(at: 0)
        next {
          precondition(pane.records.count == 1 && !pane.records[0].flag("mcp"))
          print(
            "QA: MCP select, filter, cancel, grant, locked access, persisted list, mixed selection and revoke OK"
          )
          done()
        }
        pane.load()
      }
      func checkLockedStatus(_ level: MCPLevel) {
        let cell = pane.list.view(atColumn: 3, row: 1, makeIfNecessary: true) as! NSTableCellView
        let status = cell.textField!
        precondition(status.stringValue == level.title + " · " + L("access.lockedOn"))
        precondition(status.intrinsicContentSize.width <= status.frame.width)
      }
      func batchConnectionWrites() {
        checkLockedStatus(.read)
        pane.select.performClick(nil)
        let title = MCPLevel.write.menuTitle
        precondition(pane.level.item(withTitle: title)?.isEnabled == true)
        pane.level.selectItem(withTitle: title)
        pane.level.sendAction(pane.level.action, to: pane.level.target)
        precondition(pane.grant.title == L("access.enable", ["n": "3"]))
        func review(_ accept: Bool) {
          RunLoop.main.perform(inModes: [.modalPanel]) {
            guard let panel = NSApp.modalWindow, let form = panel.delegate as? FormDialog,
              let text = mcpViews(form.root).compactMap({ $0 as? NSTextView }).first(where: { $0.string.contains(one) })
            else { exit(175) }
            precondition(form.apply.hasDestructiveAction && panel.defaultButtonCell === form.cancel.cell)
            precondition(text.string.contains(two) && text.string.contains(three))
            precondition(text.string.contains(L("access.write")) && text.string.contains("warehouse"))
            if !accept { self.snapshot(panel.contentView!.superview!, "mcp-all-review", folder) }
            (accept ? form.apply : form.cancel).performClick(nil)
          }
          pane.grant.performClick(nil)
        }
        review(false)
        precondition(!pane.busy && pane.records.map(MCPLevel.current) == [.read, .read, .off, .off])
        next {
          precondition(pane.records.map(MCPLevel.current) == [.read, .write, .write, .write])
          checkLockedStatus(.write)
          self.snapshot(view, "mcp-all-granted", folder)
          pane.select.performClick(nil)
          next(verifiedOff)
          reply(true)
          pane.revoke.performClick(nil)
          print("QA: MCP connection-wide writes, mixed eligibility, cancellation, single confirmation and readback OK")
        }
        review(true)
      }
      func quickWrite() {
        func check(_ row: Int, column: Int = 5) -> NSSwitch {
          let cell = pane.list.view(atColumn: column, row: row, makeIfNecessary: true)!
          return cell.subviews.first as! NSSwitch
        }
        precondition(check(1, column: 4).state == .on && check(2, column: 4).state == .off)
        reply(false)
        check(2, column: 4).performClick(nil)
        precondition(!pane.busy && check(2, column: 4).state == .off)
        precondition(!check(0).isEnabled && check(1).state == .off && check(1).isEnabled)
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let panel = NSApp.modalWindow, let dialog = panel.delegate as? FormDialog else { exit(172) }
          precondition(dialog.apply.title == L("access.confirmWrite") && dialog.apply.hasDestructiveAction)
          precondition(panel.defaultButtonCell === dialog.cancel.cell && dialog.apply.keyEquivalent.isEmpty)
          if let view = panel.contentView?.superview { self.snapshot(view, "mcp-write-review", folder) }
          dialog.cancel.performClick(nil)
        }
        check(1).performClick(nil)
        precondition(!pane.busy && check(1).state == .off)
        next {
          precondition(check(1).state == .on && MCPLevel.current(pane.visible[1]) == .write)
          pane.toggle(1)
          precondition(pane.level.title == MCPLevel.write.menuTitle)
          pane.toggle(2)
          precondition(pane.level.title == MCPLevel.read.menuTitle)
          pane.list.deselectAll(nil)
          pane.toggle(2)
          pane.toggle(1)
          precondition(pane.level.title == MCPLevel.read.menuTitle)
          pane.level.selectItem(withTitle: MCPLevel.write.menuTitle)
          pane.level.sendAction(pane.level.action, to: pane.level.target)
          pane.toggle(3)
          precondition(pane.level.title == MCPLevel.write.menuTitle)
          pane.list.deselectAll(nil)
          let status = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
          precondition(status.shared == 2 && status.locked == 1)
          next {
            precondition(check(1).state == .off && MCPLevel.current(pane.visible[1]) == .read)
            batchConnectionWrites()
          }
          reply(true)
          check(1).performClick(nil)
        }
        reply(true)
        check(1).performClick(nil)
        precondition(pane.busy)
        print("QA: MCP write shortcut, explicit warning, default cancellation and readback")
      }
      func mixed() {
        precondition(pane.records.map { $0.flag("mcp") } == [true, true, false, false])
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 2 && status.num("lockedSharedCount") == 1)
        let service = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(service.tools == 31 && service.shared == 2 && service.ready == 1)
        pane.toggle(1)
        precondition(pane.operations.isEnabled)
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let panel = NSApp.modalWindow, let root = panel.contentView?.superview else { exit(171) }
          let buttons = mcpViews(root).compactMap { $0 as? NSButton }
          let show = buttons.first { $0.title == L("access.processList") }!
          let stop = buttons.first { $0.title == L("access.killQuery") }!
          let save = buttons.first { $0.title == L("access.saveOperations") }!
          precondition(!save.isEnabled && !stop.isEnabled && show.state == .off)
          show.performClick(nil)
          precondition(save.isEnabled && stop.isEnabled)
          stop.performClick(nil)
          self.snapshot(root, "mcp-operations", folder)
          show.performClick(nil)
          precondition(stop.state == .off && !stop.isEnabled && !save.isEnabled)
          NSApp.stopModal(withCode: .cancel)
        }
        pane.operations.performClick(nil)
        precondition(!pane.busy)
        pane.list.deselectAll(nil)
        precondition(
          StatusMenu.serviceTitle(status).contains(L("access.summary", ["on": "2", "locked": "1"])))
        pane.filter.selectItem(at: 3)
        pane.filterChanged()
        precondition(pane.visible.count == 1 && pane.visible.first?.str("id") == one)
        let counts = L("access.count", ["shown": "1", "all": "4", "on": "1", "locked": "1"])
        precondition(pane.root.subviews.contains { ($0 as? NSTextField)?.stringValue == counts })
        pane.select.performClick(nil)
        precondition(pane.revoke.isEnabled && !pane.grant.isEnabled)
        pane.filter.selectItem(at: 0)
        pane.filterChanged()
        precondition(pane.selected.isEmpty)
        pane.toggle(0)
        pane.toggle(2)
        precondition(pane.grant.isEnabled && pane.revoke.isEnabled)
        checkLockedStatus(.read)
        self.snapshot(view, "settings-mcp", folder)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 840, height: 504))
        pane.select.performClick(nil)
        precondition(pane.selected.count == 4 && pane.select.state == .on)
        self.snapshot(view, "mcp-dark", folder)
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(original)
        pane.list.deselectAll(nil)
        quickWrite()
      }
      func loaded() {
        precondition(pane.visible.count == 4 && !pane.grant.isEnabled)
        pane.toggle(0)
        precondition(window.makeFirstResponder(pane.search))
        guard let field = pane.search.currentEditor() as? NSTextView else { exit(192) }
        field.setMarkedText("pin", selectedRange: .init(location: 3, length: 0),
          replacementRange: .init(location: NSNotFound, length: 0))
        precondition(field.hasMarkedText() && pane.selected.count == 1 && pane.visible.count == 4)
        field.insertText("", replacementRange: field.markedRange())
        precondition(pane.selected.count == 1 && window.firstResponder === field)
        field.insertText("拼", replacementRange: .init(location: 0, length: 0))
        precondition(pane.selected.isEmpty && pane.visible.isEmpty)
        window.makeFirstResponder(pane.list)
        pane.search.stringValue = "example.test"
        pane.filterChanged()
        pane.toggleAll()
        precondition(pane.selected.count == 3 && !pane.revoke.isEnabled)
        pane.search.stringValue = ""
        pane.filterChanged()
        precondition(pane.selected.isEmpty && !pane.grant.isEnabled)
        pane.toggle(0)
        pane.toggle(1)
        precondition(pane.select.state == .mixed && pane.grant.isEnabled)
        window.setContentSize(window.contentMinSize)
        for scope in [MCPLevel.schema, .sample, .write, .read] {
          pane.level.selectItem(withTitle: scope.menuTitle)
          pane.level.sendAction(pane.level.action, to: pane.level.target)
          precondition(pane.level.title == scope.menuTitle && pane.level.isEnabled)
          precondition(pane.level.intrinsicContentSize.width <= pane.level.frame.width)
          precondition(pane.hint.stringValue == scope.help)
          precondition(pane.hint.cell!.cellSize(forBounds: pane.hint.bounds).height <= pane.hint.bounds.height)
          if scope != .read { self.snapshot(view, "mcp-" + scope.rawValue, folder) }
        }
        window.setContentSize(original)
        reply(false, capture: true)
        pane.grant.performClick(nil)
        precondition(!pane.busy && pane.selected.count == 2)
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 0)
        let remaining = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(remaining.shared == 0 && remaining.ready == 0)
        print("QA: bundled stdio preflight found 31 tools and confirmed revocation")
        next {
          precondition(pane.selected.isEmpty && !pane.busy)
          let share = pane.list.view(atColumn: 4, row: 1, makeIfNecessary: true)!.subviews.first as! NSSwitch
          precondition(share.state == .on)
          next {
            precondition(MCPLevel.current(pane.records[1]) == .off)
            let again = pane.list.view(atColumn: 4, row: 1, makeIfNecessary: true)!.subviews.first as! NSSwitch
            next {
              precondition(MCPLevel.current(pane.records[1]) == .read)
              mixed()
            }
            reply(true)
            again.performClick(nil)
          }
          reply(true)
          share.performClick(nil)
        }
        reply(true)
        pane.grant.performClick(nil)
        precondition(pane.busy && !pane.grant.isEnabled && !pane.revoke.isEnabled)
        precondition(!self.settings.windowShouldClose(window))
        self.settings.display(0)
        precondition(self.settings.page == 3)
      }
      next {
        pane.environment.performClick(nil)
        for key in ["Development", "Testing"] {
          let option = pane.environmentOptions[environmentNames.firstIndex(of: key)!]
          option.performClick(nil)
          precondition(option.state == .on && pane.allEnvironments.state == .off)
        }
        let picker = pane.allEnvironments.window!.contentView!
        picker.layoutSubtreeIfNeeded()
        for item in [pane.allEnvironments] + pane.environmentOptions {
          precondition(picker.bounds.insetBy(dx: 8, dy: 6).contains(item.convert(item.bounds, to: picker)))
        }
        self.snapshot(picker, "mcp-environments", folder)
        pane.environment.performClick(nil)
        precondition(pane.visible.map { $0.str("id") } == [one, two])
        pane.select.performClick(nil)
        precondition(pane.level.title == MCPLevel.read.menuTitle)
        pane.level.selectItem(withTitle: MCPLevel.write.menuTitle)
        pane.level.sendAction(pane.level.action, to: pane.level.target)
        self.snapshot(view, "mcp-environment-batch", folder)
        func review(_ accept: Bool) {
          RunLoop.main.perform(inModes: [.modalPanel]) {
            guard let panel = NSApp.modalWindow, let form = panel.delegate as? FormDialog,
              let text = mcpViews(form.root).compactMap({ $0 as? NSTextView }).first(where: { $0.string.contains(one) })
            else { exit(176) }
            precondition(text.string.contains(two) && !text.string.contains(three))
            (accept ? form.apply : form.cancel).performClick(nil)
          }
          pane.grant.performClick(nil)
        }
        review(false)
        precondition(!pane.busy && pane.selected.count == 2)
        next {
          precondition(pane.records.map(MCPLevel.current) == [.off, .write, .write, .off])
          precondition(pane.visible.count == 2 && pane.selected.isEmpty)
          pane.select.performClick(nil)
          next {
            precondition(pane.records.allSatisfy { !$0.flag("mcp") })
            pane.allEnvironments.performClick(nil)
            print("QA: exact environments, filtered select all, cancellation, grant, readback and revoke OK")
            loaded()
          }
          reply(true)
          pane.revoke.performClick(nil)
        }
        review(true)
        precondition(pane.busy && !pane.environment.isEnabled)
      }
      pane.load()
    }
  }
#endif
