#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    // Keep synthetic events inside the isolated test window, including AppKit hit testing.
    func clickTable(_ table: NSTableView, at point: NSPoint, twice: Bool = false) {
      let window = table.window!
      let location = table.convert(point, to: nil)
      for count in 1...(twice ? 2 : 1) {
        func event(_ type: NSEvent.EventType) -> NSEvent {
          NSEvent.mouseEvent(
            with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: count, clickCount: count, pressure: 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        window.sendEvent(event(.leftMouseDown))
        // A combo box can return from mouseDown before it consumes the matching mouseUp.
        if let up = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
          precondition(up.windowNumber == window.windowNumber)
          window.sendEvent(up)
        }
      }
    }

    func checkInlineControl(_ table: NSTableView, _ row: Int, _ column: Int) -> NSTextField {
      let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as! InlineFieldCell
      guard let input = cell.textField, input.isEditable, !input.isBordered, !input.isBezeled,
        !input.drawsBackground, input.focusRingType == .none,
        let view = table.rowView(atRow: row, makeIfNecessary: true) as? CellRow,
        view.grid === table
      else { exit(212) }
      return input
    }

    func checkDesignerFocus(_ input: NSTextField) {
      guard backgroundTests else { return }
      guard let parent = input.window, let cell = input.superview as? InlineFieldCell,
        parent.makeFirstResponder(input), let editor = input.currentEditor() as? NSTextView,
        cell.editing, !editor.drawsBackground
      else {
        print(
          "Designer focus missing before input", input.identifier?.rawValue ?? "", type(of: input))
        exit(215)
      }
      let value = editor.string
      editor.selectAll(nil)
      editor.insertText(value, replacementRange: editor.selectedRange())
      guard cell.editing && !editor.drawsBackground else {
        print("Designer changed focus while typing", input.identifier?.rawValue ?? "", cell.editing, editor.drawsBackground)
        exit(216)
      }
      precondition(parent.makeFirstResponder(nil) && !cell.editing)
    }

    func checkFieldFlag(_ table: NSTableView, _ key: String, row: Int) -> NSButton {
      let index = table.column(withIdentifier: .init(key))
      let cell = table.view(atColumn: index, row: row, makeIfNecessary: true) as! FieldCheckCell
      cell.layoutSubtreeIfNeeded()
      precondition(table.tableColumns[index].headerCell.alignment == .center)
      precondition(cell.button.title.isEmpty && cell.button.frame.size == NSSize(width: 18, height: 20))
      precondition(abs(cell.button.frame.midX - cell.bounds.midX) <= 0.5)
      precondition(abs(cell.button.frame.midY - cell.bounds.midY) <= 0.5)
      return cell.button
    }

    func checkExistingFieldFlags(_ sheet: Structure) {
      let table = sheet.grid.table
      let primary = checkFieldFlag(table, "3", row: 0)
      precondition(!primary.isEnabled && primary.state == .on)
      primary.performClick(nil)
      precondition(!sheet.hasInlineChanges && primary.state == .on)
      let textFlag = checkFieldFlag(table, "10", row: 1)
      precondition(!textFlag.isEnabled && textFlag.state == .off)
      let unsigned = checkFieldFlag(table, "10", row: 3)
      precondition(unsigned.isEnabled && unsigned.state == .off)
      let required = checkFieldFlag(table, "3", row: 3)
      precondition(required.isEnabled && required.state == .on)
      let point = table.convert(NSPoint(x: required.bounds.midX, y: required.bounds.midY), from: required)
      clickTable(table, at: point)
      precondition(sheet.inlineColumns?.value(3, .nullable) == "YES")
      precondition(sheet.saveColumns.isEnabled && !sheet.text.string.contains("NOT NULL"))
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      sheet.grid.copy(.cell, row: 3, column: table.column(withIdentifier: .init("3")), to: board)
      precondition(board.string(forType: .string) == L("structure.no"))
      sheet.grid.copy(.cell, row: 3, column: 0, to: board)
      precondition(board.string(forType: .string) == "4")
      sheet.grid.copy(.rows(true), column: nil, to: board)
      precondition(board.string(forType: .string)?.hasPrefix(L("ui.column") + "\t") == true)
      checkFieldFlag(table, "3", row: 3).performClick(nil)
      precondition(sheet.inlineColumns?.value(3, .nullable) == "NO" && !sheet.hasInlineChanges)
      checkFieldFlag(table, "10", row: 3).performClick(nil)
      precondition(sheet.saveColumns.isEnabled && sheet.text.string.contains("UNSIGNED"))
      sheet.revertAllColumns()
      precondition(!sheet.hasInlineChanges && !sheet.saveColumns.isEnabled)
    }

    func checkIndexFocus(_ designer: IndexDesigner) {
      guard backgroundTests else { return }
      let host = NSPanel(
        contentRect: designer.root.bounds, styleMask: [.titled, .resizable],
        backing: .buffered, defer: false)
      host.alphaValue = 0
      host.ignoresMouseEvents = true
      host.contentView = designer.root
      host.orderFront(nil)
      designer.root.layoutSubtreeIfNeeded()
      for (table, count) in [(designer.left, 2), (designer.right, 3)] {
        let visible = table.rows(in: table.visibleRect)
        precondition(visible.length > 0)
        for row in visible.location..<NSMaxRange(visible) {
          for column in 0..<count {
            let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as! InlineFieldCell
            cell.layoutSubtreeIfNeeded()
            let label = cell.textField!
            precondition(abs(label.frame.midY - cell.bounds.midY) <= 0.5)
            precondition(label.frame.height <= ceil(label.intrinsicContentSize.height))
            precondition(label.isEditable == (table === designer.right && column == 2))
          }
        }
      }
      checkDesignerFocus(checkInlineControl(designer.right, 0, 2))
      host.orderOut(nil)
      host.contentView = nil
    }

    /// Feed SHOW FULL COLUMNS data to the inspector without connecting to a server.
    func checkDefaultValueAppearance(_ ws: Workspace, _ folder: String) {
      guard backgroundTests, ws.profile.str("id") == "demo", ws.inspector == nil else { return }
      let shape = TableShape(database: ws.database, table: "sessions", lite: false, view: false)
      let sheet = Structure(ws, shape, 0)
      ws.inspector = sheet
      defer {
        sheet.panel.orderOut(nil)
        ws.inspector = nil
      }
      sheet.ddl = """
        CREATE TABLE `sessions` (
          `id` bigint NOT NULL AUTO_INCREMENT,
          `client_version` varchar(32) NOT NULL DEFAULT '',
          `logout_reason` varchar(32) NOT NULL DEFAULT '',
          `duration` int NOT NULL DEFAULT 0,
          `created_at` datetime DEFAULT NULL,
          PRIMARY KEY (`id`)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
        """
      sheet.columnDetails = [
        ["id", "bigint", NSNull(), "NO", "PRI", NSNull(), "auto_increment", "select", ""],
        ["client_version", "varchar(32)", "utf8mb4_general_ci", "NO", "", "", "", "select", ""],
        ["logout_reason", "varchar(32)", "utf8mb4_general_ci", "NO", "", "", "", "select", ""],
        ["duration", "int", NSNull(), "NO", "", "0", "", "select", ""],
        ["created_at", "datetime", NSNull(), "YES", "", NSNull(), "", "select", ""],
      ]
      sheet.columns = sheet.columnDetails.map { cellText($0[0]) }
      sheet.sqlBox.isHidden = true
      sheet.showMetadata([
        "columns": [
          "Field", "Type", "Collation", "Null", "Key", "Default", "Extra", "Privileges", "Comment",
        ], "rows": sheet.columnDetails,
      ])
      sheet.ready = true
      sheet.prepareInline()
      sheet.panel.alphaValue = 0
      sheet.panel.ignoresMouseEvents = true
      sheet.panel.orderFront(nil)
      let table = sheet.grid.table
      table.layoutSubtreeIfNeeded()
      checkExistingFieldFlags(sheet)
      precondition(sheet.tableNote.frame.midY == sheet.title.frame.midY && !sheet.title.isEditable)
      precondition(sheet.count.frame.midY == sheet.segment.frame.midY)
      precondition(sheet.panel.focus(sheet.tableNote))
      let note = sheet.tableNote.currentEditor() as! NSTextView
      precondition(sheet.control(sheet.tableNote, textView: note, doCommandBy: #selector(NSResponder.insertTab(_:))))
      let first = sheet.activeCell!
      let firstInput = first.textField!
      let nameEditor = firstInput.currentEditor() as! NSTextView
      precondition(nameEditor.string == "id")
      precondition(first.control(firstInput, textView: nameEditor, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
      precondition(sheet.tableNote.currentEditor() != nil && !sheet.hasInlineChanges)
      precondition(sheet.add.frame.midY == sheet.advanced.frame.midY && sheet.moveDown.frame.maxX < sheet.advanced.frame.minX)
      precondition(sheet.segment.frame.minX == sheet.add.frame.minX && sheet.grid.boxView.frame.minX == 20)
      precondition(sheet.close.frame.maxX < sheet.saveColumns.frame.minX)
      let originalRows = table.numberOfRows
      let bottom = table.rect(ofRow: originalRows - 1).maxY
      let nullColumn = table.column(withIdentifier: .init("3"))
      let point = NSPoint(x: table.rect(ofColumn: nullColumn).midX, y: bottom + table.rowHeight / 2)
      precondition(table.belowLastRow(point))
      clickTable(table, at: point, twice: true)
      precondition(table.numberOfRows == originalRows + 1 && !sheet.hasInlineChanges)
      precondition(sheet.activeCell?.textField?.currentEditor() != nil && sheet.columnDesigner == nil)
      sheet.activeCell?.finish(cancel: false)
      sheet.moveSelected(-originalRows)
      precondition(sheet.inlineColumns?.isNew(sheet.sourceRow(0)) == true)
      table.selectRowIndexes([1], byExtendingSelection: false)
      precondition(sheet.selectionName == "id" && sheet.mayLeaveColumns() && sheet.selectionName == "id")
      precondition(table.numberOfRows == originalRows && table.selectedRow == 0)
      // A full reload would temporarily remove the row views and mask a
      // click intercepted by the background of an existing row.
      table.layoutSubtreeIfNeeded()
      let name = table.frameOfCell(atColumn: table.column(withIdentifier: .init("0")), row: 2)
      let target = NSPoint(x: name.minX + 2, y: name.minY + 2)
      precondition(table.hitTest(table.convert(target, to: table.superview)) === table)
      clickTable(table, at: target, twice: true)
      precondition(sheet.activeCell?.textField?.currentEditor()?.string == "logout_reason")
      let center = NSPoint(x: name.midX, y: name.midY)
      precondition(table.hitTest(table.convert(center, to: table.superview)) !== table)
      sheet.activeCell?.finish(cancel: true)
      sheet.beginInline(2, .defaultValue)
      let input = checkInlineControl(table, 2, table.column(withIdentifier: .init("5")))
      guard let active = sheet.activeCell, active.editing, active.textField === input,
        let editor = input.currentEditor() as? NSTextView, editor.string == "''",
        table.selectedRow == 2, !editor.drawsBackground
      else { exit(213) }
      for dark in [false, true] {
        sheet.panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        sheet.root.needsDisplay = true
        sheet.panel.displayIfNeeded()
        sheet.panel.effectiveAppearance.performAsCurrentDrawingAppearance {
          self.snapshot(sheet.root, dark ? "default-dark" : "default-light", folder)
        }
      }
      editor.selectAll(nil)
      editor.insertText("'new'", replacementRange: editor.selectedRange())
      precondition(sheet.hasInlineChanges)
      precondition(
        active.control(
          input, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
      precondition(sheet.activeCell == nil && !sheet.hasInlineChanges && !active.editing)
      sheet.beginInline(2, .type)
      guard let type = sheet.activeCell, let control = type.textField,
        let field = control.currentEditor() as? NSTextView
      else { exit(214) }
      precondition(
        type.control(control, textView: field, doCommandBy: #selector(NSResponder.insertTab(_:))))
      guard let length = sheet.activeCell, let lengthField = length.textField,
        let lengthEditor = lengthField.currentEditor() as? NSTextView else { preconditionFailure() }
      precondition(lengthEditor.string == "32")
      precondition(length.control(lengthField, textView: lengthEditor, doCommandBy: #selector(NSResponder.insertTab(_:))))
      precondition(sheet.activeCell?.textField?.currentEditor()?.string == "''")
      sheet.activeCell?.finish(cancel: true)
      precondition(!sheet.hasInlineChanges)
      sheet.beginInline(2, .type)
      func replaceInput(_ value: String) {
        guard let input = sheet.activeCell?.textField, let editor = input.currentEditor() as? NSTextView
        else { preconditionFailure() }
        editor.selectAll(nil)
        editor.insertText(value, replacementRange: editor.selectedRange())
      }
      replaceInput("VARCHAR(80)")
      precondition(!sheet.sqlBox.isHidden && sheet.text.string.contains("VARCHAR(80)") && !sheet.grid.boxView.isHidden)
      sheet.activeCell?.finish(cancel: false)
      sheet.toggleColumnSQL()
      precondition(sheet.sqlBox.isHidden && sheet.copyPreview.isEnabled)
      sheet.beginInline(2, .type)
      replaceInput("VARCHAR(")
      precondition(sheet.text.string.isEmpty && !sheet.saveColumns.isEnabled && sheet.sqlBox.isHidden)
      precondition(!sheet.locateError.isHidden && !sheet.copyPreview.isEnabled && sheet.inlineColumns?.invalidRow == 2)
      replaceInput("VARCHAR(125)")
      precondition(sheet.text.string.contains("VARCHAR(125)") && sheet.saveColumns.isEnabled && sheet.copyPreview.isEnabled)
      precondition(sheet.sqlBox.isHidden && sheet.text.string == (try? sheet.inlineColumns?.sql()))
      sheet.activeCell?.finish(cancel: true)
      sheet.toggleColumnSQL()
      precondition(!sheet.sqlBox.isHidden && sheet.text.string.contains("VARCHAR(80)"))
      sheet.beginInline(2, .type)
      replaceInput("VARCHAR(125)")
      precondition(sheet.ddl.contains("varchar(32)") && !sheet.ddl.contains("VARCHAR(125)"))
      precondition(sheet.text.string == (try? sheet.inlineColumns?.sql()))
      for (width, height) in [(1024, 680), (1440, 900)] {
        sheet.panel.setContentSize(.init(width: width, height: height))
        for (name, theme) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
          sheet.panel.appearance = NSAppearance(named: theme)
          sheet.panel.displayIfNeeded()
          precondition(!sheet.grid.boxView.frame.intersects(sheet.sqlBox.frame))
          precondition(sheet.root.bounds.contains(sheet.sqlBox.frame))
          sheet.panel.effectiveAppearance.performAsCurrentDrawingAppearance {
            snapshot(sheet.root, "live-alter-\(width)-\(name)", folder)
          }
        }
      }
      sheet.activeCell?.finish(cancel: true)
      precondition(sheet.text.string.contains("VARCHAR(80)"))
      sheet.revertAllColumns()
      precondition(sheet.sqlBox.isHidden && !sheet.hasInlineChanges && sheet.text.string.isEmpty)
      let batch = sheet.inlineColumns!
      sheet.beginInline(2, .type)
      replaceInput("CHAR(1)")
      sheet.activeCell?.finish(cancel: false)
      sheet.revertInline(row: 2, field: .type)
      precondition(!sheet.hasInlineChanges && batch.value(2, .type) == "varchar(32)")
      sheet.beginInline(2, .type)
      replaceInput("CHAR(32)")
      sheet.activeCell?.finish(cancel: false)
      sheet.beginInline(2, .length)
      replaceInput("48")
      sheet.activeCell?.finish(cancel: false)
      sheet.beginInline(2, .type)
      replaceInput("CHAR(1)")
      sheet.activeCell?.finish(cancel: true)
      sheet.revertInline(row: 2, field: .type)
      precondition(batch.value(2, .type) == "VARCHAR(48)" && batch.changed(2, .length))
      sheet.revertInline(row: 2, field: .length)
      precondition(!sheet.hasInlineChanges)
      precondition(batch.set(3, .zerofill, "YES"))
      let unsigned = sheet.inlineCell(row: 3, index: 10, title: L("options.unsigned"), original: "")
      let implied = unsigned?.subviews.compactMap { $0 as? NSButton }.first
      precondition(implied?.state == .on && implied?.isEnabled == false)
      batch.revertCell(3, .zerofill)
      let restored = sheet.inlineCell(row: 3, index: 10, title: L("options.unsigned"), original: "")
      let editable = restored?.subviews.compactMap { $0 as? NSButton }.first
      precondition(editable?.state == .off && editable?.isEnabled == true && !sheet.hasInlineChanges)
      print(
        "QA: MySQL metadata fixture, live ALTER, invalid edit, Tab, Escape and undo OK"
      )
    }
  }
#endif
