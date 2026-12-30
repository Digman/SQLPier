#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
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
            controls.matches.performClick(nil)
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
            pane.showSection("classic.table_data", refresh: true, offset: 100)
          case 4:
            precondition(request.offset == 100 && request.filter.rules.count == 1)
            precondition(rows.count == 100 && cellText(rows[0][0]) == "10642")
            let previous = pane.requestNumber
            controls.button.performClick(nil)
            guard let draft = controls.popover?.contentViewController as? TableFilterEditor,
              let cancel = draft.view.subviews.compactMap({ $0 as? NSButton })
                .first(where: { $0.title == L("ui.cancel") })
            else { preconditionFailure("Missing filter cancel button") }
            draft.text.stringValue = "Seattle"
            cancel.performClick(nil)
            precondition(controls.popover == nil && controls.search.stringValue == request.filter.text)
            precondition(pane.requestNumber == previous && bar.request == request && !pane.previewLoading)
            bar.size.selectItem(at: 1)
            precondition(bar.size.sendAction(bar.size.action, to: bar.size.target))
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
