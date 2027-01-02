#if SQLPIER_UI_TESTS
  import AppKit
  import SQLite3

  extension App {
    private func checkEditStrip(_ strip: GridEditing) {
      strip.layoutSubtreeIfNeeded()
      let text = strip.status
      precondition(!strip.isHidden && text.frame.height == ceil(text.intrinsicContentSize.height))
      for button in [strip.editCell, strip.addRow, strip.duplicate, strip.delete] {
        precondition(button.style == .icon && button.iconSize == 14)
        precondition(button.frame.size == NSSize(width: 28, height: 28))
      }
      for button in [
        strip.editCell, strip.addRow, strip.duplicate, strip.delete, strip.sql,
        strip.revert, strip.save,
      ] where !button.isHidden {
        precondition(abs(text.frame.midY - button.frame.midY) <= 0.5)
        precondition(!text.frame.intersects(button.frame))
      }
    }

    func checkReceiptLayout(_ pane: QueryPane) {
      let editing = pane.gridEditing
      let originalWidth = pane.bottom.frame.width
      for width: CGFloat in [440, 460, 512, 720, originalWidth] {
        pane.bottom.setFrameSize(.init(width: width, height: pane.bottom.frame.height))
        pane.layoutRegions()
        editing.layoutSubtreeIfNeeded()
        precondition(editing.sql.isHidden && editing.delete.isHidden && editing.save.isHidden)
        precondition(editing.status.frame.width >= width - 216 && !pane.checkStatus.isHidden)
        precondition(editing.frame.maxX < pane.checkStatus.frame.minX)
        precondition(editing.status.toolTip == L("query.receiptMissing"))
      }
    }

    func checkMissingPreflight(_ pane: QueryPane) {
      let editing = pane.gridEditing
      let previous = pane.sendSubmission
      defer { pane.sendSubmission = previous }
      var calls = [String]()
      pane.sendSubmission = { request, reply in
        precondition(!request.flag("confirmed"))
        calls.append(request.str("op"))
        if calls.count < 3 { reply(.failure(PierError("offline"))) }
        else if request.str("op") == "receipt" {
          reply(.success(["job": UUID().uuidString, "lease": request.str("lease")]))
        } else {
          reply(.success(["done": true, "sets": 1, "error": NSNull()] as Object))
        }
      }
      editing.begin(1, 1)
      guard let input = editing.editor?.currentEditor() as? NSTextView else { exit(240) }
      input.selectAll(nil)
      input.insertText("Preview", replacementRange: input.selectedRange())
      editing.commit()
      precondition(editing.uncertain && editing.hasEdits)
      checkReceiptLayout(pane)
      pane.checkExecutionStatus()
      precondition(calls == ["start", "receipt", "receipt", "page"] && !editing.uncertain)
      precondition(editing.hasEdits && !editing.save.isHidden && editing.save.isEnabled)
      editing.discard()
    }

    func checkDemoEdit(_ tab: QueryPane, done: @escaping () -> Void) {
      precondition(Self.layoutReview && tab.profile.str("id") == "demo")
      precondition(tab.tableSnapshot?.request.shape.table == "customers")
      let grid = tab.gridEditing
      let lease = tab.lease
      precondition(!lease.isEmpty)
      grid.setColumn(1)
      grid.update()
      precondition(grid.editCell.isEnabled)
      checkEditStrip(grid)
      grid.editCell.performClick(nil)
      guard let input = grid.editor?.currentEditor() as? NSTextView else { exit(240) }
      input.selectAll(nil)
      input.insertText("Mira QA", replacementRange: input.selectedRange())
      precondition(grid.hasEdits)
      let save = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: tab.window!.windowNumber,
        context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false,
        keyCode: 1)!
      precondition(grid.key(save))
      waitForLayout("demo edited") {
        tab.previewActive && !grid.pending && !grid.waitingFields && grid.borrowed == nil
      } then: {
        precondition(cellText(tab.preview.rows[1][1]) == "Mira QA")
        tab.showSection("classic.table_data", refresh: true)
        self.waitForLayout("demo refreshed") {
          tab.previewActive && !tab.previewLoading && !grid.waitingFields && grid.borrowed == nil
        } then: {
          precondition(cellText(tab.preview.rows[1][1]) == "Mira QA" && tab.lease == lease)
          print("QA: pencil, Command-S handler, demo session and manual refresh OK")
          done()
        }
      }
    }

    static var gridFixture: URL? {
      let env = ProcessInfo.processInfo.environment
      guard layoutReview, env["SQLPIER_GRID_REVIEW"] == "1", let home = env["SQLPIER_HOME"],
        let file = env["SQLPIER_GRID_FIXTURE"]
      else { return nil }
      let url = URL(fileURLWithPath: file)
      precondition(url.deletingLastPathComponent().path == home && url.pathExtension == "sqlite")
      precondition(UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil)
      return url
    }

    func checkGridEdits(
      _ w: MainWindow, _ pane: QueryPane, _ folder: String, done: @escaping () -> Void
    ) {
      guard let fixture = Self.gridFixture, let ws = w.active, let window = w.window,
        fixture.resolvingSymlinksInPath()
          == URL(fileURLWithPath: pane.profile.str("sqlite")).resolvingSymlinksInPath(),
        !pane.profile.flag("readonly"), pane.profile.lite
      else { exit(230) }
      let job = pane.job
      let editing = pane.gridEditing
      let table = pane.preview.table
      let lease = pane.lease
      var writes = 0
      var baseline = 0, treeLoads = 0
      var widths = [CGFloat]()
      var neighbor: NSView?
      let send = pane.sendTableRead
      var reads = 0, origin: CGFloat = 0, beforeRead = 0
      var samples = [(GridField, Int)]()
      func flushGrid() {
        window.displayIfNeeded()
        CATransaction.flush()
      }
      func paintedRows() -> Int { samples.filter { $0.0.paintCount > $0.1 }.count }
      func observeWrite() {
        flushGrid()
        origin = table.visibleRect.minY
        let count = table.numberOfRows
        let cells = (0..<23).compactMap { row -> GridField? in
          guard table.rect(ofRow: row).intersects(table.visibleRect) else { return nil }
          return table.view(atColumn: 1, row: row, makeIfNecessary: false) as? GridField
        }
        samples = cells.map { ($0, $0.paintCount) }
        for cell in cells { cell.needsDisplay = true }
        flushGrid()
        print("QA grid paint control", paintedRows(), "/", samples.count, "marker", pane.marks.lastMarker)
        guard !cells.isEmpty, paintedRows() == cells.count else {
          fputs("Grid paint control: \(paintedRows()) of \(cells.count)\n", stderr)
          exit(232)
        }
        samples = cells.map { ($0, $0.paintCount) }
        reads = 0
        pane.sendTableRead = { frame, reply in
          if frame.str("op") == "start" {
            reads += 1
            flushGrid()
            guard frame.str("sql").hasSuffix("OFFSET 200"), table.waitingRows == count,
              table.numberOfRows == count, table.visibleRect.minY == origin,
              !table.acceptsGridInput && pane.tableSnapshot == nil && GridSource(pane) == nil
            else {
              fputs("Grid waiting: \(count) to \(table.numberOfRows) rows, y \(origin) to \(table.visibleRect.minY)\n", stderr)
              exit(232)
            }
            beforeRead = paintedRows()
            samples = cells.map { ($0, $0.paintCount) }
          }
          send(frame, reply)
        }
      }
      func checkWrite(_ action: String, _ rows: Int) {
        pane.sendTableRead = send
        flushGrid()
        let retained = table.view(atColumn: 1, row: 23, makeIfNecessary: false) === neighbor
        let delta = table.fullReloads - baseline, tree = ws.tree.fullReloads - treeLoads
        print("QA grid", action, "rows", table.numberOfRows, "grid/tree reloads", delta, tree,
          "neighbor", retained, "selected", table.selectedRow, "page reads", reads,
          "unchanged rows painted", beforeRead, paintedRows(), "/", samples.count,
          "scroll delta", table.visibleRect.minY - origin, "marker", pane.marks.lastMarker)
        guard reads == 1, pane.marks.lastMarker == String(rows + 200),
          beforeRead < samples.count, paintedRows() < samples.count,
          action == "delete" || table.visibleRect.minY == origin,
          delta == 0, tree == 0, table.waitingRows == nil, table.numberOfRows == rows,
          pane.tableBar.request?.offset == 200, table.tableColumns.map(\.width) == widths,
          table.selectedRow == rows - 1, retained else {
          fputs("Grid check failed: \(action), grid/tree \(delta)/\(tree), neighbor \(retained), marker \(pane.marks.lastMarker)\n", stderr)
          exit(232)
        }
      }
      var largeJob = ""
      let board = NSPasteboard.withUniqueName()
      let raw = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SQLPIER_TRANSFER_FIXTURE"]!)
        .appendingPathComponent("large-record.bin")
      precondition(raw.deletingLastPathComponent().deletingLastPathComponent().path == fixture.deletingLastPathComponent().path)
      var drop = false
      var dropCheck = false
      var skipWritePage = false
      var losePage = false
      var receiptLost = false
      var uploadPreflight = ""
      pane.sendSubmission = { request, receive in
        if request.str("op") == "start" {
          precondition(request.str("session") == pane.session && request.str("lease") == lease)
          if !request.flag("confirmed"), dropCheck {
            dropCheck = false
            receiptLost = true
            RPC.send(request) { _ in
              receive(.failure(PierError("dropped metadata acknowledgement")))
            }
            return
          }
          if request.flag("confirmed") {
            writes += 1
            if skipWritePage {
              skipWritePage = false
              losePage = true
            }
            if drop {
              drop = false
              receiptLost = true
              RPC.send(request) { _ in receive(.failure(PierError("dropped"))) }
              return
            }
          }
        }
        if request.str("op") == "page" {
          precondition(request.num("waitMs") == 350 && request["observed"] is Int)
          if request.num("page") == 0 { precondition(request.num("observed") == 0) }
        }
        if request.str("op") == "page", losePage {
          losePage = false
          receive(.failure(PierError("unavailable write status")))
          return
        }
        if request.str("op") == "receipt", receiptLost {
          receiptLost = false
          receive(.failure(PierError("dropped receipt")))
          return
        }
        RPC.send(request, receive)
      }
      func select(_ name: String) {
        guard let db = ws.selectedDB ?? ws.server?.children.first,
          let group = db.children.first(where: { $0.children.contains { $0.title == name } }),
          let object = group.children.first(where: { $0.title == name })
        else { exit(231) }
        ws.tree.expandItem(group)
        let index = ws.tree.row(forItem: object)
        precondition(index >= 0)
        ws.tree.selectRowIndexes([index], byExtendingSelection: false)
        ws.activateObject(at: index)
      }
      func type(_ text: String, in grid: GridEditing) {
        guard let editor = grid.editor?.currentEditor() as? NSTextView else {
          print("Grid: missing field", grid.status.stringValue)
          exit(232)
        }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        precondition(editor.string == text)
      }
      // Exercise tracking on this test window only, without system input events.
      func doubleClick(_ table: NSTableView, _ row: Int, _ column: Int) {
        if row >= 0 { table.scrollRowToVisible(row) }
        table.scrollColumnToVisible(column)
        table.layoutSubtreeIfNeeded()
        let y =
          row >= 0
          ? table.rect(ofRow: row).midY
          : table.visibleRect.maxY - table.rowHeight / 2
        let location = table.convert(NSPoint(x: table.rect(ofColumn: column).midX, y: y), to: nil)
        let event = NSEvent.mouseEvent(
          with: .leftMouseDown, location: location, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 2, pressure: 1)!
        let point = table.convert(event.locationInWindow, from: nil)
        precondition(table.row(at: point) == row && table.column(at: point) == column)
        table.mouseDown(with: event)
      }
      func clickBelowData(_ grid: NSTableView) {
        grid.enclosingScrollView?.layoutSubtreeIfNeeded()
        let end = grid.numberOfRows == 0 ? 0 : grid.rect(ofRow: grid.numberOfRows - 1).maxY
        let point = NSPoint(x: grid.visibleRect.midX, y: end + grid.rowHeight / 2)
        precondition(grid.belowLastRow(point) && grid.row(at: point) == -1)
        self.clickTable(grid, at: point)
      }
      func checkBlankClickModifiers() {
        let point = NSPoint(x: table.visibleRect.midX, y: table.visibleRect.maxY - table.rowHeight)
        precondition(table.belowLastRow(point))
        let origin = table.convert(point, to: nil)
        for flags: NSEvent.ModifierFlags in [.shift, .option, .control, .command, []] {
          let event = NSEvent.mouseEvent(
            with: flags.isEmpty ? .rightMouseDown : .leftMouseDown, location: origin, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
          precondition(!editing.handleMouseDown(event, in: table, row: -1, column: 0))
        }
        precondition(editing.editor != nil && !editing.saving)
      }
      func checkDeleteSave(inFlight: Bool) {
        let prior = menuTestWindow
        menuTestWindow = w
        defer { menuTestWindow = prior }
        let keys = Shortcuts.shared, id = "ui.save_sql_2"
        precondition(!editing.hasEdits && editing.saving == inFlight)
        precondition(pane.canSwitchOutput == !inFlight)
        precondition(keys.isAvailable(id) == !inFlight)
        precondition(keys.command(id) == L(inFlight ? "gridEdit.saveRow" : id))
        let save = w.toolbar(w.nativeBar, itemForItemIdentifier: .init("ui.save_sql"),
          willBeInsertedIntoToolbar: true)!
        precondition(save.isEnabled == !inFlight && (save.view as? ToolButton)?.isEnabled == !inFlight)
        let title = L(inFlight ? "gridEdit.saveRow" : "ui.save_sql")
        precondition(save.view?.accessibilityLabel() == title)
        let more = w.actionsMenu().item(withTitle: title) as? CommandItem
        precondition(more?.available?() == !inFlight)
      }
      func blockedRefresh() {
        let previous = menuTestWindow, number = pane.requestNumber, count = writes, activeJob = pane.job
        menuTestWindow = w
        defer { menuTestWindow = previous }
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
          isARepeat: false, keyCode: 15)!
        precondition(!pane.canRefreshView && routeViewShortcut(event))
        precondition(!Shortcuts.shared.isAvailable("nav.output.9") && !pane.canSwitchOutput)
        Shortcuts.shared.invoke("nav.output.9")
        precondition(pane.requestNumber == number && editing.pending)
        precondition(writes == count && pane.job == activeJob)
      }
      func command(_ selector: Selector) {
        guard let input = editing.editor, let field = input.currentEditor() as? NSTextView
        else { exit(233) }
        precondition(editing.control(input, textView: field, doCommandBy: selector))
      }
      func wait(_ n: Int, _ attempt: Int = 0) {
        guard attempt < 100 else {
          print(
            "Grid timeout", n, editing.message, pane.summary.stringValue, pane.mode,
            pane.preview.rows.count)
          exit(234)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
          func retry() { wait(n, attempt + 1) }
          if attempt == 0 {
            print("Grid step", n, "writes", writes, editing.message)
            fflush(stdout)
          }
          if pane.running || (pane.previewLoading && n != 39) || editing.waitingFields || editing.borrowed != nil
          {
            return retry()
          }
          let rows = pane.preview.rows
          func value(_ row: Int, _ col: Int) -> String { cellText(rows[row][col]) }
          switch n {
          case -2:
            guard pane.previewActive && rows.count == 100 else { return retry() }
            pane.sortTable(by: table.tableColumns[3], extending: false)
          case -1:
            guard pane.previewActive else { return retry() }
            pane.sortTable(by: table.tableColumns[0], extending: true)
          case 0:
            guard pane.previewActive, rows.count == 100, GridSource(pane) != nil else {
              return retry()
            }
            precondition(pane.tableBar.request?.sort.terms.count == 2)
            precondition(!editing.isHidden && editing.addRow.isEnabled)
            precondition(table.numberOfRows == rows.count && rows[0][5] is BinaryCell)
            precondition(GridSource(pane)?.keys == [0])
            precondition(w.rowCount.stringValue == L("gridEdit.editable"))
            table.selectRowIndexes([0], byExtendingSelection: false)
            self.checkEditStrip(editing)
            let original = editing.frame
            for width: CGFloat in [474, 475, 320, original.width] {
              editing.setFrameSize(NSSize(width: width, height: original.height))
              editing.layoutSubtreeIfNeeded()
              self.checkEditStrip(editing)
              for button in [editing.save, editing.revert] {
                precondition(button.title.isEmpty == (width < 475))
                precondition(button.style == (width < 475 ? .icon : .action))
                precondition(button.iconSize == (width < 475 ? 14 : 12))
                precondition(button.frame.size == (width < 475 ? NSSize(width: 28, height: 28) : NSSize(width: 76, height: 27)))
              }
              precondition(editing.save.contentTintColor == Design.positive)
              precondition(editing.delete.frame.maxX < editing.revert.frame.minX)
            }
            precondition(editing.editCell.toolTip?.contains("F2") == true)
            precondition(editing.save.toolTip?.contains("⌘S") == true)
            precondition(table.window?.makeFirstResponder(table) == true)
            let editKey = Chord.function(2).key
            let f2 = NSEvent.keyEvent(
              with: .keyDown, location: .zero, modifierFlags: [.function], timestamp: 0,
              windowNumber: table.window!.windowNumber, context: nil, characters: editKey,
              charactersIgnoringModifiers: editKey, isARepeat: false, keyCode: 120)!
            precondition(!Shortcuts.shared.handleAlternate(f2, workspace: pane.workspace))
            table.fieldColumn = editing.visualColumn(1)
            precondition(editing.column == 1 && editing.move(to: 0, column: 1))
            table.keyDown(with: f2)
            precondition(editing.editor?.currentEditor()?.string == "Customer 001")
            command(#selector(NSResponder.cancelOperation(_:)))
            precondition(!editing.pending && writes == 0)
            let appearance = editing.appearance
            for (mode, style) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
              editing.appearance = NSAppearance(named: style)
              editing.effectiveAppearance.performAsCurrentDrawingAppearance {
                self.snapshot(editing, "grid-actions-" + mode, folder)
              }
            }
            editing.appearance = appearance
            table.selectAll(nil)
            precondition(table.selectedRowIndexes == IndexSet(rows.indices))
            table.deselectAll(nil)
            editing.insert()
            precondition(table.numberOfRows == rows.count + 1)
            command(#selector(NSResponder.cancelOperation(_:)))
            precondition(table.numberOfRows == rows.count)
            precondition(!editing.pending && editing.move(to: 0, column: 1) && writes == 0)
            doubleClick(table, 0, 1)
            precondition(editing.editor?.currentEditor()?.string == "Customer 001")
            command(#selector(NSResponder.cancelOperation(_:)))
            precondition(!editing.pending)
            print("QA: local double-click dispatch and Escape OK")
            pane.findInPreview()
            pane.previewFind.search.stringValue = value(0, 1)
            pane.previewFind.update()
            precondition(table.selectedRow == 0)
            let menu = pane.previewMenu(row: 0, column: 1)
            guard
              let edit = menu.items.first(where: { $0.identifier?.rawValue == "ui.edit_cell" })
                as? CommandItem
            else { exit(235) }
            edit.invoke()
            type("Marina 港", in: editing)
            command(#selector(NSResponder.insertTab(_:)))
            precondition(editing.editingColumn == 2 && writes == 0)
            type("Ignored", in: editing)
            command(#selector(NSResponder.cancelOperation(_:)))
            precondition(editing.hasEdits && editing.draft?.model.inputs[2].mode == .omit)
            let save = w.toolbar(w.nativeBar, itemForItemIdentifier: .init("ui.save_sql"),
              willBeInsertedIntoToolbar: true)!
            let rowHint = Shortcuts.shared.help(["ui.save_sql_2"], title: L("gridEdit.saveRow"))
            precondition(save.toolTip == rowHint && save.view?.accessibilityHelp() == rowHint)
            precondition(save.view?.accessibilityLabel() == L("gridEdit.saveRow") && writes == 0)
            precondition(w.actionsMenu().item(withTitle: L("gridEdit.saveRow"))?.toolTip == rowHint)
            editing.preset(0, 2, .null)
            editing.begin(0, 3)
            type("42", in: editing)
            precondition(
              editing.save.isEnabled && writes == 0 && !pane.tableBar.filtering.search.isEnabled)
            let beforeSort = pane.requestNumber
            let target = table.tableColumns[1]
            pane.sortTable(by: target, extending: false)
            precondition(pane.requestNumber == beforeSort && pane.tableSortMenu(for: target) == nil)
            precondition(
              editing.editor?.currentEditor()?.string == "42" && editing.hasEdits && writes == 0)
            precondition(editing.editor?.focusRingType == NSFocusRingType.none)
            precondition((editing.editor?.superview as? InlineFieldCell)?.editing == true)
            precondition(editing.editor?.currentEditor()?.drawsBackground == false)
            self.captureLayout(w, "edit", folder, all: false, finding: true)
            self.captureLayout(w, "edit", folder, all: false, dark: true, finding: true)
            precondition(!editing.move(to: 1, column: 2))
            editing.commit()
          case 1:
            guard !editing.pending, rows.count == 100 else { return retry() }
            // The edited amount moved id 1 past id 2, 3 and 4. The intended
            // destination (id 2) is now at row 0, not its previous offset of 1.
            precondition(value(3, 0) == "1" && value(3, 1) == "Marina 港" && rows[3][2] is NSNull)
            precondition(value(3, 3) == "42" && value(3, 6) == "84" && writes == 1)
            precondition(!pane.previewFind.search.stringValue.isEmpty)
            precondition(table.selectedRow == 0 && value(table.selectedRow, 0) == "2")
            pane.previewFind.isHidden = true
            pane.layoutRegions()
            precondition(
              pane.job == job && cellText(pane.rows[0][0]) == "42" && pane.lease == lease)
            precondition(pane.tableBar.request?.sort.terms.count == 2)
            print("QA: sort resisted draft change and survived commit, preserving destination key")
            pane.showSection("classic.table_data", refresh: true, tableSort: TableSort.none)
            return wait(51)
          case 51:
            guard pane.previewActive && rows.count == 100 else { return retry() }
            precondition(pane.tableBar.request?.sort == TableSort.none)
            editing.begin(1, 3)
            type("-1", in: editing)
            editing.save.performClick(nil)
            return wait(2)
          case 2:
            guard !editing.saving else { return retry() }
            precondition(editing.hasEdits && editing.error && value(1, 3) == "20")
            precondition(editing.draft?.model.inputs[3].text == "-1" && writes == 2)
            let sibling = QueryPane(ws, "Draft", sql: "")
            sibling.gridEditing.draft = editing.draft
            let both = CloseRequest(w, [ws], only: [pane, sibling])
            precondition(both.review?.message.contains(L("close.rows", ["count": "2"])) == true)
            self.respondToAlert(false)
            precondition(!both.confirm() && sibling.gridEditing.hasEdits && editing.hasEdits)
            self.checkCloseDrift(whileConfirming: {
              editing.draft?.model.stage(.init(mode: .text, text: "-2"), at: 3)
            }) { w.disconnect() }
            precondition(w.active === ws && editing.draft?.model.inputs[3].text == "-2" && writes == 2)
            precondition(!editing.move(to: 5, column: 1) && editing.operation == nil && writes == 2)
            pane.showResult(0)
            precondition(pane.previewActive)
            editing.revert.performClick(nil)
            precondition(!editing.pending)
            editing.begin(0, 6)
            precondition(editing.editor == nil && !editing.pending)
            editing.begin(0, 4)
            guard let viewer = pane.fieldSheet else { exit(236) }
            viewer.replace(.text("{\"active\":false}"))
            self.respondToAlert(false)
            precondition(!w.canClose([ws]) && viewer.panel.presented && viewer.dirty && writes == 2)
            guard let original = editing.draft else { exit(236) }
            editing.draft = .init(source: original.source, row: original.row, model: original.model)
            viewer.preview()
            precondition(viewer.panel.presented && editing.draft?.model.inputs == original.model.inputs)
            editing.draft = original
            viewer.preview()
          case 3:
            guard pane.fieldSheet == nil && window.attachedSheet == nil else { return retry() }
            precondition(editing.hasEdits && writes == 2)
            drop = true
            editing.commit()
          case 4:
            guard editing.uncertain else { return retry() }
            precondition(writes == 3 && pane.missingReceipt && !editing.save.isEnabled)
            self.checkReceiptLayout(pane)
            let request = CloseRequest(w, [ws])
            precondition(request.review?.message.contains(L("close.receiptMissing")) == true)
            self.respondToAlert(false)
            precondition(!request.confirm() && editing.uncertain && writes == 3)
            editing.commit()
            precondition(writes == 3)
            pane.checkExecutionStatus()
          case 5:
            guard !editing.pending && pane.previewActive else { return retry() }
            precondition(value(0, 4).contains("false") && writes == 3 && !pane.missingReceipt)
            precondition(value(0, 3) == "42")
            pane.showSection("classic.table_data", refresh: true, offset: 200)
          case 6:
            guard rows.count == 24 && pane.tableBar.request?.offset == 200 else { return retry() }
            precondition(value(0, 0) == "201")
            editing.begin(0, 3)
            type("875", in: editing)
            editing.commit()
          case 7:
            guard !editing.pending && rows.count == 24 else { return retry() }
            precondition(value(0, 3) == "875" && pane.tableBar.request?.offset == 200)
            baseline = table.fullReloads
            treeLoads = ws.tree.fullReloads
            widths = table.tableColumns.map(\.width)
            editing.duplicate.performClick(nil)
            type("Copied", in: editing)
            table.layoutSubtreeIfNeeded()
            neighbor = table.view(atColumn: 1, row: 23, makeIfNecessary: true)
            precondition(neighbor != nil)
            observeWrite()
            editing.commit()
          case 8:
            guard rows.count == 25 && !editing.pending else { return retry() }
            precondition(value(24, 1) == "Copied" && value(24, 3) == "875")
            checkWrite("duplicate", 25)
            editing.addRow.performClick(nil)
            type("Added", in: editing)
            editing.begin(25, 3)
            type("5", in: editing)
            editing.preset(25, 2, .null)
            editing.begin(25, 4)
            guard let viewer = pane.fieldSheet, viewer.text.isEditable, !viewer.nullButton.isEnabled
            else { exit(239) }
            viewer.text.insertText(
              "{\"new\":true}", replacementRange: NSRange(location: 0, length: 0))
            precondition(viewer.dirty)
            viewer.preview()
            wait(50)
            return
          case 50:
            guard pane.fieldSheet == nil, window.attachedSheet == nil else { return retry() }
            observeWrite()
            editing.commit()
            wait(9)
            return
          case 9:
            guard rows.count == 26 && !editing.pending else { return retry() }
            checkWrite("insert", 26)
            precondition(
              value(25, 1) == "Added" && rows[25][2] is NSNull && value(25, 4).contains("true"))
            table.selectRowIndexes([24, 25], byExtendingSelection: false)
            observeWrite()
            RunLoop.main.perform(inModes: [.modalPanel]) {
              guard let window = NSApp.modalWindow,
                window.contentView?.subviews.contains(where: {
                  ($0 as? NSButton)?.hasDestructiveAction == true
                }) == true
              else { exit(237) }
              NSApp.stopModal(withCode: .OK)
            }
            editing.remove()
            checkDeleteSave(inFlight: true)
          case 10:
            guard rows.count == 24 && !editing.pending else { return retry() }
            checkWrite("delete", 24)
            neighbor = nil
            checkDeleteSave(inFlight: false)
            precondition(writes == 7 && pane.job == job && pane.lease == lease)
            pane.runSQL("BEGIN", origin: .editor)
          case 11:
            guard pane.closeRisk.mayRollback else { return retry() }
            pane.showSection("classic.table_data", refresh: true, offset: 0)
          case 12:
            guard pane.previewActive, rows.count == 100 else { return retry() }
            editing.begin(1, 3)
            type("76", in: editing)
            editing.commit()
          case 13:
            guard value(1, 3) == "76" && !editing.pending else { return retry() }
            precondition(pane.closeRisk.mayRollback && writes == 9)
            pane.runSQL("ROLLBACK", origin: .editor)
          case 14:
            guard !pane.closeRisk.mayRollback else { return retry() }
            pane.showSection("classic.table_data", refresh: true, offset: 0)
          case 15:
            guard pane.previewActive && rows.count == 100 else { return retry() }
            precondition(value(1, 3) == "20" && writes == 10)
            select("no_key")
          case 16:
            guard pane.previewActive && rows.count == 2 else { return retry() }
            precondition(GridSource(pane)?.keys.isEmpty == true && !editing.delete.isEnabled)
            precondition(editing.status.stringValue == L("gridEdit.noKey"))
            doubleClick(table, -1, 0)
            precondition(editing.draft?.row == rows.count && table.numberOfRows == rows.count + 1)
            clickBelowData(table)
            precondition(!editing.pending && table.numberOfRows == rows.count && writes == 10)
            select("names")
          case 17:
            guard pane.previewActive && pane.tableSnapshot?.request.shape.view == true else {
              return retry()
            }
            precondition(!editing.addRow.isEnabled && GridSource(pane) == nil)
            pane.sortTable(by: table.tableColumns[0], extending: false)
            return wait(52)
          case 52:
            guard pane.previewActive else { return retry() }
            pane.sortTable(by: table.tableColumns[0], extending: false)
            return wait(53)
          case 53:
            guard pane.previewActive else { return retry() }
            precondition(value(0, 0) == "224" && !editing.addRow.isEnabled && writes == 10)
            select("orders")
            return wait(18)
          case 18:
            guard pane.previewActive, rows.count == 100 else { return retry() }
            editing.begin(3, 3)
            type("996", in: editing)
            let generation = pane.generation
            precondition(!pane.canReadStatus)
            pane.checkExecutionStatus()
            precondition(pane.generation == generation && editing.hasEdits && !pane.pageLoading)
            dropCheck = true
            editing.commit()
          case 19:
            guard editing.uncertain else { return retry() }
            precondition(writes == 10 && pane.missingReceipt)
            pane.checkExecutionStatus()
          case 20:
            guard !editing.saving, !pane.missingReceipt else { return retry() }
            precondition(editing.hasEdits && editing.needsManualSave && writes == 10)
            precondition(!editing.move(to: 6, column: 2) && !editing.saving)
            var db: OpaquePointer?
            precondition(
              sqlite3_open_v2(fixture.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            precondition(
              sqlite3_exec(db, "UPDATE orders SET amount = 45 WHERE id = 4", nil, nil, nil)
                == SQLITE_OK)
            precondition(sqlite3_changes(db) == 1 && sqlite3_close(db) == SQLITE_OK)
            editing.commit()
          case 21:
            guard !editing.saving && editing.error else { return retry() }
            precondition(
              writes == 11 && editing.message == L("gridEdit.conflict") && editing.hasEdits)
            editing.discard()
            let filtered = try! TableFilter.make(
              text: "Customer 01", rules: [], matchAny: false,
              columns: pane.tableSnapshot!.columns, lite: true)
            pane.showSection("classic.table_data", refresh: true, tableFilter: filtered)
          case 22:
            guard pane.previewActive && rows.count == 10 else { return retry() }
            precondition(value(0, 0) == "10" && value(1, 0) == "11")
            editing.begin(0, 1)
            type("Renamed 010", in: editing)
            precondition(!editing.move(to: 1, column: 1, edit: true))
          case 23:
            guard pane.previewActive && rows.count == 9 && !editing.saving else { return retry() }
            precondition(pane.tableBar.request?.filter.text == "Customer 01" && writes == 12)
            precondition(table.selectedRow == 0 && editing.editor?.stringValue == "Customer 011")
            type("draft after refresh", in: editing)
            blockedRefresh()
            let old = ws.index
            ws.newTab()
            ws.stopBrowser()
            ws.select(old)
            precondition(editing.draft?.source.matches(pane) == true && editing.hasEdits)
            editing.discard()
          case 24:
            guard pane.previewActive && !editing.pending else { return retry() }
            select("composite")
          case 25:
            guard pane.previewActive, rows.isEmpty, GridSource(pane)?.keys == [0, 1]
            else { return retry() }
            precondition(table.numberOfRows == 0 && editing.addRow.isEnabled)
            doubleClick(table, -1, 1)
            precondition(editing.editingColumn == 1 && table.numberOfRows == 1)
            command(#selector(NSResponder.cancelOperation(_:)))
            precondition(!editing.pending && table.numberOfRows == 0)
            doubleClick(table, -1, 0)
            precondition(editing.editingColumn == 0 && table.numberOfRows == 1)
            type("O'Neil", in: editing)
            command(#selector(NSResponder.insertTab(_:)))
            type("7", in: editing)
            skipWritePage = true
            checkBlankClickModifiers()
            clickBelowData(table)
            precondition(editing.saving)
            clickBelowData(table)
          case 26:
            guard editing.uncertain else { return retry() }
            precondition(writes == 13 && pane.missingReceipt)
            clickBelowData(table)
            blockedRefresh()
            editing.commit()
            precondition(writes == 13)
            pane.checkExecutionStatus()
          case 27:
            guard pane.previewActive, rows.count == 1, !editing.pending else { return retry() }
            precondition(writes == 13 && value(0, 0) == "O'Neil" && value(0, 2) == "new")
            precondition(FieldValue(rows[0][3]) == .binary(Data([0, 255])))
            editing.begin(0, 2)
            type("Row one", in: editing)
            command(#selector(NSResponder.insertTab(_:)))
            guard let binary = pane.fieldSheet else { exit(241) }
            binary.replace(.binary(Data([0, 127, 1])))
            binary.preview()
          case 28:
            guard pane.fieldSheet == nil, window.attachedSheet == nil else { return retry() }
            precondition(editing.hasEdits)
            clickBelowData(table)
            precondition(editing.saving)
          case 29:
            guard pane.previewActive, rows.count == 1, !editing.pending else { return retry() }
            precondition(writes == 14 && value(0, 2) == "Row one")
            precondition(FieldValue(rows[0][3]) == .binary(Data([0, 127, 1])))
            print(
              "QA: empty table, typed composite key, DEFAULT, BLOB with NUL, Unicode and lost status page OK"
            )
            doubleClick(table, -1, 0)
            type("O'Neil", in: editing)
            command(#selector(NSResponder.insertTab(_:)))
            type("7", in: editing)
            clickBelowData(table)
            return wait(54)
          case 54:
            guard editing.needsManualSave && !editing.saving else { return retry() }
            precondition(writes == 15 && editing.draft?.row == 1)
            clickBelowData(table)
            precondition(!editing.saving && editing.hasEdits && editing.needsManualSave && writes == 15)
            editing.discard()
            print("QA: blank clicks save inserts and edits once, skip empty rows and never retry a failed write")
            // Read the failed statement's target and recover the transaction status on this same lease.
            pane.runSQL("SELECT count(*) FROM composite", origin: .editor)
            return wait(55)
          case 55:
            guard pane.rows.count == 1 && !pane.closeRisk.mayRollback else { return retry() }
            // The explicit editor SELECT also sends one confirmed start.
            precondition(cellText(pane.rows[0][0]) == "1" && pane.lease == lease && writes == 16)
            precondition(ws.selected?.title == "composite")
            ws.openSelected(separate: true)
            return wait(56)
          case 56:
            guard let separate = w.tab, separate !== pane, separate.previewActive,
              separate.gridEditing.ready, separate.preview.rows.count == 1, GridSource(separate) != nil
            else { return retry() }
            precondition(separate.isTablePage && separate.tableName == "composite")
            precondition(!w.permits("ui.history") && !w.permits("classic.info"))
            precondition(w.position(9, connections: false) == nil)
            let grid = separate.gridEditing
            grid.begin(0, 2)
            type("首行 🧭", in: grid)
            clickBelowData(grid.table)
            precondition(grid.saving)
            return wait(57)
          case 57:
            guard let separate = w.tab, separate !== pane, separate.previewActive,
              separate.gridEditing.ready, !separate.gridEditing.pending, separate.preview.rows.count == 1
            else { return retry() }
            precondition(cellText(separate.preview.rows[0][2]) == "首行 🧭")
            let menu = ws.pageMenu(ws.selectedPage!)
            let query = menu.items.first { $0.identifier?.rawValue == "work.tableResult" } as! CommandItem
            precondition(query.title == L("browse.inSQL") && separate.editor.string.isEmpty)
            query.invoke()
            precondition(w.tab !== separate && w.tab?.tableName == "composite")
            return wait(58)
          case 58, 59:
            guard let result = w.tab, result.canUseGrid, result.gridEditing.ready,
              result.tableResult, GridSource(result) != nil else { return retry() }
            let shape = TableShape(database: ws.database, table: "composite", lite: true, view: false)
            let sql = "SELECT * FROM " + shape.target + " LIMIT 1000;"
            precondition(result.history.count == 1 && result.editor.string == sql && result.lastSQL == sql)
            precondition(result.display.count == 1 && cellText(result.display[0][2]) == "首行 🧭")
            if n == 58 { self.checkResultSwitches(w, result) }
            if n == 59 {
              result.grid.selectRowIndexes([0], byExtendingSelection: false)
              result.grid.cellColumns = [2]
              result.display[0][3] = DeferredCell(row: 0, column: 3, bytes: 20 << 20, kind: .binary)
              result.copyUpdates(to: board)
              let copied = board.string(forType: .string) ?? ""
              precondition(result.selectionRead == nil && copied.contains("`note` = ") && !copied.contains("photo"))
              precondition(copied.contains("`tenant`") && copied.contains("`sequence`"))
            }
            ws.closeCurrent()
            guard let separate = w.tab, separate.isTablePage, separate.tableName == "composite" else { exit(238) }
            precondition(separate.editor.string.isEmpty && cellText(separate.preview.rows[0][2]) == "首行 🧭")
            if n == 58 {
              let query = separate.tableBar.pageActions()!.items.first {
                $0.identifier?.rawValue == "browse.inSQL"
              } as! CommandItem
              query.invoke()
              precondition(w.tab !== separate && !query.validateMenuItem(query))
              return wait(59)
            }
            ws.closeCurrent()
            precondition(!ws.tabs.contains { $0 === separate })
            ws.select(ws.tabs.firstIndex { $0 === pane }!)
            print("QA: blank click saved the active editor in a separate table tab")
            select("orders")
            return wait(30)
          case 30:
            guard pane.previewActive && !editing.pending && rows.count == 100 else {
              return retry()
            }
            ws.openSelected(separate: true)
          case 31:
            guard let separate = w.tab, separate !== pane, separate.isTablePage,
              separate.previewActive, !separate.previewLoading, separate.gridEditing.ready,
              separate.preview.rows.count == 100
            else { return retry() }
            let grid = separate.gridEditing
            let page = separate.preview.table
            precondition(separate.editor.string.isEmpty && separate.tableBar.more)
            page.selectAll(nil)
            precondition(page.selectedRowIndexes == IndexSet(separate.preview.rows.indices))
            doubleClick(page, 2, 3)
            precondition(grid.editor?.currentEditor()?.string == "30")
            type("91", in: grid)
            self.checkEditStrip(grid)
            grid.commit()
          case 32:
            guard let separate = w.tab, !separate.running, separate.isTablePage,
              separate.previewActive, !separate.previewLoading, !separate.gridEditing.pending,
              separate.preview.rows.count == 100
            else { return retry() }
            precondition(
              cellText(separate.preview.rows[2][3]) == "91" && !separate.closeRisk.mayRollback)
            print(
              "QA: insert cancel, typed required JSON, explicit NULL, select all, no automatic retry, preflight recovery, concurrent writer, filter identity, draft across catalog refresh OK"
            )
            // 字段预检断线时尚未下发 DML，保留草稿且不允许再次提交。
            let grid = separate.gridEditing
            var checks = 0
            let expectedLease = separate.lease
            separate.sendSubmission = { frame, reply in
              if frame.str("op") == "start" {
                precondition(!frame.flag("confirmed") && frame.str("lease") == expectedLease)
                checks += 1
                reply(.success(["job": "lost-check", "lease": expectedLease]))
              } else {
                precondition(frame.str("op") == "page" && frame.str("job") == "lost-check")
                reply(.success(["done": true, "error": "offline", "sessionLost": true, "outcomeUnknown": true]))
              }
            }
            grid.begin(2, 3)
            type("92", in: grid)
            grid.commit()
            precondition(separate.sessionLost && grid.hasEdits && grid.message == L("row.notSent"))
            precondition(!grid.save.isEnabled && grid.revert.isEnabled && !separate.canReadStatus)
            grid.commit()
            precondition(checks == 1)
            grid.discard()
            separate.sendSubmission = RPC.send
            pane.sendSubmission = RPC.send
            print(
              "QA: native cell, Tab, Esc, multi-column save, constraints, JSON, lost receipt, lost preflight, insert, duplicate, delete, rollback, pagination, no key, view, separate table OK"
            )
            ws.select(ws.tabs.firstIndex { $0 === pane }!)
            largeJob = pane.job
            writes = 0
            pane.sendSubmission = { frame, reply in
              if frame.str("op") == "start", frame.flag("confirmed") {
                let sql = frame.str("sql")
                precondition(sql.hasPrefix("UPDATE ") && sql.contains("label") && sql.contains("original"))
                precondition(!sql.contains("payload") && !sql.contains("body") && !sql.contains("note"))
                writes += 1
              }
              RPC.send(frame, reply)
            }
            select("large_records")
          case 33:
            guard pane.previewActive, rows.count == 100, pane.tableBar.more else { return retry() }
            // 第 101 行只用于前瞻，第一页不应持有分块任务。
            precondition(pane.tableSnapshot?.cache == nil && value(0, 0) == "1")
            pane.showSection("classic.table_data", refresh: true, offset: 100)
          case 34:
            guard pane.previewActive, rows.count == 1, let snapshot = pane.tableSnapshot else { return retry() }
            precondition(snapshot.request.offset == 100 && value(0, 0) == "101" && pane.canExportPreview)
            precondition(snapshot.cache != nil && snapshot.source.job != largeJob)
            let body = rows[0][2] as! DeferredCell
            precondition(body.bytes == 4_550_000 && body.preview == String(repeating: "中文x", count: 18))
            precondition(body.lookup?.sql.hasPrefix("SELECT `body` FROM ") == true)
            precondition(!snapshot.request.sql.contains("SELECT * FROM"))
            precondition((rows[0][3] as? DeferredCell)?.kind == .binary)
            pane.findInPreview()
            let label = table.tableColumns[table.visualIndex(1)]
            table.layoutState.hide(1, true)
            pane.previewFind.search.stringValue = "original"
            pane.previewFind.update()
            precondition(!label.isHidden && table.fieldColumn == table.visualIndex(1))
            pane.previewFind.search.stringValue = "中文x"
            pane.previewFind.update()
            precondition(pane.previewFind.count.stringValue == "0" && label.isHidden)
            table.layoutState.hide(1, false)
            pane.previewFind.search.stringValue = ""
            pane.previewFind.update()
            doubleClick(table, 0, table.visualIndex(2))
          case 35:
            guard let viewer = pane.fieldSheet, !viewer.loading else { return retry() }
            precondition(viewer.selection.stream?.source == pane.tableSnapshot?.source)
            precondition(viewer.text.string.hasPrefix("中文x") && !viewer.text.isEditable)
            viewer.move(1)
          case 36:
            guard let viewer = pane.fieldSheet, !viewer.loading, let stream = viewer.selection.stream
            else { return retry() }
            precondition(stream.ref.column == 3 && stream.ref.bytes == 4_500_000)
            viewer.saveStream(stream, to: raw)
          case 37:
            guard let viewer = pane.fieldSheet, !viewer.loading else { return retry() }
            precondition(FileManager.default.fileExists(atPath: raw.path))
            viewer.cancel()
          case 38:
            guard pane.fieldSheet == nil && window.attachedSheet == nil else { return retry() }
            pane.preview.copy(.cell, row: 0, column: table.visualIndex(2), to: board)
            precondition(pane.selectionRead != nil)
            pane.cancelSelectionRead()
            pane.previewLoading = true
            pane.previewPaging = true
            pane.preview.copy(.cell, row: 0, column: table.visualIndex(2), to: board)
            precondition(pane.selectionRead == nil)
            pane.previewPaging = false
            pane.preview.copy(.cell, row: 0, column: table.visualIndex(2), to: board)
            precondition(pane.selectionRead != nil)
          case 39:
            guard pane.selectionRead == nil else { return retry() }
            pane.previewLoading = false
            precondition(board.string(forType: .string) == String(repeating: "中文x", count: 650_000))
            board.releaseGlobally()
            pane.sortTable(by: table.tableColumns[table.visualIndex(0)], extending: false)
          case 40:
            guard pane.previewActive, rows.count == 100 else { return retry() }
            pane.sortTable(by: table.tableColumns[table.visualIndex(0)], extending: false)
          case 41:
            guard pane.previewActive, rows.count == 100 else { return retry() }
            precondition(value(0, 0) == "101" && rows[0][2] is DeferredCell)
            let filter = try! TableFilter.make(text: "", rules: [.init("id", .equal, "101")],
              matchAny: false, columns: pane.tableSnapshot!.columns, lite: true)
            pane.showSection("classic.table_data", refresh: true, tableFilter: filter)
          case 42:
            guard pane.previewActive, rows.count == 1, editing.ready else { return retry() }
            doubleClick(table, 0, table.visualIndex(1))
            precondition(pane.selectionRead == nil && editing.draft?.model.columns[2].original == nil)
            type("saved", in: editing)
            editing.begin(0, 4)
          case 43:
            guard let viewer = pane.fieldSheet, !viewer.loading else { return retry() }
            precondition(viewer.value == .text(String(repeating: "片段", count: 25_000)))
            precondition(viewer.selection.edit != nil && editing.hasEdits)
            viewer.cancel()
          case 44:
            guard pane.fieldSheet == nil && window.attachedSheet == nil else { return retry() }
            precondition(editing.hasEdits && editing.draft?.model.columns[3].original == nil)
            editing.commit()
          case 45:
            guard pane.previewActive, !editing.pending, rows.count == 1 else { return retry() }
            precondition(writes == 1 && value(0, 1) == "saved" && rows[0][2] is DeferredCell)
            precondition(pane.job == largeJob && pane.lease == lease && cellText(pane.rows[0][0]) == "1")
            pane.sendSubmission = RPC.send
            print("QA: large table paging, sort, filter, copy, raw save, same-row draft and original result OK")
            pane.showSection("classic.table_data", refresh: true, offset: 0)
          case 46:
            guard pane.previewActive, rows.count == 1, editing.ready else { return retry() }
            precondition((rows[0][3] as? DeferredCell)?.lookup != nil)
            doubleClick(table, 0, table.visualIndex(3))
          case 47:
            guard let viewer = pane.fieldSheet, !viewer.loading else { return retry() }
            self.checkFieldActions(viewer)
            precondition(!viewer.open.isHidden && viewer.open.isEnabled)
            let replacement = raw.deletingLastPathComponent().appendingPathComponent("replacement.bin")
            try! viewer.stageReplacement(TransferFile(replacement))
          case 48:
            guard pane.fieldSheet == nil, window.attachedSheet == nil else { return retry() }
            precondition(editing.hasEdits && writes == 1 && editing.draft?.model.dirty == false)
            precondition(GridCloseDraft(editing) != nil)
            let before = WindowCloseTarget(w)
            precondition(CloseRequest(w, [ws], only: [pane]).review != nil)
            precondition(CloseRequest(w, [ws]).review != nil && CloseRequest(quitting: [w]).review != nil)
            precondition(before == WindowCloseTarget(w) && writes == 1)
            let staged = editing.draft!.replacements[3]!
            try! editing.stageFile(staged.file, row: 0, column: 3)
            precondition(before != WindowCloseTarget(w) && writes == 1)
            let plan = try! editing.draft!.savePlan()
            precondition(plan.sql.utf8.count < 1024 && plan.parameters.map(\.count) == [9_000_000, 4_500_000])
            pane.sendSubmission = { frame, reply in
              if frame.str("op") == "start", frame.flag("confirmed") {
                precondition(frame.str("sql") == plan.sql && !frame.str("uploadJob").isEmpty)
                writes += 1
                uploadPreflight = frame.str("uploadJob")
                receiptLost = true
                RPC.send(frame) { _ in reply(.failure(PierError("lost upload acknowledgement"))) }
              } else if frame.str("op") == "receipt", receiptLost {
                receiptLost = false
                reply(.failure(PierError("lost upload receipt")))
              } else { RPC.send(frame, reply) }
            }
            editing.commit()
          case 49:
            guard editing.uncertain else { return retry() }
            precondition(writes == 2 && pane.missingReceipt && !editing.save.isEnabled)
            RPC.send(["op": "page", "job": uploadPreflight]) { result in
              guard case .success(let page as Object) = result, page.flag("done") else { exit(238) }
              pane.checkExecutionStatus()
              wait(60)
            }
            return
          case 60:
            guard pane.previewActive, !editing.pending, rows.count == 1 else { return retry() }
            precondition(writes == 2 && (rows[0][3] as? DeferredCell)?.bytes == 9_000_000)
            precondition(pane.job == largeJob && pane.lease == lease)
            pane.sendSubmission = RPC.send
            print("QA: projected table, 9 MB file replacement, original bytes protected, lost receipt, one UPDATE OK")
            self.checkTransferJobs(pane.profile, fixture: fixture, done: done)
            return
          default: exit(238)
          }
          wait(n + 1)
        }
      }
      select("orders")
      wait(-2)
    }
  }
#endif
