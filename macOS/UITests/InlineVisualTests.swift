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
      precondition(cell.editing && !editor.drawsBackground)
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
      let input = checkInlineControl(table, 2, 4)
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
      precondition(sheet.activeCell?.textField?.currentEditor()?.string == "''")
      sheet.activeCell?.finish(cancel: true)
      precondition(!sheet.hasInlineChanges)
      print(
        "QA: MySQL metadata fixture, default editor, row selection, Tab past checkbox and Escape OK"
      )
    }
  }
#endif
