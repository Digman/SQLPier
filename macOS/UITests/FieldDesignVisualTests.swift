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
      designer.focusField(1, .name)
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
          if frame.str("sql") == shape.query(0) { done(.success(metadata)); return }
          precondition(frame.str("sql") == shape.query(4))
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
      sheet.toggleColumnSQL()
      precondition(sheet.copyPreview.isEnabled && !sheet.copyPreview.isHidden && sheet.saveColumns.isEnabled)
      precondition(sheet.text.string.contains("COMMENT 'New column' AFTER `amount`"))
      precondition(sheet.text.string.contains("COMMENT='New table'") && starts.isEmpty)
      sheet.text.layoutManager?.ensureLayout(for: sheet.text.textContainer!)
      sheet.text.viewWillDraw()
      precondition(sheet.text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) != nil)
      snapshot(sheet.root, "structure-joined-draft", folder)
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
      print("QA: field reorder, shared table/column comment preview, stale DDL, late edit, rejection and explicit save OK")
    }
  }
#endif
