#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkFieldInput(_ designer: TableDesigner) {
      let original = designer.fields
      defer {
        designer.panel.focus(nil)
        designer.fields = original
        designer.reload(1)
      }
      designer.tableName.stringValue = "draft"
      let grid = designer.grid
      let window = grid.window!
      let primary = checkFieldFlag(grid, "design.required", row: 0)
      precondition(primary.state == .on && !primary.isEnabled)
      for key in ["options.unsigned", "design.required", "design.primary", "design.auto", "design.unique"] {
        _ = checkFieldFlag(grid, key, row: 1)
      }
      func tab(back: Bool = false) {
        let text = back ? "\u{19}" : "\t"
        let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: back ? [.shift] : [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: text, charactersIgnoringModifiers: text,
          isARepeat: false, keyCode: 48)!
        window.sendEvent(event)
      }
      precondition(designer.panel.focus(designer.tableName))
      let composing = designer.tableName.currentEditor() as! NSTextView
      composing.setMarkedText("拼音", selectedRange: NSRange(location: 2, length: 0),
                              replacementRange: composing.selectedRange())
      precondition(composing.hasMarkedText())
      precondition(!designer.control(designer.tableName, textView: composing, doCommandBy: #selector(NSResponder.insertTab(_:))))
      composing.unmarkText()
      composing.selectAll(nil)
      composing.insertText("draft", replacementRange: composing.selectedRange())
      tab()
      precondition(designer.tableNote.currentEditor() != nil)
      tab(back: true)
      precondition(designer.tableName.currentEditor() != nil)
      tab()
      tab()
      precondition(checkInlineControl(grid, 0, 1).currentEditor() != nil)
      tab(back: true)
      precondition(designer.tableNote.currentEditor() != nil)
      grid.layoutSubtreeIfNeeded()
      for index in [1, 2, 3, grid.column(withIdentifier: .init("structure.comment"))] {
        grid.revealField(row: 1, column: index, in: designer.body)
        let frame = grid.frameOfCell(atColumn: index, row: 1)
        let corner = NSPoint(x: frame.minX + 2, y: frame.maxY - 2)
        precondition(grid.visibleRect.contains(corner))
        clickTable(grid, at: corner, twice: true)
        precondition(grid.selectedRow == 1 && checkInlineControl(grid, 1, index).currentEditor() != nil)
      }
      grid.revealField(row: 1, column: 2, in: designer.body)
      let typeBox = grid.frameOfCell(atColumn: 2, row: 1)
      clickTable(grid, at: NSPoint(x: typeBox.midX, y: typeBox.midY))
      let typeEditor = checkInlineControl(grid, 1, 2).currentEditor() as! NSTextView
      typeEditor.selectAll(nil)
      typeEditor.insertText("VARCHAR(32)", replacementRange: typeEditor.selectedRange())
      let length = grid.frameOfCell(atColumn: 3, row: 1)
      clickTable(grid, at: NSPoint(x: length.midX, y: length.minY + 1))
      precondition(checkInlineControl(grid, 1, 3).currentEditor()?.string == "32")
      designer.panel.focus(nil)
      designer.fields = original
      designer.reload(0)
      grid.revealField(row: 1, column: 1, in: designer.body)
      let point = NSPoint(x: grid.rect(ofColumn: 1).midX, y: grid.rect(ofRow: 1).maxY + 6)
      precondition(grid.belowLastRow(point))
      clickTable(grid, at: point)
      precondition(grid.numberOfRows == 2 && checkInlineControl(grid, 1, 1).currentEditor() != nil)
      let rightClick = NSEvent.mouseEvent(
        with: .rightMouseDown, location: grid.convert(point, to: nil), modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
      let add = grid.menu(for: rightClick)?.items.first as! CommandItem
      precondition(add.identifier?.rawValue == "ui.add_column")
      add.invoke()
      precondition(grid.numberOfRows == 2 && checkInlineControl(grid, 1, 1).currentEditor() != nil)
      func type(_ property: TableDesigner.Property, _ value: String, _ key: Selector, row: Int = 1) {
        let index = designer.grid.column(withIdentifier: .init(property.rawValue))
        let input = checkInlineControl(designer.grid, row, index)
        guard let editor = input.currentEditor() as? NSTextView else { preconditionFailure() }
        editor.selectAll(nil)
        editor.insertText(value, replacementRange: editor.selectedRange())
        precondition(designer.control(input, textView: editor, doCommandBy: key))
      }
      let next = #selector(NSResponder.insertTab(_:))
      type(.name, "label", next)
      precondition(designer.fields.count == 3 && designer.activeFields.count == 2)
      type(.type, "VARCHAR(80)", next)
      type(.length, "42", next)
      type(.value, "'NULL'", next)
      let note = grid.column(withIdentifier: .init("structure.comment"))
      precondition(grid.visibleRect.intersects(grid.frameOfCell(atColumn: note, row: 1)))
      type(.note, "Label", next)
      precondition(designer.preview.string.contains("`label` VARCHAR(42) DEFAULT 'NULL' COMMENT 'Label'"))
      type(.name, "discard", #selector(NSResponder.cancelOperation(_:)), row: 2)
      precondition(designer.fields.count == 3 && designer.activeFields.count == 2)
      designer.fields[1].name = "id"
      designer.reload(1)
      precondition(!designer.apply.isEnabled && !designer.locateError.isHidden && designer.invalidProperty == .name)
      designer.locateError.performAction()
      type(.name, "label", #selector(NSResponder.insertNewline(_:)))
      precondition(designer.apply.isEnabled && designer.locateError.isHidden)
      print("QA: continuous field input, automatic blank row, length, defaults, comments, Escape and validation focus OK")
    }

    /// 独立的元数据和提交回执。除显式保存外，不应出现 start。
    func checkFieldDraft(_ ws: Workspace, _ folder: String) {
      let shape = TableShape(database: "sales", table: "records", lite: false, view: false)
      let definition = """
        CREATE TABLE `records` (
          `id` bigint unsigned NOT NULL AUTO_INCREMENT,
          `title` varchar(80) DEFAULT NULL COMMENT 'Title',
          `amount` decimal(8,2) NOT NULL DEFAULT 0.00,
          PRIMARY KEY (`id`)
        ) ENGINE=InnoDB COMMENT='A';
        """
      var latest = definition
      var starts = [String]()
      typealias Reply = (Result<Any, Error>) -> Void
      var pending: Reply?
      var delay = false
      var reject = true
      SchemaStore.shared.invalidate(ws.profile.executionID)
      let metadata: Object = [
        "columns": ["Field", "Type", "Collation", "Null", "Key", "Default", "Extra", "Privileges", "Comment"],
        "rows": [
          ["id", "bigint unsigned", NSNull(), "NO", "PRI", NSNull(), "auto_increment", "", ""],
          ["title", "varchar(80)", "utf8mb4_bin", "YES", "", NSNull(), "", "", "Title"],
          ["amount", "decimal(8,2)", NSNull(), "NO", "", "0.00", "", "", ""],
        ] as Cells,
      ]
      let catalog = sampleCatalogRows()
      ws.catalogSender = { frame, done in
        precondition(frame.str("op") == "query")
        switch frame.str("sql") {
        case MySQLCatalog.query("sales"): done(.success(["rows": catalog]))
        case TableOptions.query(shape):
          done(.success(["rows": [["InnoDB", "utf8mb4", "utf8mb4_bin", "DYNAMIC", "12", "A", ""]]]))
        default: preconditionFailure()
        }
      }
      ws.schemaSender = { frame, done in
        switch frame.str("op") {
        case "query":
          switch frame.str("sql") {
          case shape.query(0): done(.success(metadata)); return
          case shape.query(1):
            done(.success(["columns": ["Key_name", "Column_name"], "rows": [["PRIMARY", "id"]]] as Object))
            return
          case shape.query(2):
            done(.success(["columns": ["name", "column", "parent", "reference"], "rows": Cells()] as Object))
            return
          default: precondition(frame.str("sql") == shape.query(4))
          }
          if delay { pending = done; return }
          done(.success(["rows": [[shape.table, latest]]]))
        case "start":
          precondition(frame.str("database") == shape.database && frame.flag("confirmed"))
          starts.append(frame.str("sql"))
          done(.success(["job": "alter", "lease": "private"]))
        case "page":
          if reject {
            done(.success(["done": true, "sets": 0, "error": "MySqlError { ERROR 1064 (42000): fixture }" ] as Object))
          } else {
            delay = true
            done(.success(["done": true, "error": NSNull(), "sets": 1, "affected": 0] as Object))
          }
        case "close": done(.success(true))
        default: preconditionFailure()
        }
      }
      ws.presentStructure(shape, TableSections.optionsPage)
      guard let sheet = ws.inspector, let options = sheet.tableOptions else { preconditionFailure() }
      func section(_ page: Int) { sheet.segment.selectedSegment = page; sheet.selectSection() }
      precondition(options.baseline == definition && sheet.ready)
      sheet.definition("title", "varchar(64) COLLATE utf8mb4_bin DEFAULT NULL")
      guard let column = sheet.columnDesigner, let owner = ws.owner else { preconditionFailure() }
      precondition(sheet.panel.closeState == .clean && column.encoding.value.collation == "utf8mb4_bin")
      column.encoding.charset.selectItem(at: 0)
      column.encoding.selectCharset()
      precondition(column.apply.isEnabled && column.encoding.value.inherit && !column.preview.string.contains("COLLATE"))
      let quit = CloseRequest(quitting: [owner])
      precondition(quit.review?.message.contains(L("close.structures", ["count": "1"])) == true)
      respondToAlert(false)
      precondition(!quit.confirm() && sheet.columnDesigner === column && column.encoding.value.inherit && starts.isEmpty)
      column.back()
      precondition(sheet.panel.closeState == .clean)
      options.options.comment.stringValue = "C"
      options.refresh()
      latest = definition.replacingOccurrences(of: "COMMENT='A'", with: "COMMENT='B'")
      section(0)
      precondition(sheet.inlineColumns == nil && !sheet.tableNote.isEnabled && options.dirty)
      precondition(sheet.panel.closeState != .clean)
      section(TableSections.optionsPage)
      options.accept()
      precondition(starts.isEmpty && options.dirty && !options.apply.isEnabled && options.baseline == definition)
      latest = definition
      options.options.comment.stringValue = "A"
      options.refresh()
      sheet.refresh()
      options.options.comment.stringValue = "New table"
      options.refresh()
      section(0)
      precondition(sheet.originalComment == "A" && sheet.tableNote.stringValue == "New table" && sheet.hasInlineChanges)
      checkTableHeader(sheet.heading, sheet.title, sheet.noteLabel, sheet.tableNote)
      let held = sheet.revision
      sheet.refreshView()
      precondition(!sheet.canRefreshView && sheet.revision == held && sheet.hasInlineChanges && starts.isEmpty)
      sheet.grid.table.selectRowIndexes([1], byExtendingSelection: false)
      sheet.moveSelected(1)
      precondition(sheet.sourceRow(2) == 1 && sheet.selectionName == "title" && starts.isEmpty)
      let nameColumn = sheet.grid.table.column(withIdentifier: .init("0"))
      let draftMenu = sheet.metadataMenu(row: 2, column: nameColumn)!
      precondition(draftMenu.items.contains { $0.identifier?.rawValue == "inline.edit" })
      precondition(!draftMenu.items.contains { $0.identifier?.rawValue == "structure.rename" })
      sheet.beginInline(2, .comment)
      guard let input = sheet.activeCell?.textField, let editor = input.currentEditor() as? NSTextView else {
        preconditionFailure()
      }
      editor.selectAll(nil)
      editor.insertText("New column", replacementRange: editor.selectedRange())
      sheet.activeCell?.finish(cancel: false)
      precondition(!sheet.sqlBox.isHidden)
      precondition(sheet.copyPreview.isEnabled && !sheet.copyPreview.isHidden && sheet.saveColumns.isEnabled)
      precondition(sheet.text.string.contains("COMMENT 'New column' AFTER `amount`"))
      precondition(sheet.text.string.contains("COMMENT='New table'") && starts.isEmpty)
      sheet.text.layoutManager?.ensureLayout(for: sheet.text.textContainer!)
      sheet.text.viewWillDraw()
      precondition(sheet.text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) != nil)
      let previousAppearance = sheet.root.appearance
      if Self.reviewGroup == "schema" { sheet.root.appearance = NSAppearance(named: .aqua) }
      sheet.root.effectiveAppearance.performAsCurrentDrawingAppearance {
        checkTableHeader(sheet.heading, sheet.title, sheet.noteLabel, sheet.tableNote)
        snapshot(sheet.root, "structure-joined-draft", folder)
      }
      sheet.root.appearance = previousAppearance
      delay = true
      sheet.saveColumnEdits()
      sheet.saveColumnEdits()
      precondition(pending != nil && starts.isEmpty && !sheet.saveColumns.isEnabled)
      precondition(sheet.panel.closeState == .busy)
      sheet.tableNote.stringValue = "Changed again"
      sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sheet.tableNote))
      pending?(.success(["rows": [[shape.table, latest]]]))
      pending = nil
      delay = false
      precondition(starts.isEmpty && sheet.hasInlineChanges && sheet.saveColumns.isEnabled)
      let preview = sheet.text.string
      sheet.saveColumnEdits()
      precondition(starts == [preview] && !sheet.panel.submitting && sheet.hasInlineChanges)
      reject = false
      sheet.saveColumnEdits()
      precondition(starts == [preview, preview] && !sheet.hasInlineChanges && sheet.ready)
      precondition(pending != nil && !sheet.copySQL.isEnabled)
      pending?(.success(["rows": [[shape.table, latest]]]))
      precondition(sheet.copySQL.isEnabled && sheet.acceptsInlineInput)
      sheet.dismiss()
      delay = false
      guard let anchor = ws.selectedPage, let window = ws.window else { preconditionFailure() }
      for page in 0...2 {
        precondition(window.makeFirstResponder(anchor.tab.editor))
        ws.presentStructure(shape, page, adding: page != 0)
        guard let form = ws.inspector, form.ready else { preconditionFailure() }
        if page == 0 { form.definition("title", "varchar(80) DEFAULT NULL") }
        guard let input = form.columnDesigner?.comment ?? form.indexDesigner?.name ?? form.foreignEditor?.name,
          window.makeFirstResponder(input), let editor = input.currentEditor() as? NSTextView else {
          preconditionFailure("Missing structure editor \(page)")
        }
        editor.selectAll(nil)
        editor.insertText("unsaved_\(page)", replacementRange: editor.selectedRange())
        let draft = form.panel.closeState
        precondition(draft != .clean && draft != .busy)
        respondToAlert(false)
        ws.closeCurrent()
        precondition(ws.activeTool === form.panel && form.panel.closeState == draft)
        precondition(input.stringValue == "unsaved_\(page)" && input.window === window)
        respondToAlert(true)
        ws.closeCurrent()
        precondition(ws.selectedPage === anchor && ws.inspector == nil && !form.panel.presented)
        precondition(window.firstResponder === anchor.tab.editor && starts == [preview, preview])
      }
      print("QA: field reorder, shared table/column comment preview, stale DDL, late edit, rejection and explicit save OK")
    }
  }
#endif
