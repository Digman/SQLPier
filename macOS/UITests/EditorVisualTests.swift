#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkEditor(_ host: MainWindow, _ original: QueryPane, _ folder: String) {
      guard let workspace = host.active, original.profile.str("id") == "demo" else { exit(151) }
      let first = "select name from customers where id = 1;"
      let last = "select id from orders limit 2;"
      workspace.newTab(sql: first + "\n" + last)
      guard let tab = workspace.current, tab.profile.str("id") == "demo" else { exit(152) }
      let editor = tab.editor
      host.window?.makeFirstResponder(editor)
      let start = (first + "\n").utf16.count
      guard
        let style = editor.layoutManager?.temporaryAttribute(
          .foregroundColor,
          atCharacterIndex: 0, effectiveRange: nil) as? NSColor
      else { exit(153) }
      precondition(style == Design.keyword)
      editor.setSelectedRange(NSRange(location: start + 3, length: 0))
      host.formatSQL(.current)
      precondition(editor.string == first + "\nSELECT id\nFROM orders\nLIMIT 2;")
      editor.setSelectedRange(NSRange(location: 0, length: 6))
      host.formatSQL(.selection)
      precondition(
        editor.selectedRange().length == 6 && editor.string.hasPrefix("SELECT name from"))
      host.formatSQL(.all)
      precondition(editor.string.hasPrefix("SELECT name\nFROM customers\nWHERE id = 1;"))
      editor.options = ["customers", "orders"]
      var pick = 0
      let token = (editor.string as NSString).range(of: "cust")
      let candidates = editor.completions(forPartialWordRange: token, indexOfSelectedItem: &pick)
      precondition(candidates.contains("customers") && !candidates.contains("orders"))
      editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
      let plan = "ui.explain_2"
      let actions = tab.editorMenu(NSMenu()).items.filter { $0.identifier?.rawValue == plan }
      precondition(actions.count == 1 && actions[0].title == L(plan))
      respondToAlert(false)
      (actions[0] as! CommandItem).invoke()
      precondition(!tab.running && tab.history.isEmpty && tab.job.isEmpty)
      editor.setSelectedRange(NSRange(location: 2, length: 0))
      let prior = menuTestWindow
      menuTestWindow = host
      precondition(Shortcuts.shared.isAvailable(plan))
      Shortcuts.shared.invoke(plan)
      menuTestWindow = prior
      let startTime = ProcessInfo.processInfo.systemUptime
      var millis = 0
      let run = host.nativeBar.items.first { $0.itemIdentifier.rawValue == "ui.run" }!
      func check(_ phase: Int, _ attempt: Int = 0) {
        if attempt > (phase == 6 ? 900 : 220) {
          print("Editor timeout", phase, tab.message.prefix(60))
          exit(154)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
          if tab.running || tab.pageLoading || !tab.sampleReads.isEmpty {
            check(phase, attempt + 1)
            return
          }
          switch phase {
          case 0:
            precondition(!tab.failed && tab.cols.contains("detail") && !tab.rows.isEmpty)
            precondition(tab.history.first?.hasPrefix("EXPLAIN QUERY PLAN SELECT name") == true)
            let sql = "SELECT sum(a.id*b.id) FROM orders a CROSS JOIN orders b CROSS JOIN orders c"
            var stops = 0
            tab.sendCancellation = { [weak owner = tab] request, receive in
              stops += 1
              precondition(stops == 1 && request.str("job") == owner?.job)
              RPC.send(request, receive)
            }
            tab.runSQL(sql, origin: .editor)
            precondition(tab.running && tab.tabButton?.indicator == nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
              precondition(tab.running && !tab.pendingStart && !tab.job.isEmpty)
              precondition(tab.tabButton?.indicator?.style == .spinning && tab.canStop)
              tab.stop()
              tab.stop()
              precondition(stops == 1 && !tab.canStop && tab.summary.stringValue == L("query.stopping"))
            }
          case 1:
            tab.sendCancellation = RPC.send
            precondition(tab.tabButton?.indicator == nil && !tab.stoppingQuery)
            precondition(tab.failed && !tab.canUseGrid && tab.mode == "ui.messages")
            precondition(
              !tab.detailBox.isHidden && !tab.detail.string.isEmpty && tab.history.count == 2)
            tab.runSQL("SELECT 17 AS value; SELECT '🌊' AS ocean", origin: .editor)
          case 2:
            precondition(tab.resultCount == 2 && tab.cols == ["value"] && !tab.failed)
            precondition(tab.canUseGrid && cellText(tab.display[0][0]) == "17")
            tab.showResult(1)
          case 3:
            precondition(tab.cols == ["ocean"] && cellText(tab.display[0][0]) == "🌊")
            let query = """
              WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x WHERE n<1000000)
              SELECT n, 'SQLPier' AS label FROM x
              """
            millis = Int(ProcessInfo.processInfo.systemUptime * 1000)
            tab.runSQL(query, origin: .editor)
          case 4:
            precondition(tab.resultRows == 1_000_000 && tab.rows.count == 250 && tab.visiblePages == 4000)
            precondition(cellText(tab.display[0][0]) == "1")
            millis = Int(ProcessInfo.processInfo.systemUptime * 1000) - millis
            tab.jump(tab.visiblePages - 1)
          case 5:
            precondition(cellText(tab.display.last![0]) == "1000000")
            precondition(tab.pager.frame.width >= tab.pager.intrinsicContentSize.width)
            precondition(tab.pager.stringValue == "\(tab.visiblePages) / \(tab.visiblePages)")
            tab.filter.stringValue = "999999"
            tab.applyFilter(debounce: true)
            tab.filter.stringValue = "1000000"
            tab.applyFilter()
          case 6:
            precondition(tab.display.count == 1 && cellText(tab.display[0][0]) == "1000000")
            precondition(tab.page == 0 && tab.pager.stringValue == "1 / 1")
            precondition(!tab.next.isEnabled && !tab.back.isEnabled)
            tab.filter.stringValue = ""
            tab.applyFilter()
          case 7:
            precondition(tab.page == 0 && tab.pager.stringValue == "1 / \(tab.visiblePages)")
            precondition(cellText(tab.display[0][0]) == "1")
            let lastValue = cellText(tab.display.last![0])
            tab.tableView(tab.grid, didClick: tab.grid.tableColumns[0])
            tab.tableView(tab.grid, didClick: tab.grid.tableColumns[0])
            precondition(cellText(tab.display[0][0]) == lastValue)
            tab.grid.scrollRowToVisible(tab.grid.numberOfRows - 1)
            tab.gridBox.layoutSubtreeIfNeeded()
            tab.showSection("ui.history")
            precondition(tab.history.count == 4 && tab.detail.string.contains("EXPLAIN QUERY PLAN"))
            tab.showResult(0)
            tab.jump(1)
          case 8:
            precondition(tab.page == 1)
            tab.jump(-1)
          case 9:
            let changed = tab.sampleChanged, lease = tab.lease
            precondition(run.isEnabled && host.transactionTarget === tab && !lease.isEmpty)
            tab.sampleChanged = true
            workspace.readSchema("SELECT 1 AS value") { result in
              guard let data = try? result.get() as? Object, data.rows.count == 1 else {
                preconditionFailure("Sample metadata read failed")
              }
              precondition(tab.lease == lease)
              tab.sampleChanged = changed
            }
            precondition(!run.isEnabled && host.transactionTarget == nil)
          default:
            precondition(run.isEnabled && host.transactionTarget === tab)
            precondition(tab.page == 0 && tab.canUseGrid && tab.history.count == 4)
            print(
              "QA: editor highlight, 3 format scopes, completion, EXPLAIN, stop, messages, 2 results, 1M sorted/filtered, pages",
              tab.pages, "complete ms", millis, "total s",
              ProcessInfo.processInfo.systemUptime - startTime)
            self.checkQueryProfile(host, tab, folder) {
              self.checkQueryLibrary(host, tab, original, folder)
            }
            return
          }
          check(phase + 1)
        }
      }
      check(0)
    }
  }
