#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// 两个同名示例连接，按页面身份定位；仅测试进程内事件，不向桌面发键。
    func checkPaletteNavigation(_ owner: MainWindow, to ws: Workspace) {
      guard let window = owner.window, let target = ws.selectedPage, owner.active !== ws else {
        preconditionFailure()
      }
      let original = menuTestWindow
      menuTestWindow = owner
      defer { menuTestWindow = original }
      let palette = CommandPalette()
      RunLoop.main.perform(inModes: [.modalPanel]) {
        precondition(NSApp.modalWindow?.title == L("command.heading"))
        palette.scope.selectedSegment = 2
        palette.search.stringValue = target.title
        palette.refresh()
        let index = palette.options.firstIndex { item in
          if case .page(let workspace, let page) = item.target { return workspace === ws && page === target }
          return false
        }!
        palette.list.selectRowIndexes([index], byExtendingSelection: false)
        NSApp.stopModal(withCode: .OK)
      }
      let job = target.tab.job
      palette.present(in: owner)
      precondition(owner.active === ws && ws.selectedPage === target && target.tab.job == job)
      let shortcut = NSApp.mainMenu!.items.compactMap(\.submenu).flatMap(\.items).first {
        $0.identifier?.rawValue == "command.palette"
      } as! CommandItem
      let invoke = shortcut.handler
      defer { shortcut.handler = invoke }
      var calls = 0
      shortcut.handler = { calls += 1 }
      for (i, flags) in [NSEvent.ModifierFlags.shift, [], .shift, []].enumerated() {
        let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
          timestamp: Double(i) / 20, windowNumber: window.windowNumber, context: nil, characters: "",
          charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56)!
        NSApp.sendEvent(event)
      }
      precondition(calls == 1)
      print("QA: local double Shift and cross-connection palette navigation OK")
    }

    /// 使用示例查询和独立剪贴板，不执行搜索结果中的数据库命令。
    func checkPaletteAndReport(_ owner: MainWindow, _ tab: QueryPane, _ folder: String) {
      guard let window = owner.window, let ws = owner.active, ws.profile.str("id") == "demo",
        let source = tab.reportSource else { preconditionFailure() }
      let prior = menuTestWindow, focus = window.firstResponder, size = window.contentLayoutRect.size
      let rows = tab.grid.selectedRowIndexes, columns = tab.grid.cellColumns
      let board = NSPasteboard.withUniqueName()
      menuTestWindow = owner
      defer {
        board.releaseGlobally()
        menuTestWindow = prior
        tab.grid.selectRowIndexes(rows, byExtendingSelection: false)
        tab.grid.cellColumns = columns
        window.setContentSize(size)
        window.makeFirstResponder(focus)
      }
      let keys = Shortcuts.shared
      precondition(window.makeFirstResponder(tab.grid))
      tab.grid.selectRowIndexes([1, 3], byExtendingSelection: false)
      tab.grid.cellColumns = [0]
      precondition(keys.isAvailable("grid.copyMarkdown") && keys.isAvailable("grid.markdownReport"))
      for name in ["执行计划", "explain"] {
        precondition(keys.search(name, filter: 0).contains("ui.explain_2"))
      }
      precondition(keys.search("cmd+r", filter: 0).first == Shortcuts.run)
      precondition(keys.change("grid.markdownReport", .function(17, .control)) == nil)
      let menu = tab.rowMenu(1, 0)
      let action = menu.items.first { $0.identifier?.rawValue == "grid.markdownReport" } as! CommandItem
      precondition(Chord(action) == .function(17, .control) && action.validateMenuItem(action))
      let palette = CommandPalette()
      let chooser = palette.makeDialog(in: owner)
      let scope = palette.scope
      let settings = scope.superview!.subviews.compactMap { $0 as? NSButton }.first {
        $0.title == L("menu.keys")
      }!
      precondition(scope.segmentDistribution == .fillEqually && scope.segmentCount == 3)
      precondition(scope.frame.minX == palette.search.frame.minX && settings.frame.maxX == palette.search.frame.maxX)
      precondition(settings.frame.width >= settings.intrinsicContentSize.width)
      precondition(settings.frame.minX - scope.frame.maxX == DialogActions.gap)
      precondition(settings.frame.midY == scope.frame.midY)
      let form = MarkdownReportDialog(MarkdownReport(report: tab.queryReport, database: source.database, set: tab.set),
        rows: 2, columns: 1)
      precondition([form.plan, form.sql, form.database].allSatisfy { $0.state == .off })
      palette.search.stringValue = "md"
      palette.refresh()
      precondition(palette.options.contains { $0.enabled && $0.title == L("grid.markdownReport") })
      precondition(!palette.options.contains { $0.title == L("ui.import_csv") || $0.title == L("work.detach") })
      for (width, height) in [(1024, 680), (1440, 900)] {
        window.setContentSize(.init(width: width, height: height))
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
          for (name, view) in [("palette", chooser.root), ("report", form.dialog.root)] {
            view.window?.appearance = NSAppearance(named: appearance)
            precondition(view.bounds.width < CGFloat(width) && view.bounds.height < CGFloat(height))
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
              snapshot(view, "\(name)-\(width)-\(mode)", folder)
            }
          }
        }
      }
      palette.search.stringValue = ""
      palette.scope.selectedSegment = 2
      palette.refresh()
      precondition(palette.options.count == owner.workspaces.flatMap(\.workPages).count)
      precondition(palette.options.contains { $0.title == tab.caption })
      palette.scope.selectedSegment = 1
      palette.search.stringValue = "no-match-987654321"
      palette.refresh()
      precondition(palette.options.isEmpty && !chooser.apply.isEnabled)
      palette.search.stringValue = "grid.markdownReport"
      palette.refresh()
      precondition(palette.options.count == 1 && chooser.apply.isEnabled)
      precondition(keys.change("grid.markdownReport", nil) == nil)
      func waitForCopy() {
        let end = Date(timeIntervalSinceNow: 3)
        while tab.selectionRead != nil && Date() < end {
          RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(tab.selectionRead == nil)
      }
      tab.copyMarkdownTable(to: board)
      waitForCopy()
      let table = board.string(forType: .string)!
      precondition(table.contains("| --- |") && !table.contains("| --- | --- |"))
      func answer(_ result: NSApplication.ModalResponse) {
        RunLoop.main.perform(inModes: [.modalPanel]) {
          precondition(NSApp.modalWindow?.title == L("grid.markdownReport"))
          NSApp.stopModal(withCode: result)
        }
      }
      let version = board.changeCount
      answer(.cancel)
      tab.copyMarkdownReport(to: board)
      precondition(board.changeCount == version)
      answer(.OK)
      tab.copyMarkdownReport(to: board)
      waitForCopy()
      let report = board.string(forType: .string)!
      precondition(report.contains(L("report.title")) && report.contains(table))
      precondition(!report.contains(source.sql) && !report.contains("```sql"))
      answer(.OK)
      tab.copyMarkdownReport(to: board)
      QueryPane.publishText("other", to: board)
      waitForCopy()
      precondition(board.string(forType: .string) == "other")
      tab.grid.deselectAll(nil)
      precondition(!action.validateMenuItem(action) && !keys.isAvailable("grid.markdownReport"))
      let empty = CommandPalette()
      let blocked = empty.makeDialog(in: owner)
      empty.search.stringValue = "grid.markdownReport"
      empty.refresh()
      precondition(!blocked.apply.isEnabled && empty.options.first?.detail.hasPrefix(L("command.selectResult")) == true)
      precondition(tab.job == source.job && !tab.running)
      print("QA: command search, shortcut routing, disabled state, selected Markdown and private report OK")
    }
  }
#endif
