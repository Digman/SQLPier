#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// Use a real header tracking loop with events queued only in this hidden test process.
    func checkTableSorting(
      _ w: MainWindow, _ pane: QueryPane, _ folder: String, done: @escaping () -> Void
    ) {
      let table = pane.preview.table
      let bar = pane.tableBar
      let header = table.headerView as! GridHeader
      let job = pane.job
      let original = pane.grid.selectedRowIndexes
      let oldColumn = table.tableColumns[0]
      let width: CGFloat = 132
      oldColumn.width = width

      func event(_ type: NSEvent.EventType, _ i: Int, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        table.scrollColumnToVisible(i)
        table.layoutSubtreeIfNeeded()
        let rect = header.headerRect(ofColumn: i)
        let center = header.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        return NSEvent.mouseEvent(
          with: type, location: center,
          modifierFlags: modifiers,
          timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: header.window!.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
          pressure: type == .leftMouseUp ? 0 : 1)!
      }

      func click(_ i: Int, modifiers: NSEvent.ModifierFlags = []) {
        let number = pane.requestNumber
        let visible = bar.request
        let range = bar.range.stringValue
        let rows = table.numberOfRows
        let indicators = marks()
        let down = event(.leftMouseDown, i, modifiers: modifiers)
        NSApp.postEvent(event(.leftMouseUp, i, modifiers: modifiers), atStart: true)
        header.mouseDown(with: down)
        guard pane.requestNumber == number + 1 else {
          print("Header tracking failed", i, modifiers, pane.mode, number, pane.requestNumber)
          exit(198)
        }
        precondition(pane.previewLoading && pane.previewActive && pane.detailBox.isHidden)
        precondition(bar.request == visible && bar.range.stringValue == range)
        precondition(table.numberOfRows == rows && marks() == indicators)
        precondition(!pane.gridEditing.ready && bar.interactiveRequest == nil)
        pane.showSection("classic.table_data", refresh: true)
        precondition(pane.requestNumber == number + 1)
      }

      func action(_ index: Int, _ key: String) -> CommandItem {
        let menu = header.menu(for: event(.rightMouseDown, index))
        return menu!.items.first { $0.identifier?.rawValue == key } as! CommandItem
      }
      func marks() -> [String] {
        table.tableColumns.compactMap { ($0.headerCell as? ColumnTitle)?.sortMark }
      }
      let stale = action(0, "grid.descending")
      var firstCell: GridField?
      func step(_ stage: Int, _ attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
          guard attempt < 60 else {
            print("Sort timeout", stage, pane.detail.string.prefix(180))
            exit(199)
          }
          guard pane.previewActive, !pane.previewLoading, let request = bar.request else {
            return step(stage, attempt + 1)
          }
          precondition(pane.job == job && pane.grid.selectedRowIndexes == original)
          let rows = pane.preview.rows
          let sort = request.sort
          func id(_ row: Int) -> String { cellText(rows[row][0]) }
          print("Sort stage", stage, request.offset, sort.clause, rows.count, marks())
          fflush(stdout)
          precondition(table.tableColumns[0] === oldColumn && oldColumn.width == width)
          precondition(bar.activity == nil)
          if !rows.isEmpty {
            let firstRow = table.convert(table.rect(ofRow: 0), to: header)
            precondition(!header.bounds.intersects(firstRow))
          }
          switch stage {
          case -1:
            precondition(rows.count == 52 && sort == .none)
            precondition(pane.profile.str("id") == "demo")
            table.selectRowIndexes([2], byExtendingSelection: false)
            let range = bar.range.stringValue
            let previous = id(2)
            // Hold the demo read behind the existing queue, then simulate a removed column.
            pane.workspace!.previewReads.enqueue(current: { true }, receive: { _ in }) { release in
              let missing = TableSort.none.selecting(
                0, from: ["removed_demo_column"], extending: false)
              pane.showSection("classic.table_data", refresh: true, tableSort: missing)
              precondition(bar.activity == nil && pane.previewActive && pane.previewLoading)
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                precondition(bar.activity != nil && bar.request == request)
                precondition(pane.gridEditing.status.stringValue == L("browse.refreshing"))
                precondition(table.selectedRow == 2 && !pane.gridEditing.addRow.isEnabled)
                precondition(bar.range.stringValue == range)
                let board = NSPasteboard.withUniqueName()
                pane.preview.copy(.cell, row: 2, column: 0, to: board)
                precondition(board.string(forType: .string) == previous)
                board.releaseGlobally()
                release(.success([:] as Object))
                step(0)
              }
            }
            return
          case 0:
            precondition(pane.gridEditing.error && pane.gridEditing.ready)
            precondition(table.selectedRow == 2 && rows.count == 52 && sort == .none)
            precondition(request.filter.rules.count == 2 && bar.size.isEnabled)
            click(0)
          case 1:
            precondition(request.offset == 0 && request.filter.rules.count == 2 && id(0) == "11286")
            precondition(marks() == ["↑1"])
            let before = pane.requestNumber
            stale.invoke()
            let detached = NSTableColumn(identifier: oldColumn.identifier)
            pane.sortTable(by: detached, extending: false)
            precondition(pane.requestNumber == before)
            click(0)
          case 2:
            precondition(rows.count == 52 && id(0) == "11490" && marks() == ["↓1"])
            bar.filtering.matches.performClick(nil)
          case 3:
            precondition(request.filter.isEmpty && request.limit == 250 && request.offset == 0)
            precondition(rows.count == 250 && id(0) == "11490" && id(249) == "11241")
            table.layoutSubtreeIfNeeded()
            firstCell = table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? GridField
            precondition(firstCell?.stringValue == id(0))
            pane.showSection("classic.table_data", refresh: true, offset: 250)
          case 4:
            precondition(request.offset == 250 && id(0) == "11240" && marks() == ["↓1"])
            precondition(table.view(atColumn: 0, row: 0, makeIfNecessary: false) === firstCell)
            precondition(firstCell?.stringValue == id(0))
            click(4)
          case 5:
            precondition(
              request.offset == 0 && sort.position("status") == 0 && sort.terms.count == 1)
            precondition(action(0, "tableSort.addDescending").isEnabled)
            let column = table.tableColumns[4]
            let single = pane.tableSortMenu(for: column)!.items.compactMap { $0.identifier?.rawValue }
            precondition(single.contains("tableSort.clear") && !single.contains("tableSort.remove"))
            precondition(single.contains("browse.hideColumn"))
            let cell = pane.tableSortMenu(for: column, onHeader: false)!
            precondition(!cell.items.contains { $0.identifier?.rawValue == "browse.hideColumn" })
            click(0, modifiers: .command)
          case 6:
            precondition(sort.position("status") == 0 && sort.position("id") == 1)
            precondition(id(0) == "10243" && id(1) == "10244" && marks() == ["↑2", "↑1"])
            action(0, "grid.descending").invoke()
          case 7:
            precondition(marks() == ["↓2", "↑1"] && id(0) == "11488" && id(1) == "11487")
            precondition(rows.allSatisfy { cellText($0[4]) == "Paid" })
            precondition(action(0, "grid.descending").state == .on)
            let menu = pane.previewMenu(row: 2, column: 0)
            precondition(
              menu.items.first { $0.identifier?.rawValue == "tableSort.title" }?.submenu != nil)
            self.captureLayout(w, "table-sort", folder)
            let prior = self.menuTestWindow, originalSender = pane.sendSubmission
            self.menuTestWindow = w
            pane.sendSubmission = { _, _ in preconditionFailure("刷新不应提交编辑器 SQL") }
            let tree = pane.workspace!.refreshID, number = pane.requestNumber
            w.focus(.output)
            let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
              windowNumber: w.window!.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
              isARepeat: false, keyCode: 15)!
            precondition(self.routeViewShortcut(key) && pane.requestNumber == number + 1 && pane.previewLoading)
            precondition(self.routeViewShortcut(key) && pane.requestNumber == number + 1 && pane.workspace!.refreshID == tree)
            pane.sendSubmission = originalSender
            self.menuTestWindow = prior
          case 8:
            precondition(marks() == ["↓2", "↑1"] && id(0) == "11488")
            click(0)
          case 9:
            precondition(sort.position("status") == 0 && sort.terms.count == 1)
            action(0, "tableSort.addDescending").invoke()
          case 10:
            precondition(id(0) == "11488" && marks() == ["↓2", "↑1"])
            table.tableColumns[2].width = 1280
            table.scrollColumnToVisible(4)
            table.fieldColumn = 4
            precondition(pane.preview.boxView.contentView.bounds.minX > 0)
            action(4, "tableSort.remove").invoke()
          case 11:
            precondition(id(0) == "11490" && marks() == ["↓1"])
            precondition(table.tableColumns[2].width == 1280)
            precondition(table.fieldColumn == 4 && pane.preview.boxView.contentView.bounds.minX > 0)
            table.fieldColumn = 0
            bar.filtering.search.stringValue = "absent row"
            precondition(
              bar.filtering.search.sendAction(
                bar.filtering.search.action, to: bar.filtering.search.target))
          case 12:
            precondition(rows.isEmpty && marks() == ["↓1"])
            precondition(table.fieldColumn > 0)
            action(0, "tableSort.clear").invoke()
          case 13:
            precondition(rows.isEmpty && marks().isEmpty && !request.filter.isEmpty)
            click(1)
          case 14:
            precondition(rows.isEmpty && marks() == ["↑1"] && sort.position("customer") == 0)
            click(0, modifiers: .shift)
          case 15:
            precondition(rows.isEmpty && marks() == ["↑2", "↑1"] && sort.position("id") == 1)
            print(
              "QA: header clicks, Command-click, Shift-click, menu, stale target, filter, refresh, page boundary, empty result and query isolation OK"
            )
            done()
            return
          default: exit(200)
          }
          step(stage + 1)
        }
      }
      step(-1)
    }
  }
#endif