#endif

#if SQLPIER_UI_TESTS
  extension App {
    func checkQueryLibrary(
      _ w: MainWindow, _ tab: QueryPane, _ original: QueryPane, _ folder: String
    ) {
      guard previewFolder == folder, let workspace = w.active, workspace.current === tab,
        tab.profile.str("id") == "demo",
        let home = ProcessInfo.processInfo.environment["SQLPIER_HOME"]
      else { exit(155) }
      let isCN = Language.current.locale == "zh-Hans"
      let favorites = [
        SavedQuery(
          title: isCN ? "区域销售汇总" : "Sales by region",
          sql: """
            SELECT
                region,
                COUNT(*) AS order_count,
                ROUND(SUM(amount), 2) AS revenue
            FROM orders
            WHERE status = 'Paid'
            GROUP BY region
            ORDER BY revenue DESC;
            """),
        SavedQuery(
          title: isCN ? "待处理订单" : "Pending orders",
          sql: "SELECT id, customer, amount FROM orders WHERE status = 'Pending';"),
        SavedQuery(
          title: isCN ? "最近 30 笔订单" : "Latest 30 orders",
          sql: "SELECT * FROM orders ORDER BY id DESC LIMIT 30;"),
        SavedQuery(
          title: isCN ? "客户所在城市" : "Customer locations",
          sql: "SELECT name, city FROM customers ORDER BY city;"),
      ]
      do {
        precondition(FavoriteStore.shared.all.isEmpty)
        for entry in favorites { try FavoriteStore.shared.change(nil, to: entry) }
      } catch { exit(156) }
      let favoritesMenu = NSApp.mainMenu!.items.compactMap(\.submenu).first { $0.delegate === favoriteCommands }!
      favoriteCommands.menuNeedsUpdate(favoritesMenu)
      let count = favoritesMenu.items.count
      favoriteCommands.menuNeedsUpdate(favoritesMenu)
      precondition(favoritesMenu.items.count == count && favoritesMenu.items.last?.title == FavoriteStore.shared.all.last?.title)
      let target = NSRange(location: 0, length: tab.editor.string.utf16.count)
      tab.editor.setSelectedRange(target)
      w.favorites()
      func phase(_ step: Int, _ tries: Int = 0) {
        guard tries < 90 else {
          print("Library timeout", step)
          exit(157)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) {
          switch step {
          case 0:
            guard let ui = w.queryLibrary, ui.panel.isVisible else { return phase(step, tries + 1) }
            ui.panel.appearance = NSAppearance(named: .aqua)
            ui.refresh(prefer: favorites[0].title)
            precondition(ui.items.count == 4 && ui.sql.string == favorites[0].sql)
            precondition(
              [ui.add, ui.rename, ui.trash, ui.reload, ui.copy].allSatisfy { $0.image != nil })
            precondition(
              ui.list.rowView(atRow: ui.list.selectedRow, makeIfNecessary: true)?.isSelected == true
            )
            self.snapshot(ui.root, "library", folder)
            ui.search.stringValue = "rEveNue"
            ui.filter()
            precondition(ui.items == [favorites[0]] && ui.selected == favorites[0])
            ui.search.stringValue = "missing column"
            ui.filter()
            precondition(ui.items.isEmpty && ui.selected == nil && !ui.openButton.isEnabled)
            ui.section.selectedSegment = 1
            ui.changeSection()
            ui.panel.appearance = NSAppearance(named: .darkAqua)
            ui.panel.setContentSize(NSSize(width: 744, height: 360))
            precondition(ui.items.count == 4 && ui.selected?.sql == tab.history.first)
            let record = ui.selected!.record!
            precondition(ui.caption.stringValue == record.statusTitle && ui.caption.toolTip == record.title)
            for field in [ui.caption, ui.summary] {
              precondition(field.cell!.cellSize.width <= field.frame.width)
            }
            self.snapshot(ui.root, "library-history", folder)
            let before = tab.timeline
            let date = Date().addingTimeInterval(1)
            for sql in ["SELECT 11", "SELECT 22"] {
              tab.timeline.begin(sql, job: sql, profile: tab.profile, database: "main", date: date)
            }
            ui.refresh()
            precondition(ui.items[0].title == ui.items[1].title)
            ui.list.selectRowIndexes([1], byExtendingSelection: false)
            let selectedID = ui.selected!.record!.id
            ui.search.stringValue = "SELECT"
            ui.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: ui.search))
            ui.refresh()
            precondition(ui.selected?.record?.id == selectedID)
            tab.timeline = before
            ui.section.selectedSegment = 0
            ui.changeSection()
            ui.refresh(prefer: favorites[0].title)
            ui.insert()
          case 1:
            guard w.queryLibrary == nil && w.window?.attachedSheet == nil else {
              return phase(step, tries + 1)
            }
            precondition(
              tab.editor.string == favorites[0].sql && tab.history.count == 4 && tab.changed)
            tab.pickHistory()
          case 2:
            guard let ui = w.queryLibrary, ui.history else { return phase(step, tries + 1) }
            ui.search.stringValue = "explain"
            ui.filter()
            precondition(ui.items.count == 1)
            ui.open()
          default:
            guard w.queryLibrary == nil && w.window?.attachedSheet == nil,
              let work = workspace.current, work !== tab
            else { return phase(step, tries + 1) }
            precondition(work.editor.string == tab.history.last && work.job.isEmpty && work.changed)
            work.changed = false
            workspace.closeCurrent()
            precondition(workspace.current === tab)
            let file = URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString + ".sql")
            do {
              for value in favorites { try FavoriteStore.shared.change(value, to: nil) }
              self.favoriteCommands.menuNeedsUpdate(favoritesMenu)
              try Data("SELECT '香港'".utf8).write(to: file, options: .withoutOverwriting)
              w.openSQL(file)
              guard let opened = workspace.current, opened.document?.url == file else { exit(158) }
              precondition(opened.editor.string == "SELECT '香港'" && opened.job.isEmpty)
              let end = opened.editor.string.utf16.count
              opened.editor.insertText(" ", replacementRange: NSRange(location: end, length: 0))
              precondition(opened.changed && SessionCloseReview(tabs: [opened], subset: true, connection: nil) != nil)
              opened.editor.insertText("", replacementRange: NSRange(location: end, length: 1))
              precondition(!opened.changed && SessionCloseReview(tabs: [opened], subset: true, connection: nil) == nil)
              opened.editor.insertText(
                ";",
                replacementRange: NSRange(location: opened.editor.string.utf16.count, length: 0))
              w.saveSQL(opened)
              let updated = try SQLDocument.open(file)
              precondition(updated.sql == "SELECT '香港';" && !opened.changed && opened.job.isEmpty)
              opened.editor.insertText("港", replacementRange: NSRange(location: 8, length: 1))
              precondition(opened.changed)
              opened.editor.insertText("香", replacementRange: NSRange(location: 8, length: 1))
              precondition(!opened.changed)
              workspace.closeCurrent()
            } catch {
              print("Library file test failed")
              exit(159)
            }
            tab.changed = false
            precondition(!tab.closeRisk.mayRollback)
            workspace.closeCurrent()
            precondition(workspace.current === original)
            print(
              "QA: library, favorites, search, insert, history, new tab and SQL file round trip without execution OK"
            )
            if Self.reviewGroup == "editor" { self.finishGroup(); return }
            self.checkWorkbench(w, original, folder)
            return
          }
          phase(step + 1)
        }
      }
      phase(0)
    }
  }
