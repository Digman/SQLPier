#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    var backgroundTests: Bool {
      ProcessInfo.processInfo.environment["SQLPIER_PREVIEW_BACKGROUND"] == "1"
    }
    /// Delay the second batch, switch databases, then deliver the old page.
    /// These replies never open a socket or write a profile.
    func checkCatalog(_ w: MainWindow, _ t: QueryPane, _ folder: String) {
      let previousMode = w.nativeBar.displayMode
      for mode in [NSToolbar.DisplayMode.iconOnly, .iconAndLabel] {
        w.nativeBar.displayMode = mode
        precondition(w.nativeBar.displayMode == mode)
        precondition(w.active?.databases.superview === w.toolbarDB)
        precondition(w.active?.databases.accessibilityLabel() == L("ui.database"))
        precondition(w.active?.databases.accessibilityHelp() == w.active?.databases.toolTip)
        precondition(w.pickerWidth.constant >= ToolbarGeometry.pickerMinimum)
        for item in w.nativeBar.items {
          if let button = item.view as? ToolButton {
            precondition(!item.label.isEmpty && button.accessibilityLabel() == item.paletteLabel)
          }
        }
        precondition(
          w.nativeBar.items.first { $0.itemIdentifier.rawValue == "ui.database" }?.view
            === w.toolbarDB)
      }
      w.nativeBar.displayMode = previousMode
      checkCatalogOrdering(w)
      checkSmartCount(folder)
      checkFieldIcons(w, folder)
      if backgroundTests {
        print("QA: background window. Native double-click tracking requires a foreground test.")
        checkObjectEvents(w, t, folder)
        return
      }
      // NSOutlineView ignores a mouse-down in a background accessory app.
      NSApp.activate(ignoringOtherApps: true)
      w.window?.makeKeyAndOrderFront(nil)
      func whenKey(_ count: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
          if w.window?.isKeyWindow == true {
            self.checkObjectEvents(w, t, folder)
          } else if count < 40 {
            if count == 8 { NSApp.activate(ignoringOtherApps: true) }
            if NSApp.isActive { w.window?.makeKeyAndOrderFront(nil) }
            whenKey(count + 1)
          } else {
            print("Unable to focus isolated AppKit test window")
            exit(130)
          }
        }
      }
      whenKey(0)
    }

    private func checkObjectEvents(_ w: MainWindow, _ t: QueryPane, _ folder: String) {
      if let current = w.active, let groups = current.selectedDB?.children, groups.count >= 2 {
        let count = current.tabs.count
        for item in groups.prefix(2) {
          precondition(current.tree.isItemExpanded(item))
          doubleClick(item, in: current)
          precondition(!current.tree.isItemExpanded(item))
          precondition(current.objectMenu(item).items.first?.title == L("catalog.expand"))
          doubleClick(item, in: current)
          precondition(current.tree.isItemExpanded(item))
          current.tree.keyDown(with: returnEvent(current.tree))
          precondition(!current.tree.isItemExpanded(item))
          current.tree.keyDown(with: returnEvent(current.tree))
          precondition(current.tree.isItemExpanded(item))
        }
        current.activateObject(at: -1)
        current.activateObject(at: current.tree.numberOfRows)
        precondition(current.tabs.count == count && current.window?.attachedSheet == nil)
        if let orders = groups[0].children.first(where: { $0.title == "orders" }) {
          current.tree.selectRowIndexes(
            [current.tree.row(forItem: orders)], byExtendingSelection: false)
        }
        print("QA: table and view group expand, collapse, blank rows and contextual expansion OK")
      }
      let ws = Workspace(
        [
          "id": "fixture", "host": "local.test", "user": "demo", "database": "shop",
          "databases": ["shop", "archive"], "mode": "Manual",
        ], owner: w, restore: true)
      var calls = [String]()
      var pending: ((Result<Any, Error>) -> Void)?
      let p = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 1016, height: 640), styleMask: [.titled],
        backing: .buffered, defer: false)
      p.contentView = ws
      p.isReleasedWhenClosed = false
      p.appearance = NSAppearance(named: .aqua)
      ws.newTab()
      checkCatalogProgress(ws, folder)
      ws.catalogSender = { request, reply in
        let op = request.str("op")
        switch op {
        case "start":
          precondition(request.str("sql") == CatalogPolicy.objects(lite: false))
          let db = request.str("database")
          calls.append(db)
          reply(.success(["job": db]))
        case "page":
          let cursor = request.num("page")
          if request.str("job") == "shop" && cursor > 0 {
            pending = reply
            return
          }
          let end = 50137
          let a = cursor * CatalogPolicy.batch
          let b = min(a + request.num("take") * CatalogPolicy.batch, end)
          let rows = (a..<b).map { ["order_line_" + String(100000 + $0), "BASE TABLE"] }
          reply(
            .success([
              "rows": rows, "done": b == end, "pages": (end + 249) / 250,
              "nextPage": (b + 249) / 250,
            ]))
        case "cancel", "release":
          calls.append(op + "." + request.str("job"))
          reply(.success(true))
        default: preconditionFailure(op)
        }
      }
      ws.startBrowser()
      precondition(calls.isEmpty && ws.databases.itemTitles == ["shop", "archive"])
      ws.useCatalogMode("Auto")
      precondition(ws.objectCount == 250 && ws.catalogBusy && ws.tree.numberOfRows < 300)
      precondition(!ws.catalogSpinner.isHidden && ws.hint.stringValue.contains("250"))
      precondition(ws.hint.toolTip?.hasPrefix(L("catalog.loading", ["count": "250"])) == true)
      let width = ws.side.frame.width
      ws.split.setPosition(ws.sidebarMinimum, ofDividerAt: 0)
      ws.layoutSubtreeIfNeeded()
      precondition(ws.hint.intrinsicContentSize.width <= ws.hint.frame.width)
      ws.split.setPosition(width, ofDividerAt: 0)
      precondition(ws.tree.row(forItem: ws.nodes[0].children[0]) >= 0)
      let start = ProcessInfo.processInfo.systemUptime
      func verify(_ tries: Int) {
        guard tries < 130 else { exit(96) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) {
          if let oldReply = pending {
            pending = nil
            ws.databases.selectItem(withTitle: "archive")
            ws.changeDB()
            oldReply(
              .success(["done": true, "rows": [["old", "VIEW"]], "pages": 2, "nextPage": 2]))
            precondition(!ws.catalogSpinner.isHidden && ws.catalogBusy)
          }
          if ws.catalogBusy || ws.database == "shop" {
            verify(tries + 1)
            return
          }
          precondition(
            ws.database == "archive" && ws.objectCount == 50137 && ws.nodes[1].children.isEmpty)
          precondition(ws.catalogSpinner.isHidden && ws.loadAction.symbol == "arrow.clockwise")
          precondition(
            calls == ["shop", "cancel.shop", "archive", "release.shop", "release.archive"])
          guard let more = ws.selectedDB?.children.first?.children.last, more.kind == "more" else {
            exit(97)
          }
          ws.moreObjects(more)
          precondition(
            ws.selectedDB?.children[0].children.count == 501 && ws.tree.numberOfRows < 550)
          ws.layoutSubtreeIfNeeded()
          self.snapshot(ws.side, "catalog", folder)
          ws.search.stringValue = "LINE_150136"
          ws.performFilter()
          let duration = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
          func verifySearch(_ n: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
              if ws.selectedDB?.children[0].children.first?.title != "order_line_150136" {
                if n >= 40 { exit(98) }
                verifySearch(n + 1)
                return
              }
              precondition(ws.tree.numberOfRows < 10)
              print(
                "QA: 50137 streamed names, UI first", ws.firstBatchMS,
                "ms, through last + simulated delay", duration, "ms, filter and switch OK")
              self.checkDatabaseSearch(ws, folder) {
                precondition(
                  calls == ["shop", "cancel.shop", "archive", "release.shop", "release.archive"])
                ws.stopBrowser()
                p.orderOut(nil)
                self.checkRunKeys(w, t, folder)
              }
            }
          }
          verifySearch(0)
        }
      }
      verify(0)
    }

    private func checkDatabaseSearch(_ ws: Workspace, _ folder: String, done: @escaping () -> Void)
    {
      let old = ws.current
      let count = ws.tabs.count
      let broad = Workspace(
        [
          "id": "search", "host": "192.0.2.20", "user": "reader",
          "database": "sales",
          "databases": ["sales", "销售", "销售_归档", "销售_测试", "Sales_EU", "analytics"]
            + (1...310).map { "tenant_\($0)" }, "mode": "Manual",
        ], owner: ws.owner!, restore: true)
      let panel = NSPanel(
        contentRect: .init(x: 0, y: 0, width: 1016, height: 540), styleMask: [.titled],
        backing: .buffered, defer: false)
      panel.isReleasedWhenClosed = false
      panel.contentView = broad
      panel.appearance = NSAppearance(named: .aqua)
      broad.catalogSender = { _, _ in preconditionFailure("Search should not query other databases")
      }
      // Clear a search before any server node or table page has arrived.
      broad.search.stringValue = "not_ready"
      broad.updateSearchSummary(L("catalog.incomplete"))
      precondition(!broad.sourceLabel.isHidden)
      broad.search.stringValue = ""
      broad.performFilter()
      precondition(broad.sourceLabel.isHidden && broad.sourceLabel.stringValue.isEmpty)
      broad.newTab()
      broad.startBrowser()
      func search(_ pane: Workspace, _ term: String, _ scope: CatalogSearchScope = .combined) {
        pane.searchScope = scope
        pane.configureSearch()
        pane.search.stringValue = term
        pane.resetSearchLimits()
        pane.performFilter()
      }
      func step(_ n: Int, _ attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
          guard attempt < 120 else {
            print("database filter timeout", n)
            exit(229)
          }
          let checking = n < 3 ? ws : broad
          if !checking.searchReady {
            step(n, attempt + 1)
            return
          }
          switch n {
          case 0:
            precondition(ws.server?.children.map(\.title) == ["shop"])
            precondition(
              !ws.sourceLabel.isHidden && ws.search.frame.maxX < ws.metadataOptions.frame.minX)
            precondition(ws.treeBox.frame.maxY <= ws.sourceLabel.frame.minY)
            ws.selectFirstMatch(activate: false)
            ws.focusTree()
            precondition(ws.database == "archive" && ws.current === old && ws.tabs.count == count)
            search(ws, "shop", .objects)
          case 1:
            precondition(ws.server?.children.first?.kind == "noMatch")
            search(ws, "")
          case 2:
            precondition(
              ws.server?.children.count == 2 && ws.selectedDB?.children.first?.total == 50137)
            precondition(ws.sourceLabel.isHidden && ws.sourceLabel.stringValue.isEmpty)
            precondition(ws.metadataOptions.frame.midY == ws.search.frame.midY)
            precondition(ws.search.frame.maxX + DialogActions.iconGap == ws.createTableButton.frame.minX)
            precondition(ws.createTableButton.frame.maxX + DialogActions.iconGap == ws.metadataOptions.frame.minX)
            precondition(ws.createTableButton.frame.midY == ws.search.frame.midY)
            for (button, key) in [(ws.createTableButton, "ui.create_table"), (ws.metadataOptions, "catalog.options")] {
              precondition(button.frame.size == NSSize(width: 28, height: 28))
              precondition(button.image?.isTemplate == true && button.templateSize == 16)
              precondition(button.accessibilityIdentifier() == key)
            }
            precondition(ws.metadataOptions.accessibilityHelp() == ws.metadataOptions.toolTip)
            self.checkSidebarIcons(ws)
            precondition(ws.treeBox.frame.maxY == ws.search.frame.minY - 8)
            search(broad, "TENANT_", .databases)
          case 3:
            let items = broad.server!.children
            precondition(items.count == 251 && items.last?.kind == "more")
            broad.moreObjects(items.last!)
          case 4:
            precondition(broad.server?.children.count == 310)
            search(broad, "销售", .databases)
          case 5:
            precondition(broad.server?.children.map(\.title) == ["销售", "销售_归档", "销售_测试"])
            broad.layoutSubtreeIfNeeded()
            self.snapshot(broad.side, "database-search", folder)
            broad.selectFirstMatch(activate: false)
            broad.tree.keyDown(with: self.returnEvent(broad.tree))
            precondition(broad.database == "销售" && broad.tabs.map(\.dbName) == ["sales", "销售"])
            precondition(
              broad.search.stringValue.isEmpty && broad.nodes.isEmpty
                && broad.server?.children.count == 316)
            search(broad, "Sales_EU", .databases)
          default:
            let target = broad.server!.children.first!
            self.doubleClick(target, in: broad)
            precondition(
              broad.database == "Sales_EU" && broad.tabs.count == 3
                && broad.search.stringValue.isEmpty)
            let accented = "Café"
            let decomposed = "Cafe\u{301}"
            let unicode = Workspace(
              [
                "id": "unicode", "mode": "Manual", "host": "192.0.2.21",
                "database": accented, "databases": [accented, decomposed],
              ], owner: ws.owner!, restore: true)
            unicode.catalogSender = { _, _ in preconditionFailure("Manual search issued a query") }
            unicode.newTab()
            unicode.startBrowser()
            unicode.useDatabase(decomposed)
            precondition(unicode.tabs.count == 2 && unicode.databases.indexOfSelectedItem == 1)
            precondition(SQL.sameName(unicode.database, decomposed))
            unicode.select(0)
            precondition(
              SQL.sameName(unicode.database, accented) && unicode.databases.indexOfSelectedItem == 0
            )
            unicode.stopBrowser()
            broad.search.stringValue = "sales"
            broad.pendingSearchActivation = true
            broad.controlTextDidEndEditing(
              Notification(name: NSControl.textDidEndEditingNotification, object: broad.search))
            precondition(broad.pendingSearchActivation == nil && !broad.canFinishSearch)
            broad.stopBrowser()
            panel.orderOut(nil)
            print(
              "QA: 316 scoped databases, paging, stale search, Unicode, table-only, clear, Return and double-click. No catalog requests OK"
            )
            done()
            return
          }
          step(n + 1)
        }
      }
      search(ws, "order_line")
      search(ws, "sHoP")
      step(0)
    }
  }
