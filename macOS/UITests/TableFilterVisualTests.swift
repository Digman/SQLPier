#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    private func checkFilterWidth(_ bar: TableBrowseBar) {
      let original = bar.frame
      defer { bar.frame = original; bar.layoutSubtreeIfNeeded() }
      let controls = bar.filtering
      func resize(_ width: CGFloat) {
        bar.setFrameSize(.init(width: width, height: original.height))
        bar.layoutSubtreeIfNeeded()
      }
      resize(720)
      precondition(bar.more && !controls.search.isHidden && controls.search.frame.width >= 126)
      let occupied = bar.bounds.width - controls.button.frame.minX - 33
      for start: CGFloat in [376, 377, 437, 438] {
        resize(start + occupied)
        precondition(controls.search.isHidden == (start < 377))
        if bar.request?.filter.isEmpty == false {
          precondition(controls.button.selected && controls.button.isEnabled)
          precondition(!controls.matches.isHidden && controls.matches.isEnabled)
          precondition(bar.bounds.contains(controls.matches.frame) && controls.matches.frame.maxX <= controls.button.frame.minX)
        }
        guard !controls.search.isHidden else { continue }
        precondition(controls.search.frame.maxX <= controls.button.frame.minX)
        for view: NSView in [bar.target, bar.total, controls.matches] where !view.isHidden {
          precondition(view.frame.width > 0 && view.frame.maxX <= controls.search.frame.minX)
        }
      }
    }

    private func checkFilterRecovery(_ pane: QueryPane, _ request: TablePreviewRequest, done: @escaping () -> Void) {
      let bar = pane.tableBar, controls = bar.filtering, table = pane.preview.table
      let sender = pane.sendTableRead, number = pane.requestNumber
      let ids = pane.preview.rows.map { cellText($0[0]) }, range = bar.range.stringValue
      let columns = table.tableColumns.map(\.identifier)
      table.selectRowIndexes([2], byExtendingSelection: false)
      func retained() {
        precondition(pane.previewActive && !pane.previewLoading && bar.interactiveRequest == request)
        precondition(pane.tableSnapshot?.request == request && bar.range.stringValue == range)
        precondition(table.selectedRow == 2 && pane.preview.rows.map { cellText($0[0]) } == ids)
        precondition(table.tableColumns.map(\.identifier) == columns && controls.search.stringValue == request.filter.text)
        precondition(bar.activity == nil && controls.button.isEnabled && controls.search.isEnabled && pane.gridEditing.ready)
      }
      var start: PreviewReadQueue.Completion?
      var actions = [String]()
      pane.sendTableRead = { frame, reply in
        let op = frame.str("op")
        actions.append(op)
        if op == "start" {
          precondition(frame.str("lease") == pane.lease && !pane.lease.isEmpty)
          start = reply
        } else {
          precondition(frame.str("job") == "filter-read")
          if op == "page" { reply(.success(["done": true])) }
          else { reply(.success(true)) }
        }
      }
      controls.search.stringValue = "Seattle"
      precondition(controls.search.sendAction(controls.search.action, to: controls.search.target))
      waitForLayout("filter sent") { start != nil } then: {
        precondition(pane.requestNumber == number + 1 && pane.canStop && pane.previewLoading)
        pane.stop()
        precondition(!pane.canStop && pane.gridEditing.borrowed != nil)
        start?(.success(["job": "filter-read", "lease": pane.lease]))
        start = nil
        precondition(actions == ["start", "cancel", "page", "release"])
        retained()
        precondition(pane.gridEditing.status.stringValue == L("query.stoppedPreview"))
        var reads = 0
        pane.sendTableRead = { frame, reply in
          if frame.str("op") == "start" { reads += 1 }
          sender(frame, reply)
        }
        let missing = "removed_demo_column"
        let filter = try! TableFilter.make(text: "", rules: [.init(missing, .equal, "x")],
          matchAny: false, columns: [missing], lite: true)
        pane.showSection("classic.table_data", refresh: true, tableFilter: filter)
        self.waitForLayout("failed replacement filter") { !pane.previewLoading } then: {
          retained()
          precondition(reads == 1 && pane.gridEditing.error && !pane.gridEditing.status.isHidden)
          precondition(pane.gridEditing.status.stringValue.contains(missing))
          pane.showSection("classic.table_data", refresh: true, tableSort: TableSort.none)
          self.waitForLayout("filter recovered") { !pane.previewLoading } then: {
            pane.sendTableRead = sender
            precondition(reads == 2 && !pane.gridEditing.error && bar.request?.filter == request.filter)
            precondition(bar.request?.offset == 0 && bar.request?.sort == TableSort.none)
            done()
          }
        }
      }
    }

    /// Execute through the same read-only helper used by the table toolbar.
    func checkTableFilters(
      _ w: MainWindow, _ workspace: Workspace, _ pane: QueryPane,
      _ folder: String, done: @escaping () -> Void
    ) {
      let bar = pane.tableBar
      let controls = bar.filtering
      let table = pane.preview.table
      let job = pane.job
      let total = workspace.tableNode.flatMap { workspace.counts.measurement($0)?.count }
      let original = pane.grid.selectedRowIndexes
      let header = pane.previewMenu(row: 1, column: 4)
      let oldOptions = header.items.first { $0.identifier?.rawValue == "tableFilter.byValue" }?
        .submenu
      let stale = oldOptions?.items.first { $0.identifier?.rawValue == "grid.eq" } as? CommandItem
      precondition(stale != nil)
      precondition(bar.request?.offset == 100 && bar.request?.navigation?.predicate != nil)
      // A keyset page does not prove the preceding rows still exist.
      precondition(total == .minimum(101))

      func search(_ text: String) {
        let previous = pane.requestNumber
        controls.search.stringValue = text
        precondition(pane.requestNumber == previous && controls.search.sendsWholeSearchString)
        precondition(controls.search.sendAction(controls.search.action, to: controls.search.target))
        precondition(pane.requestNumber == previous + 1)
      }

      func step(_ stage: Int, attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
          if attempt > 50 {
            print("Table filter timeout", stage, pane.detail.string.prefix(160))
            exit(190)
          }
          guard pane.previewActive, !pane.previewLoading, let request = bar.request else {
            step(stage, attempt: attempt + 1)
            return
          }
          precondition(pane.job == job && pane.grid.selectedRowIndexes == original)
          precondition(workspace.tableNode.flatMap { workspace.counts.measurement($0)?.count } == total)
          let rows = pane.preview.rows
          switch stage {
          case 0:
            precondition(!rows.contains { cellText($0[0]) == "11490" })
            self.checkFilterWidth(bar)
            search("11490")
          case 1:
            precondition(request.offset == 0 && rows.count == 1 && cellText(rows[0][0]) == "11490")
            precondition(
              !controls.matches.isHidden && controls.matches.title == L("tableFilter.matchOne"))
            let previous = pane.requestNumber
            stale?.invoke()
            precondition(pane.requestNumber == previous)
            precondition(controls.search.stringValue == "11490")
            precondition(controls.search.sendAction(controls.search.action, to: controls.search.target))
            precondition(pane.requestNumber == previous && bar.request == request)
            let menu = pane.previewMenu(row: 0, column: 0)
            let byValue = menu.items.first { $0.identifier?.rawValue == "tableFilter.byValue" }!.submenu!
            let equal = byValue.items.first { $0.identifier?.rawValue == "grid.eq" } as! CommandItem
            equal.invoke()
            return step(10)
          case 10:
            precondition(rows.count == 1 && request.filter.rules.first?.operand == .number(.integer(11490)))
            let previous = pane.requestNumber
            controls.button.performClick(nil)
            let editor = controls.popover!.contentViewController as! TableFilterEditor
            let line = editor.lines[0]
            precondition(line.rule == request.filter.rules.first)
            line.value.stringValue = "007"
            precondition(line.rule.operand == .text("007"))
            line.value.stringValue = "11490"
            editor.applyButton.performClick(nil)
            precondition(bar.request == request && pane.requestNumber == previous)
            controls.matches.performClick(nil)
            return step(2)
          case 2:
            precondition(request.filter.isEmpty && request.offset == 0 && rows.count == 100)
            let menu = pane.previewMenu(row: 1, column: 4)
            let options = menu.items.first { $0.identifier?.rawValue == "tableFilter.byValue" }?
              .submenu
            guard
              let eq = options?.items.first(where: { $0.identifier?.rawValue == "grid.eq" })
                as? CommandItem
            else { exit(191) }
            eq.invoke()
          case 3:
            precondition(request.filter.rules == [.init("status", .equal, "Refunded")])
            precondition(rows.count == 100 && rows.allSatisfy { cellText($0[4]) == "Refunded" })
            precondition(
              bar.more && controls.matches.title == L("tableFilter.minimum", ["n": "101"]))
            self.checkFilterWidth(bar)
            pane.sortTable(by: table.tableColumns[0], extending: false)
            return step(30)
          case 30:
            precondition(request.sort.position("id") == 0 && request.offset == 0)
            pane.showSection("classic.table_data", refresh: true, offset: 100)
            return step(4)
          case 4:
            precondition(request.offset == 100 && request.filter.rules.count == 1 && request.sort.position("id") == 0)
            precondition(rows.count == 100 && cellText(rows[0][0]) == "10642")
            let previous = pane.requestNumber
            controls.search.stringValue = "outer draft"
            controls.button.performClick(nil)
            guard let draft = controls.popover?.contentViewController as? TableFilterEditor,
              let cancel = draft.view.subviews.compactMap({ $0 as? NSButton })
                .first(where: { $0.title == L("ui.cancel") })
            else { preconditionFailure("Missing filter cancel button") }
            precondition(draft.text.stringValue == "outer draft")
            draft.text.stringValue = "Seattle"
            cancel.performClick(nil)
            precondition(controls.popover == nil && controls.search.stringValue == "outer draft")
            controls.search.stringValue = request.filter.text
            controls.button.performClick(nil)
            let rules = controls.popover!.contentViewController as! TableFilterEditor
            rules.addLine()
            rules.join.selectedSegment = 1
            rules.applyButton.performClick(nil)
            precondition(pane.requestNumber == previous && bar.request == request && !pane.previewLoading)
            self.checkFilterRecovery(pane, request) {
              bar.size.selectItem(at: 1)
              precondition(bar.size.sendAction(bar.size.action, to: bar.size.target))
              step(5)
            }
            return
          case 5:
            precondition(
              request.offset == 0 && request.limit == 250 && request.filter.rules.count == 1)
            precondition(rows.count == 250 && bar.more)
            search("No matches %_'!\\")
          case 6:
            precondition(rows.isEmpty && !bar.more && request.filter.rules.count == 1)
            precondition(controls.matches.title == L("tableFilter.matches", ["n": "0"]))
            NSApp.appearance = NSAppearance(named: .aqua)
            w.window?.appearance = NSApp.appearance
            controls.button.performClick(nil)
          case 7:
            guard let editor = controls.popover?.contentViewController as? TableFilterEditor else {
              print("Table filter popover did not open")
              exit(192)
            }
            precondition(editor.lines.count == 1 && editor.lines[0].column.stringValue == "status")
            editor.text.stringValue = "Seattle"
            editor.addLine()
            let id = editor.lines[1]
            id.column.stringValue = "id"
            id.comparison.selectItem(at: RowCondition.allCases.firstIndex(of: .atLeast)!)
            id.update()
            id.value.stringValue = "11286"
            editor.addLine()
            editor.lines[2].remove.performClick(nil)
            precondition(editor.lines.count == 2 && editor.join.isEnabled)
            editor.view.window?.makeFirstResponder(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.22))
            editor.view.layoutSubtreeIfNeeded()
            editor.view.window?.displayIfNeeded()
            self.snapshot(editor.view, "layout-table-conditions-1120-light", folder)
            editor.applyButton.performClick(nil)
          case 8:
            precondition(request.filter.rules.count == 2 && request.filter.text == "Seattle")
            precondition(request.offset == 0 && rows.count == 52 && !bar.more)
            precondition(
              rows.allSatisfy { cellText($0[2]) == "Seattle" && cellText($0[4]) == "Refunded" })
            precondition(controls.matches.title == L("tableFilter.matches", ["n": "52"]))
            precondition(bar.total.title == "—")
            let whole = L("tableFilter.whole", ["n": TableCount.minimum(101).compact])
            precondition(bar.total.accessibilityLabel()?.contains(whole) == true)
            table.selectRowIndexes([2], byExtendingSelection: false)
            self.captureLayout(w, "table-filtered", folder)
            pane.showResult(pane.set)
            precondition(pane.canUseGrid && pane.grid.selectedRowIndexes == original)
            pane.showSection("classic.table_data")
            precondition(
              pane.previewActive && bar.request == request && pane.preview.rows.count == 52)
            let keys = Shortcuts.shared, prior = self.menuTestWindow
            self.menuTestWindow = w
            let shortcut = Chord.function(16, .option)
            precondition(keys.change(Shortcuts.refreshView, shortcut) == nil)
            let button = bar.subviews.compactMap { $0 as? Button }.first { $0.symbol == "arrow.clockwise" }
            precondition(button?.toolTip?.hasSuffix(shortcut.label) == true && button?.iconSize == 14)
            precondition(controls.button.iconSize == 14 && controls.button.actionTint == Design.accent)
            precondition(controls.button.frame.size == NSSize(width: 28, height: 28))
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .option], timestamp: 0,
              windowNumber: w.window!.windowNumber, context: nil, characters: shortcut.key,
              charactersIgnoringModifiers: shortcut.key, isARepeat: false, keyCode: 106)!
            w.focus(.output)
            precondition(self.routeViewShortcut(event) && pane.previewLoading)
            precondition(keys.change(Shortcuts.refreshView, nil) == nil && button?.toolTip?.hasSuffix("⌘R") == true)
            self.menuTestWindow = prior
          case 9:
            precondition(
              rows.count == 52 && request.filter.rules.count == 2
                && request.filter.text == "Seattle")
            print(
              "QA: cross-page text, repeated search, per-value menu, stale action, cancel draft, page size, zero results, conditions, 52 matches, unfiltered count, cache and refresh OK"
            )
            self.checkTableSorting(w, pane, folder, done: done)
            return
          default: exit(193)
          }
          step(stage + 1)
        }
      }
      step(0)
    }
  }
#endif