#endif

#if SQLPIER_UI_TESTS
  extension App {
    func checkQueryProfile(
      _ host: MainWindow, _ previous: QueryPane, _ folder: String, done: @escaping () -> Void
    ) {
      guard let workspace = host.active, previous.profile.str("id") == "demo",
        workspace.current === previous
      else { exit(228) }
      let query = "SELECT id, customer, region, amount FROM orders ORDER BY amount DESC LIMIT 360"
      workspace.newTab(sql: query)
      guard let tab = workspace.current, tab !== previous else { exit(228) }
      let board = NSPasteboard.withUniqueName()
      tab.toggleProfiling()
      tab.run()
      var matchingRegion = ""
      func inspect(_ stage: Int, _ n: Int = 0) {
        guard n < 100 else {
          print("QA profiler timeout", stage)
          exit(228)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
          if tab.pageLoading || tab.running || tab.selectionRead != nil {
            inspect(stage, n + 1)
            return
          }
          switch stage {
          case 0:
            guard tab.canUseGrid, tab.resultRows == 360, tab.pages > 1,
              tab.analysis?.engine == "sqlite",
              tab.analysis?.counters?["Run"] == 1
            else { exit(228) }
            tab.grid.selectRowIndexes([0, 2], byExtendingSelection: false)
            tab.grid.cellColumns = [2]
            let menu = tab.rowMenu(2, 2)
            let id = menu.items.compactMap { $0.identifier?.rawValue }
            precondition(id.contains("grid.copyRows") && id.contains("ui.copy_selection"))
            let filter = menu.items.first { $0.identifier?.rawValue == "grid.filter" }?.submenu
            guard
              let action = filter?.items.first(where: { $0.identifier?.rawValue == "grid.eq" })
                as? CommandItem
            else { exit(228) }
            matchingRegion = cellText(tab.display[2][2])
            action.invoke()
            precondition(!action.validateMenuItem(action))
          case 1:
            precondition(
              tab.columnFilter != nil && !tab.display.isEmpty
                && tab.display.allSatisfy { cellText($0[2]) == matchingRegion })
            tab.checkExecutionStatus()
          case 2:
            precondition(tab.filteredResult != nil && !tab.display.isEmpty)
            precondition(tab.display.allSatisfy { cellText($0[2]) == matchingRegion })
            tab.refreshedRows = ("sample", true)
            tab.message = "sample"
            tab.filter.stringValue = "not-in-any-demo-row"
            tab.applyFilter()
          case 3:
            precondition(
              tab.summary.stringValue.contains("sample") && tab.summary.textColor == .systemOrange)
            tab.refreshedRows = nil
            precondition(tab.pager.isHidden && tab.display.isEmpty && !tab.summary.isHiddenOrHasHiddenAncestor)
            let zero = L("grid.filtered", ["shown": 0.formatted(), "total": tab.resultRows.formatted()])
            precondition(tab.summary.stringValue.contains(zero) && tab.summary.toolTip?.contains(zero) == true)
            tab.filter.stringValue = ""
            tab.clearCondition.performClick(nil)
          case 4:
            precondition(
              tab.columnFilter == nil && tab.display.count == tab.rows.count && tab.page == 0)
            tab.copyCachedResult(.json, headers: false, to: board)
          case 5:
            guard let text = board.string(forType: .string),
              let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object,
              value.rows.count == 360
            else { exit(228) }
            let version = board.changeCount
            tab.grid.deselectAll(nil)
            tab.copyBlock(headers: false, to: board)
            precondition(board.changeCount == version)
            board.releaseGlobally()
            tab.showSection("classic.profiler")
            guard let pane = tab.profilerPane, !pane.isHidden else { exit(228) }
            self.snapshot(tab.bottom, "profile", folder)
            let history = tab.history.count
            tab.checkExecutionStatus()
            precondition(tab.mode.isEmpty && tab.history.count == history)
          default:
            precondition(
              tab.canUseGrid && tab.history.count == 1 && tab.analysis?.counters?["Run"] == 1)
            tab.changed = false
            workspace.closeCurrent()
            precondition(workspace.current === previous)
            print(
              "QA: profiled SELECT, column filter, stale menu, cached multi-page copy and non-executing status read OK"
            )
            done()
            return
          }
          inspect(stage + 1)
        }
      }
      inspect(0)
    }
  }
#endif
