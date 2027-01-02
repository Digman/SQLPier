#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    // Runs only on the helper's ephemeral, tab-local demo database.
    func checkRows(_ window: MainWindow, _ folder: String, done: @escaping () -> Void) {
      guard let ws = window.active, let tab = ws.current, tab.profile.str("id") == "demo",
        tab.profile.lite, tab.tableName == "orders", tab.canUseGrid, tab.pk == [0],
        tab.baseTableMetadata, tab.typedPage, !tab.lease.isEmpty
      else { exit(179) }
      let lease = tab.lease
      var reloads = 0
      func checkReadback(_ action: String) {
        let delta = tab.grid.fullReloads - reloads
        print("QA result grid", action, "reloads", delta, "rows", tab.display.count)
        guard delta == 0, tab.grid.waitingRows == nil, tab.grid.numberOfRows == tab.display.count else {
          fputs("Result grid check failed: \(action), reloads \(delta)\n", stderr)
          exit(183)
        }
      }
      let sample = "Mira · O'Neil"
      let payload = "{\n  \"source\": \"desktop\",\n  \"verified\": true\n}"
      func confirm(_ accept: Bool, capture: String? = nil) {
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let panel = NSApp.modalWindow else { exit(180) }
          if let review = panel.delegate as? SQLReview {
            precondition(
              !review.sqlText.isEditable && review.sqlText.isSelectable
                && !review.sqlText.string.isEmpty)
            if let capture { self.snapshot(review.root, capture, folder) }
          }
          NSApp.stopModal(withCode: accept ? .OK : .cancel)
        }
      }
      func selectFirst() {
        tab.grid.selectRowIndexes([0], byExtendingSelection: false)
        tab.grid.cellColumns = [1]
      }
      func choose(_ sheet: RowEditor, _ i: Int) {
        sheet.rows.selectRowIndexes([i], byExtendingSelection: false)
        precondition(sheet.current == i)
      }
      func type(_ sheet: RowEditor, _ i: Int, _ value: String) {
        choose(sheet, i)
        sheet.text.string = value
        sheet.textDidChange(Notification(name: NSText.didChangeNotification, object: sheet.text))
        precondition(sheet.model.inputs[i].mode == .text)
      }
      func wait(_ phase: Int, _ attempt: Int = 0) {
        guard attempt < 85 else {
          print("QA: row phase timeout", phase, tab.failed, tab.running, tab.rows.count)
          exit(181)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
          func retry() { wait(phase, attempt + 1) }
          func ready() -> Bool {
            tab.rowSheet == nil && window.window?.attachedSheet == nil && tab.canUseGrid
              && tab.baseTableMetadata && tab.typedPage && tab.lease == lease
              && tab.rowChange == nil
          }
          switch phase {
          case 0:
            guard ready() else { return retry() }
            tab.grid.selectRowIndexes([0, 1], byExtendingSelection: false)
            tab.grid.cellColumns = IndexSet(integersIn: 1...3)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            tab.copyBlock(headers: true, to: board)
            precondition(
              board.string(forType: .string)?.hasPrefix("customer\tregion\tamount\n") == true)
            guard let (insert, n) = try? tab.insertClipboard(board) else { exit(184) }
            precondition(
              n == 2 && insert.contains("(`customer`, `region`, `amount`)")
                && !insert.contains("`id`"))
            print(
              "QA: rectangle with headers using private pasteboard retained rows, types and columns OK"
            )
            func rightClick(_ column: Int) {
              let cell = tab.grid.frameOfCell(atColumn: column, row: 1)
              let point = tab.grid.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
              let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: tab.grid.window!.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1)!
              precondition(tab.grid.menu(for: event) != nil)
            }
            rightClick(2)
            precondition(tab.grid.cellColumns == IndexSet(integersIn: 1...3))
            let menu = tab.rowMenu(1, 2)
            let operations = menu.items.compactMap { $0.identifier?.rawValue }
            precondition(
              operations.contains("grid.copyRows") && operations.contains("ui.copy_selection")
                && !operations.contains("grid.copyCell") && tab.grid.selectedRowIndexes == [0, 1])
            tab.copyGrid(.rows(false), row: 1, column: 2, to: board)
            guard let rows = try? GridTransfer.read(board, width: tab.cols.count) else { exit(184) }
            precondition(rows.names == tab.cols && rows.rows.count == 2)
            precondition(rows.rows == tab.selectedRows.map { $0.map(FieldValue.init) })
            precondition(tab.grid.cellColumns == IndexSet(integersIn: 1...3))
            tab.grid.clearBlock()
            rightClick(1)
            precondition(tab.grid.cellColumns.isEmpty && tab.grid.selectedRowIndexes == [0, 1])
            tab.copyBlock(headers: true, to: board)
            precondition(
              board.string(forType: .string)?.hasPrefix(tab.cols.joined(separator: "\t") + "\n")
                == true)
            print("QA: context menu preserves a block and whole-row multi-selection OK")
            tab.grid.cellColumns = IndexSet(integersIn: 2...4)
            tab.editRows(8, at: 2)
            wait(20)
            return
          case 20:
            guard let sheet = tab.rowSheet, sheet.panel.sheetParent != nil else { return retry() }
            precondition(sheet.model.batch && sheet.model.records.count == 2)
            choose(sheet, 0)
            precondition(!sheet.text.isEditable && !sheet.mode.isEnabled)
            type(sheet, 2, "Hong Kong")
            type(sheet, 4, "Reviewed")
            guard let change = try? sheet.model.plan() else { exit(217) }
            precondition(change.expected == 2 && change.sql.contains(" OR "))
            self.snapshot(sheet.root, "row-batch", folder)
            let old = tab.job
            confirm(false, capture: "row-sql-review")
            sheet.review()
            precondition(tab.job == old && !tab.running && sheet.panel.sheetParent != nil)
            confirm(true)
            sheet.review()
            wait(21)
            return
          case 21:
            guard ready() else { return retry() }
            precondition(
              tab.display.prefix(2).allSatisfy {
                cellText($0[2]) == "Hong Kong" && cellText($0[4]) == "Reviewed"
              })
            precondition(tab.message.contains(L("row.affected", ["n": "2"])))
            print(
              "QA: two columns on two rows, primary key lock, preview, cancel, apply and exact affected count OK"
            )
            tab.grid.deselectAll(nil)
            tab.grid.clearBlock()
            self.checkDataFiles(window, folder, tab: tab) {
              tab.editRows(1)
              wait(1)
            }
            return
          case 1:
            guard let sheet = tab.rowSheet, sheet.panel.sheetParent != nil else { return retry() }
            sheet.search.stringValue = "details"
            sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            precondition(sheet.visible == [5])
            sheet.search.stringValue = ""
            sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            type(sheet, 0, "50")
            sheet.step(1)
            precondition(sheet.current == 1)
            type(sheet, 1, sample)
            sheet.mode.selectItem(withTitle: "NULL")
            sheet.pickMode()
            sheet.mode.selectItem(withTitle: L("row.text"))
            sheet.pickMode()
            precondition(sheet.text.string == sample && sheet.model.inputs[1].text == sample)
            type(sheet, 2, "")
            type(sheet, 3, "12.5")
            choose(sheet, 4)
            sheet.mode.selectItem(withTitle: "NULL")
            sheet.pickMode()
            type(sheet, 5, payload)
            sheet.panel.appearance = NSAppearance(named: .aqua)
            self.snapshot(sheet.root, "row-editor", folder)
            sheet.panel.appearance = NSAppearance(named: .darkAqua)
            self.snapshot(sheet.root, "row-editor-dark", folder)
            let old = tab.job
            confirm(false, capture: "row-insert-review")
            sheet.review()
            precondition(tab.job == old && sheet.panel.sheetParent != nil && !tab.running)
            reloads = tab.grid.fullReloads
            confirm(true)
            sheet.review()
          case 2:
            guard ready() else { return retry() }
            checkReadback("insert")
            let row = tab.display[0]
            precondition(
              cellText(row[0]) == "50" && cellText(row[1]) == sample && cellText(row[2]) == ""
                && cellText(row[3]) == "12.5" && row[4] is NSNull && cellText(row[5]) == payload)
            precondition(tab.message.contains(L("row.reload")))
            precondition(tab.summary.stringValue.contains(L("row.reload")))
            tab.filter.stringValue = "Mira"
            tab.applyFilter()
            wait(22)
            return
          case 22:
            // A table tab can span multiple cached pages, even on the demo connection.
            guard ready(), tab.filterRead == nil else { return retry() }
            precondition(tab.display.first.map { cellText($0[1]) } == sample)
            selectFirst()
            tab.editRows(2)
            wait(3)
            return
          case 3:
            guard let sheet = tab.rowSheet, sheet.panel.sheetParent != nil else { return retry() }
            guard let sql = try? sheet.model.statement() else { exit(182) }
            precondition(!sql.contains("`id`") && sql.contains("O''Neil") && sql.contains("NULL"))
            sheet.cancel()
          case 4:
            guard ready() else { return retry() }
            tab.editRows(8)
          case 5:
            guard let sheet = tab.rowSheet, sheet.panel.sheetParent != nil else { return retry() }
            type(sheet, 2, "New York")
            type(sheet, 4, "Paid")
            let generation = tab.generation
            tab.generation += 1
            sheet.review()
            precondition(sheet.status.stringValue == L("row.stale") && !tab.running)
            tab.generation = generation
            confirm(true)
            sheet.review()
          case 6:
            guard ready() else { return retry() }
            precondition(
              tab.filter.stringValue == "Mira" && cellText(tab.display[0][2]) == "New York"
                && cellText(tab.display[0][4]) == "Paid" && tab.lease == lease)
            selectFirst()
            reloads = tab.grid.fullReloads
            confirm(true)
            tab.editRows(3)
          case 7:
            guard ready() else { return retry() }
            checkReadback("delete")
            precondition(
              tab.lease == lease && tab.message.contains(L("row.reload"))
                && !tab.rows.contains { cellText($0[0]) == "50" })
            print(
              "QA: same-session row review, cancel, draft copy, NULL, empty string, escaped text, stale result, guarded update, delete, filter and readback OK"
            )
            let oldJob = tab.job
            confirm(false)
            tab.runSQL(String(repeating: "\"", count: 6 << 20), origin: .editor)
            precondition(
              tab.job == oldJob && tab.canUseGrid && !tab.pendingStart && tab.tableResult)
            print(
              "QA: oversize serialized SQL rejected locally without losing the original page OK")
            // Inspect the window between sending confirmed SQL and receipt, before the
            // main queue can deliver a response. No old page can be made editable.
            precondition(tab.queryWasTable && tab.tableResult && !tab.job.isEmpty)
            tab.runSQL("SELECT ROW_NUMBER() OVER (ORDER BY id) AS id FROM orders LIMIT 101", origin: .editor)
            tab.jump(1)
            precondition(
              tab.pendingStart && !tab.queryWasTable && !tab.tableResult && tab.job.isEmpty
                && tab.pages == 0 && tab.rows.isEmpty && tab.display.isEmpty)
          case 8:
            guard !tab.running && !tab.pageLoading else { return retry() }
            precondition(
              tab.canUseGrid && !tab.tableResult && !tab.queryWasTable && tab.lease == lease)
            print("QA: confirmed SQL invalidates all old page handles before the start reply OK")
            // Simulate a delete/insert readback at the single-page boundary.
            // The second projection uses the real 101-row demo cache.
            tab.pageSize = 100
            let order = CacheOrder(column: 0, ascending: false)
            tab.cacheOrder = order
            precondition(tab.resultRows == 101 && tab.needsProjection)
            let pages = tab.pages
            func readback(_ count: Int) {
              tab.rowChange = tab.rowReadback(expected: 1, update: false, affected: 1)
              tab.cacheOrder = nil
              tab.pages = count == 100 ? 1 : pages
              tab.resultRows = count
              tab.rows = (1...100).map { [String($0)] }
              tab.finishRowChange([:])
            }
            readback(100)
            precondition(tab.cacheOrder == order && tab.sortDirection(for: 0) == false && tab.filterRead == nil)
            precondition(tab.display.map { cellText($0[0]) } == (1...100).reversed().map(String.init))
            readback(101)
          case 9:
            guard !tab.pageLoading else { return retry() }
            precondition(tab.cacheOrder == CacheOrder(column: 0, ascending: false) && tab.sortIndex == nil)
            precondition(tab.visiblePages == 2 && tab.display.map { cellText($0[0]) } == (2...101).reversed().map(String.init))
            print("QA delete and insert: 101 to 100 to 101 rows, descending order and header retained")
            let state = RowChange(
              target: tab.target, expected: 1, filter: "", sort: nil, ascending: true, affected: 1)
            tab.invalidatePreview()
            tab.rowChange = state
            tab.pageFailure(PierError("结果已过期，请重新执行"))
            tab.jump(1)
            precondition(
              tab.job.isEmpty && !tab.canUseGrid && tab.pages == 0 && tab.rowChange == nil
                && tab.message.contains(L("row.noReload")) && tab.message.contains(state.outcome)
                && !tab.message.contains(L("ui.result_expired_run_the_statement_again")))
            print(
              "QA: an expired refresh keeps the original receipt, cannot reopen old pages or retry the write"
            )
            done()
            return
          default: exit(183)
          }
          wait(phase + 1)
        }
      }
      wait(0)
    }
  }
#endif