#endif

#if SQLPIER_UI_TESTS
  extension App {
    func checkCatalogProgress(_ ws: Workspace, _ folder: String) {
      var start: ((Result<Any, Error>) -> Void)?
      ws.catalogSender = { request, reply in
        switch request.str("op") {
        case "start": start = reply
        case "page": reply(.success(["rows": [], "pages": 0, "done": true]))
        case "release": reply(.success(true))
        default: preconditionFailure()
        }
      }
      ws.startBrowser()
      ws.layoutSubtreeIfNeeded()
      let idleX = ws.hint.frame.minX
      precondition(ws.catalogSpinner.isHidden && start == nil)
      ws.useCatalogMode("Auto")
      ws.layoutSubtreeIfNeeded()
      let spinner = ws.catalogSpinner
      precondition(spinner.style == .spinning && spinner.isIndeterminate && !spinner.isHidden)
      precondition(
        ws.hint.stringValue.hasPrefix(L("ui.loading_2")) && !ws.hint.stringValue.contains("0"))
      precondition(
        spinner.frame.maxX < ws.hint.frame.minX && ws.hint.frame.maxX < ws.loadAction.frame.minX)
      precondition(ws.loadAction.symbol == "stop.circle" && start != nil)
      snapshot(ws.side, "catalog-waiting", folder)
      ws.loadAction.block()
      precondition(spinner.isHidden && ws.hint.stringValue == L("ui.stopped"))
      start?(.failure(PierError("late")))
      precondition(ws.hint.stringValue == L("ui.stopped"))
      ws.refresh()
      start?(.failure(PierError("offline")))
      precondition(spinner.isHidden && ws.hint.stringValue == "offline")
      ws.refresh()
      start?(.success(["job": "empty"]))
      start = nil
      ws.layoutSubtreeIfNeeded()
      precondition(spinner.isHidden && ws.hint.frame.minX == idleX)
      precondition(ws.hint.stringValue.hasPrefix("0 " + L("ui.objects")))
      ws.useCatalogMode("Manual")
      ws.catalogSender = nil
    }

    private func checkSmartCount(_ folder: String) {
      let window = MainWindow()
      let profile: Object = ["id": "count-fixture", "revision": 1, "mode": "Auto", "database": "shop"]
      let ws = Workspace(profile, owner: window, restore: true)
      ws.database = "shop"
      var calls = [String]()
      var pending: ((Result<Any, Error>) -> Void)?
      var bytes = "1024"
      ws.catalogSender = { request, reply in
        switch request.str("op") {
        case "start":
          calls.append(request.str("sql"))
          reply(.success(["job": "count"]))
        case "page":
          if calls.last?.contains("DATA_LENGTH") == true {
            reply(.success(["rows": [["304964", bytes]], "pages": 1, "count": 1, "done": true]))
          } else {
            pending = reply
          }
        case "release", "cancel": reply(.success(true))
        default: preconditionFailure()
        }
      }
      let original = Preferences.countMode
      defer { Preferences.countMode = original }
      Preferences.countMode = .smart
      ws.newTab()
      window.active = ws
      let tab = ws.current!
      let shape = TableShape(database: "shop", table: "orders", lite: false, view: false)
      tab.bindTable(shape)
      tab.mode = "classic.table_data"
      let node = ws.browserNode!
      let page = TablePreview(
        request: .init(shape: shape, revision: 1, refresh: ws.refreshID, offset: 0, limit: 100),
        columns: ["id"], rows: Array(repeating: ["1"], count: 100), more: true)
      let bar = tab.tableBar
      bar.show(page.request)
      precondition(bar.total.title == "…")
      bar.show(page.request, page: page)
      bar.box(0, 0, 800, 35)
      func frames() -> [NSRect] {
        bar.layoutSubtreeIfNeeded()
        precondition(!bar.total.isHidden && bar.total.alignsLeading)
        precondition(bar.total.symbol.isEmpty && bar.total.image == nil)
        return [bar.target.frame, bar.total.frame, bar.filterArea]
      }
      let initial = frames()
      func checkTitle(_ title: String) {
        precondition(bar.total.title == title && frames() == initial)
      }
      func load() {
        ws.counts.resetPage(node)
        tab.tableSnapshot = page
        ws.counts.observe(page)
        precondition(ws.counts.measurement(node)?.count == .minimum(101))
      }
      func finish(_ total: Int = 308001) {
        let deliver = pending!
        pending = nil
        deliver(.success(["rows": [[String(total)]], "pages": 1, "count": 1, "done": true]))
      }
      func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.42)) }
      load()
      precondition(calls.isEmpty)
      checkTitle("…")
      ws.counts.cancel()
      checkTitle("—")
      load()
      checkTitle("…")
      precondition(bar.total.toolTip?.contains(TableCount.minimum(101).title) == true)
      precondition(bar.total.toolTip?.hasSuffix(L("counts.help")) == true)
      settle()
      precondition(calls.count == 2 && calls.last == TableCount.query(shape, exact: true))
      precondition(ws.counts.counting(node) && ws.counts.summary(node) == TableCount.estimate(304964).title)
      checkTitle(304964.formatted())
      precondition(bar.total.toolTip?.contains(L("counts.estimated")) == true)
      precondition(bar.total.toolTip?.hasSuffix(L("counts.busy") + "\n" + L("counts.cancelHelp")) == true)
      precondition(bar.total.accessibilityHelp() == L("counts.cancelHelp"))
      precondition(ws.counts.tooltip(node, tree: true).hasSuffix(
        L("counts.treeHelp", ["action": L("counts.cancel")])))
      snapshot(bar, "table-count", folder)
      finish(323020)
      precondition(ws.counts.measurement(node)?.count == .exact(323020))
      checkTitle(323020.formatted())
      let detail = ws.counts.measurement(node)!.detail
      precondition(bar.total.toolTip == detail + "\n" + L("counts.refreshHelp"))
      precondition(bar.total.accessibilityHelp() == L("counts.refreshHelp"))
      precondition(ws.counts.tooltip(node, tree: true) == detail + "\n"
        + L("counts.treeHelp", ["action": L("ctx.count")]))
      bytes = "5242880"
      load()
      settle()
      precondition(calls.count == 3 && ws.counts.measurement(node)?.count == .estimate(304964))
      precondition(bar.total.toolTip?.hasSuffix(L("counts.exactHelp")) == true)
      precondition(bar.total.accessibilityHelp() == L("counts.exactHelp"))
      Preferences.countMode = .exact
      load()
      settle()
      precondition(calls.count == 4 && ws.counts.counting(node))
      checkTitle("…")
      bar.total.performClick(nil)
      finish()
      precondition(ws.counts.measurement(node)?.count == .minimum(101))
      checkTitle("—")
      load()
      tab.tableSnapshot = nil
      settle()
      precondition(calls.count == 4)
      checkTitle("—")
      Preferences.countMode = .manual
      load()
      settle()
      precondition(calls.count == 4)
      bar.total.performClick(nil)
      finish()
      precondition(calls.count == 5 && ws.counts.measurement(node)?.count == .exact(308001))
      Preferences.countMode = .exact
      load()
      settle()
      precondition(ws.counts.counting(node))
      let empty = TablePreview(
        request: .init(shape: shape, revision: 1, refresh: ws.refreshID, offset: 100, limit: 100),
        columns: ["id"], rows: [], more: false)
      tab.tableSnapshot = empty
      ws.counts.observe(empty)
      finish()
      precondition(calls.count == 6 && !ws.counts.counting(node) && ws.counts.measurement(node) == nil)
      Preferences.countMode = .manual
      let last = TablePreview(request: empty.request, columns: ["id"], rows: [["101"]], more: false)
      for current in [empty, last] {
        load()
        ws.counts.exact(browser: true)
        precondition(ws.counts.counting(node))
        tab.tableSnapshot = current
        ws.counts.observe(current)
        finish()
        precondition(!ws.counts.counting(node))
        precondition(ws.counts.measurement(node)?.count == TableCount.observed(current))
      }
      let middle = TablePreview(request: empty.request, columns: page.columns, rows: page.rows, more: true)
      for total in [150, 250] {
        load()
        ws.counts.exact(browser: true)
        tab.tableSnapshot = middle
        ws.counts.observe(middle)
        finish(total)
        let expected: TableCount = total < 201 ? .minimum(201) : .exact(250)
        precondition(ws.counts.measurement(node)?.count == expected)
      }
      bar.total.performClick(nil)
      checkTitle(250.formatted())
      finish(-1)
      checkTitle(250.formatted())
      precondition(bar.total.toolTip?.contains(L("counts.error") + "\n" + L("counts.retry")) == true)
      precondition(bar.total.accessibilityHelp() == L("counts.retry"))
      precondition(!ws.counts.tooltip(node, tree: true).contains(L("counts.retry")))
      bar.total.performClick(nil)
      finish(0)
      checkTitle(0.formatted())
      precondition(bar.total.toolTip?.hasSuffix(L("counts.refreshHelp")) == true)
      for (width, count) in [(400, 71094), (1080, 9_999_999_999)] {
        bar.box(0, 0, CGFloat(width), 35)
        let before = frames()
        bar.total.performClick(nil)
        finish(count)
        precondition(bar.total.title == count.formatted() && frames() == before)
        precondition(bar.total.intrinsicContentSize.width <= bar.total.frame.width)
        precondition(bar.total.frame.maxX < bar.filtering.button.frame.minX)
        precondition(!bar.total.frame.intersects(bar.filterArea))
      }
      load()
      ws.counts.exact(browser: true)
      finish(250)
      bar.total.performClick(nil)
      finish(-1)
      precondition(bar.total.accessibilityHelp() == L("counts.retry"))
      let tail = TablePreview(
        request: .init(shape: shape, revision: 1, refresh: ws.refreshID, offset: 200, limit: 100),
        columns: ["id"], rows: [["201"], ["202"], ["203"]], more: false)
      tab.tableSnapshot = tail
      bar.show(tail.request, page: tail)
      ws.counts.observe(tail)
      precondition(ws.counts.measurement(node)?.count == .exact(203))
      precondition(bar.total.title == 203.formatted())
      precondition(bar.total.accessibilityHelp() == L("counts.refreshHelp"))
      precondition(bar.total.toolTip?.contains(L("counts.error")) == false)
      precondition(!ws.counts.tooltip(node, tree: true).contains(L("counts.error")))
      print("QA: stable count layout, smart, large, always, cancel, late counts, manual and retry OK")
    }

    func checkCatalogOrdering(_ window: MainWindow) {
      let profile: Object = [
        "id": "empty-fixture", "user": "demo", "mode": "Auto", "database": "",
      ]
      let db = Workspace(profile, owner: window, restore: true)
      let lateSource = ComparisonSource("Late", [db])
      lateSource.select(0)
      precondition(lateSource.count == 0 && lateSource.shape == nil)
      var dbQueries = 0
      var first: ((Result<Any, Error>) -> Void)?
      db.catalogSender = { req, reply in
        switch req.str("op") {
        case "start":
          let all = req.str("sql") == "SHOW DATABASES"
          if all { dbQueries += 1 }
          reply(.success(["job": all ? "all" : "tables"]))
        case "page":
          if req.str("job") == "all" && dbQueries == 1 {
            first = reply
            return
          }
          let names =
            req.str("job") == "all"
            ? [["sales"], ["test"], ["later"]] : [["orders", "BASE TABLE"]]
          reply(.success(["rows": names, "pages": 1, "done": true]))
        case "release", "cancel": reply(.success(true))
        default: preconditionFailure()
        }
      }
      db.database = "sales"
      db.newTab()
      db.startBrowser()
      precondition(
        db.catalogReader == nil && db.databaseReader != nil && !db.catalogSpinner.isHidden)
      precondition(db.tree.row(forItem: db.nodes[0].children[0]) >= 0)
      lateSource.refreshList()
      lateSource.table.stringValue = "orders"
      precondition(lateSource.shape?.database == "sales" && lateSource.shape?.table == "orders")
      first?(.success(["rows": [["sales"], ["test"]], "pages": 1, "done": false]))
      first = nil
      precondition(!db.databaseNamesComplete)
      db.databases.selectItem(withTitle: "test")
      db.changeDB()
      precondition(dbQueries == 2 && db.databases.itemTitles == ["sales", "test", "later"])
      precondition(db.database == "test" && db.tree.row(forItem: db.nodes[0].children[0]) >= 0)
      lateSource.refreshList()
      precondition(lateSource.shape == nil)
      guard let active = db.selectedDB, let root = db.server else { exit(109) }
      let group = active.children[0]
      let empty = active.children[1]
      db.activateObject(at: db.tree.row(forItem: empty))
      precondition(!db.tree.isExpandable(empty) && !db.tree.isItemExpanded(empty))
      db.toggleGroup(group)
      precondition(!db.tree.isItemExpanded(group))
      db.installDatabases(["sales", "test", "later", "archive"])
      db.performFilter(retain: true)
      precondition(!db.tree.isItemExpanded(group) && group === active.children.first)
      db.toggleGroup(active)
      db.performFilter(retain: true)
      precondition(!db.tree.isItemExpanded(active))
      db.toggleGroup(root)
      db.installDatabases(["sales", "test", "later", "archive"])
      db.performFilter(retain: true)
      precondition(!db.tree.isItemExpanded(root))
      db.catalogSender = { request, reply in
        switch request.str("op") {
        case "start":
          if request.str("sql") == "SHOW DATABASES" {
            first = reply
          } else {
            reply(.failure(PierError("offline")))
          }
        case "page": reply(.success(["rows": [["test"]], "pages": 1, "done": true]))
        case "release": reply(.success(true))
        default: preconditionFailure()
        }
      }
      db.refresh()
      precondition(!db.catalogSpinner.isHidden && db.hint.stringValue == "offline")
      first?(.success(["job": "all"]))
      first = nil
      precondition(db.catalogSpinner.isHidden && db.hint.stringValue == "offline")
      db.stopBrowser()
      let second = Workspace(profile, owner: window, restore: true)
      second.newTab()
      second.newTab()
      second.newTab()
      second.tabs[0].lease = "simulated"
      second.installDatabases(["information_schema", "shop", "test"])
      precondition(second.tabs.map(\.dbName) == ["", "shop", "shop"])
      second.databaseNamesComplete = true
      second.select(0)
      precondition(
        second.database.isEmpty && second.databases.titleOfSelectedItem == L("ui.select_database"))
      second.stopBrowser()

      let list = Connections([profile])
      let editor = ConnectionEditor(manager: list, path: "", source: profile, duplicate: false)
      editor.database.stringValue = "shop"
      var saved = editor.values()
      saved["id"] = "single-fixture"
      saved["mode"] = "Manual"
      precondition(saved.str("database") == "shop" && saved["databases"] as? [String] == [])
      for scope in [saved, saved.merging(["databases": ["shop"]]) { _, value in value }] {
        let single = Workspace(scope, owner: window)
        let tab = single.current!
        let button = single.strip.buttons[0]
        precondition(button.title == tab.caption && button.toolTip == tab.caption)
        tab.dbName = "logs"
        single.sessionDatabaseChanged(for: tab)
        let outside = L("ui.query_database", ["query": tab.caption, "database": "logs"])
        precondition(button.title == outside && button.accessibilityLabel() == outside)
        tab.dbName = "shop"
        single.sessionDatabaseChanged(for: tab)
        precondition(button.title == tab.caption && button.toolTip == tab.caption)
        single.stopBrowser()
      }

      let scoped = Workspace(["id": "use-fixture", "database": "shop", "mode": "Manual",
                              "databases": ["shop", "logs"]], owner: window, restore: true)
      scoped.newTab()
      scoped.newTab()
      scoped.tabs[1].dbName = "logs"
      scoped.installDatabases(["shop", "logs"])
      scoped.select(0)
      let firstTitle = L("ui.query_database", ["query": scoped.tabs[0].caption, "database": "shop"])
      let secondTitle = L("ui.query_database", ["query": scoped.tabs[1].caption, "database": "logs"])
      precondition(scoped.strip.buttons.map(\.title) == [firstTitle, secondTitle, ""])
      precondition(scoped.strip.buttons[0].toolTip == firstTitle)
      precondition(scoped.strip.buttons[0].accessibilityLabel() == firstTitle)
      scoped.select(1)
      precondition(scoped.database == "logs" && scoped.databases.titleOfSelectedItem == "logs")
      precondition(scoped.strip.buttons[1].title == secondTitle)
      let current = scoped.current!
      let button = scoped.strip.buttons[1]
      func checkHint(_ title: String, _ states: String...) {
        let hint = ([title] + states).joined(separator: " · ")
        precondition(current.tabButton === button && button.title == title)
        precondition(button.toolTip == hint && button.accessibilityHelp() == hint)
        precondition(button.accessibilityLabel() == title)
      }
      current.changed = true
      checkHint(secondTitle, L("result.unsaved"))
      current.running = true
      checkHint(secondTitle, L("result.unsaved"), L("ui.loading_2"))
      current.statusUnknown = true
      checkHint(secondTitle, L("result.unsaved"), L("query.readStatus"))
      current.statusUnknown = false
      current.changed = false
      checkHint(secondTitle, L("ui.loading_2"))
      current.tableName = "orders"
      current.fields = [["id", "int", "NO", "PRI"]]
      current.pk = [0]
      current.job = "change-db"
      current.showPage(["done": true, "error": NSNull(), "sessionDatabase": "sales$2026"])
      let salesTitle = L("ui.query_database", ["query": current.caption, "database": "sales$2026"])
      checkHint(salesTitle)
      precondition(scoped.database == "sales$2026" && scoped.databases.titleOfSelectedItem == scoped.database)
      precondition(scoped.tabs.map(\.dbName) == ["shop", "sales$2026"])
      precondition(current.tableName.isEmpty && current.fields.isEmpty && current.pk.isEmpty)
      precondition(scoped.hint.stringValue == L("catalog.outsideScope") && !scoped.catalogBusy)
      scoped.select(0)
      precondition(scoped.database == "shop" && scoped.databases.titleOfSelectedItem == "shop")
      scoped.select(1)
      precondition(scoped.hint.stringValue == L("catalog.outsideScope"))
      let background = scoped.tabs[0]
      background.running = true
      background.job = "background-change-db"
      background.showPage(["done": true, "error": NSNull(), "sessionDatabase": "logs"])
      let backgroundTitle = L("ui.query_database", ["query": background.caption, "database": "logs"])
      precondition(background.tabButton?.toolTip == backgroundTitle)
      precondition(scoped.current === current && scoped.database == "sales$2026")
      precondition(scoped.databases.titleOfSelectedItem == scoped.database)
      checkHint(salesTitle)
      print("QA: query tab hints, accessibility, activity and foreground/background database changes OK")
      scoped.stopBrowser()
      editor.database.stringValue = ";"
      precondition(editor.dirty && editor.needsSave)
      editor.database.stringValue = "a; b; a"
      precondition(
        editor.values().str("database") == "a"
          && editor.values()["databases"] as? [String] == ["a", "b"])
      print(
        "QA: delayed database discovery, partial cache invalidation, unbound leases, invalid filters OK"
      )
    }
  }
