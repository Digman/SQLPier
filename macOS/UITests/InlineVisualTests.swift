#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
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

    func checkIndexFocus(_ designer: IndexDesigner) {
      guard backgroundTests else { return }
      let host = NSPanel(
        contentRect: designer.root.bounds, styleMask: [.titled, .resizable],
        backing: .buffered, defer: false)
      host.alphaValue = 0
      host.ignoresMouseEvents = true
      host.contentView = designer.root
      host.orderFront(nil)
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
      sheet.beginInline(2, .defaultValue)
      let table = sheet.grid.table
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
      sheet.toggleColumnSQL()
      precondition(sheet.text.string.contains("VARCHAR(80)") && !sheet.grid.boxView.isHidden)
      sheet.beginInline(2, .type)
      replaceInput("VARCHAR(")
      precondition(sheet.text.string.isEmpty && !sheet.saveColumns.isEnabled && !sheet.sqlBox.isHidden)
      precondition(!sheet.locateError.isHidden && !sheet.copyPreview.isEnabled && sheet.inlineColumns?.invalidRow == 2)
      replaceInput("VARCHAR(125)")
      precondition(sheet.text.string.contains("VARCHAR(125)") && sheet.saveColumns.isEnabled)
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
      let unsigned = sheet.inlineCell(row: 3, index: 10, title: L("options.unsigned"))
      let implied = unsigned?.subviews.compactMap { $0 as? NSButton }.first
      precondition(implied?.state == .on && implied?.isEnabled == false)
      batch.revertCell(3, .zerofill)
      let restored = sheet.inlineCell(row: 3, index: 10, title: L("options.unsigned"))
      let editable = restored?.subviews.compactMap { $0 as? NSButton }.first
      precondition(editable?.state == .off && editable?.isEnabled == true && !sheet.hasInlineChanges)
      print(
        "QA: MySQL metadata fixture, live ALTER, invalid edit, Tab, Escape and undo OK"
      )
    }
  }
#endif