#endif

#if SQLPIER_UI_TESTS
  extension App {
    private func returnEvent(_ tree: NSOutlineView) -> NSEvent {
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: tree.window!.windowNumber,
        context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
        isARepeat: false, keyCode: 36)!
    }

    // Deliver both mouse-up events to AppKit's internal tracking loop. Nothing is posted to other apps.
    private func doubleClick(_ item: Node, in ws: Workspace) {
      let tree = ws.tree
      if backgroundTests {
        let row = tree.row(forItem: item)
        precondition(row >= 0)
        ws.activateObject(at: row)
        return
      }
      guard let window = tree.window else { exit(110) }
      window.makeKey()
      window.makeFirstResponder(tree)
      let row = tree.row(forItem: item)
      precondition(row >= 0)
      tree.scrollRowToVisible(row)
      tree.layoutSubtreeIfNeeded()
      let frame = tree.frameOfCell(atColumn: 0, row: row)
      let pt = tree.convert(NSPoint(x: frame.minX + 35, y: frame.midY), to: nil)
      for clicks in [1, 2] {
        func event(_ type: NSEvent.EventType) -> NSEvent {
          NSEvent.mouseEvent(
            with: type, location: pt, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: clicks, clickCount: clicks, pressure: 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        window.sendEvent(event(.leftMouseDown))
        print(
          "QA: outline tracking", item.title, clicks, row, tree.selectedRow, tree.clickedRow,
          tree.isItemExpanded(item), window.isKeyWindow)
      }
      guard tree.item(atRow: tree.selectedRow) as? Node === item else { exit(116) }
    }

    // 绘制完整按钮而非原始模板，按静止态不透明度区分边缘和实色轮廓。
    private func checkSidebarIcons(_ ws: Workspace) {
      let opacity: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1 : 0.8
      let thresholds: [CGFloat] = [0.15, 0.5, 0.85]
      func contours(_ button: ToolButton, scale: Int) -> [NSRect] {
        let side = Int(button.bounds.width) * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = button.bounds.size
        NSGraphicsContext.saveGraphicsState()
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = context
        context.cgContext.clear(button.bounds)
        button.draw(button.bounds)
        NSGraphicsContext.restoreGraphicsState()
        var bounds = Array(repeating: NSRect.null, count: thresholds.count)
        for y in 0..<side {
          for x in 0..<side {
            let alpha = bitmap.colorAt(x: x, y: y)!.alphaComponent / opacity
            for i in thresholds.indices where alpha >= thresholds[i] {
              bounds[i] = bounds[i].union(NSRect(x: x, y: y, width: 1, height: 1))
            }
          }
        }
        let center = CGFloat(side) / 2
        let edge = CGFloat(14 * scale)
        precondition(abs(bounds[0].width - edge) <= 1 && abs(bounds[0].height - edge) <= 1)
        for ink in bounds {
          precondition(!ink.isNull && abs(ink.midX - center) <= 0.5 && abs(ink.midY - center) <= 0.5)
        }
        return bounds
      }
      for scale in [1, 2] {
        let tables = contours(ws.createTableButton, scale: scale)
        let options = contours(ws.metadataOptions, scale: scale)
        for (table, sliders) in zip(tables, options) {
          precondition(abs(table.width - sliders.width) <= 1 && abs(table.height - sliders.height) <= 1)
          precondition(abs(table.midY - sliders.midY) <= 0.5)
        }
      }
    }

    private func checkFieldIcons(_ window: MainWindow, _ folder: String) {
      for icon in FieldIcon.allCases {
        precondition(icon.image.isTemplate && icon.image.size == NSSize(width: 14, height: 14))
        precondition(icon.image === icon.image)
        precondition(icon.browserImage === icon.browserImage && icon.browserImage.isTemplate)
        precondition(icon.browserImage !== icon.image)
      }
      let ws = Workspace(
        ["id": "icons", "host": "localhost", "user": "root", "database": "shop", "mode": "Manual"],
        owner: window, restore: true)
      let p = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 1040, height: 735), styleMask: [.titled],
        backing: .buffered, defer: false)
      p.isReleasedWhenClosed = false
      p.contentView = ws
      ws.newTab()
      ws.startBrowser()
      let group = Node(L("ui.tables"), "group")
      let table = Node("customers", "table")
      let fields = Node(L("ui.columns"), "fields")
      table.loaded = true
      fields.loaded = true
      group.children = [table]
      table.children = [fields]
      let data = [
        ("id", "int(11)"), ("group_id", "int(11)"), ("name", "varchar(80)"),
        ("region", "varchar(64)"),
        ("priority", "smallint"), ("credit", "decimal(12,2)"), ("verified", "boolean"),
        ("mask", "bit(8)"), ("birthday", "date"), ("start_time", "time"),
        ("created_at", "timestamp"),
        ("picture", "blob"), ("options", "json"), ("level", "enum('A','B')"),
        ("roles", "set('X','Y')"),
        ("location", "point"), ("uid", "uuid"), ("address", "inet6"), ("embedding", "vector(16)"),
        ("custom", "domain"),
      ]
      fields.children = data.map { name, type in
        let node = Node(name, "column")
        node.detail = type
        node.primary = name == "id"
        return node
      }
      ws.nodes = [group, Node(L("ui.views"), "group")]
      ws.performFilter()
      ws.split.setPosition(321, ofDividerAt: 0)
      ws.layoutSubtreeIfNeeded()
      ws.tree.expandItem(table)
      ws.tree.expandItem(fields)
      precondition(ws.tree.numberOfRows >= data.count)
      let index = ws.tree.row(forItem: fields.children[4])
      precondition(index >= 0)
      for (key, theme) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        p.appearance = NSAppearance(named: theme)
        ws.tree.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        ws.layoutSubtreeIfNeeded()
        let row = ws.tree.rowView(atRow: index, makeIfNecessary: true)!
        row.isEmphasized = true
        let cell = ws.tree.view(atColumn: 0, row: index, makeIfNecessary: true) as! SchemaCell
        precondition(cell.isField && cell.imageView?.image === FieldIcon.integer.browserImage)
        cell.layoutSubtreeIfNeeded()
        let detail = cell.convert(cell.detail.frame, to: ws.side)
        precondition(detail.width >= cell.detail.intrinsicContentSize.width + 4)
        precondition(detail.maxX <= ws.side.bounds.maxX - 6,
          "Field type \(detail) outside sidebar \(ws.side.bounds) at \(cell.frame)")
        let ink =
          NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
          ? NSColor.alternateSelectedControlTextColor : Design.accent
        precondition(cell.rowSelected)
        precondition(cell.textField?.textColor == ink && cell.detail.textColor == ink)
        precondition(cell.imageView?.contentTintColor == ink)
        snapshot(ws.side, "types-" + key, folder)
        ws.tree.deselectAll(nil)
        ws.layoutSubtreeIfNeeded()
        precondition(
          cell.textField?.textColor == Design.muted && cell.detail.textColor == Design.muted)
        precondition(cell.imageView?.contentTintColor == Design.muted)
      }
      p.orderOut(nil)
      print("QA: SQL type families + locale-independent T in light and dark appearances OK")
    }

    private func checkRunKeys(_ w: MainWindow, _ original: QueryPane, _ folder: String) {
      guard let ws = w.active, let window = w.window, let menu = NSApp.mainMenu else { exit(111) }
      let previous = menuTestWindow
      if backgroundTests { menuTestWindow = w } else { window.makeKeyAndOrderFront(nil) }
      let statement = "SELECT 42 AS answer"
      ws.newTab(sql: statement + " UNION ALL SELECT 99")
      guard let tab = ws.current else { exit(112) }
      window.makeFirstResponder(tab.editor)
      func run(_ modifiers: NSEvent.ModifierFlags) {
        tab.editor.setSelectedRange(NSRange(location: 0, length: statement.utf16.count))
        let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: modifiers,
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: modifiers.contains(.shift) ? "R" : "r",
          charactersIgnoringModifiers: modifiers.contains(.shift) ? "R" : "r", isARepeat: false,
          keyCode: 15)!
        guard menu.performKeyEquivalent(with: event) else {
          print("No menu match", modifiers.rawValue)
          exit(113)
        }
      }
      func check(_ stage: Int, _ attempt: Int = 0) {
        guard attempt < 120 else { exit(114) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
          guard w === self.current else {
            guard self.windows.contains(where: { $0 === w }), window.attachedSheet == nil else {
              exit(115)
            }
            if attempt == 0 || attempt == 16 { NSApp.activate(ignoringOtherApps: true) }
            if NSApp.isActive { window.makeKeyAndOrderFront(nil) }
            check(stage, attempt + 1)
            return
          }
          if tab.running || ws.catalogBusy {
            check(stage, attempt + 1)
            return
          }
          switch stage {
          case 0:
            run(.command)
            precondition(tab.running)
            check(1)
          case 1:
            precondition(tab.rows.count == 1 && cellText(tab.rows[0][0]) == "42")
            run([.shift, .command])
            precondition(tab.running)
            check(2)
          case 2:
            precondition(tab.rows.count == 2 && cellText(tab.rows[1][0]) == "99")
            let version = ws.refreshID
            run([.option, .command])
            precondition(ws.refreshID > version && !tab.running)
            check(3)
          default:
            precondition(tab.rows.count == 2)
            ws.closeCurrent()
            precondition(ws.current === original)
            if let orders = ws.selectedDB?.children.first?.children.first(where: {
              $0.title == "orders"
            }) {
              ws.tree.selectRowIndexes([ws.tree.row(forItem: orders)], byExtendingSelection: false)
            }
            print(
              "QA: menu key dispatch ⌘R selected 1 row, ⇧⌘R all 2 rows, ⌥⌘R refreshed only the tree OK"
            )
            self.menuTestWindow = previous
            self.checkEditor(w, original, folder)
          }
        }
      }
      check(0)
    }
  }
#endif
