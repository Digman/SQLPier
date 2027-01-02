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
      designer.fields[1] = ColumnDraft(name: "sequence", type: "INTEGER")
      designer.refreshRow(1)
      let other = grid.view(atColumn: 1, row: 1, makeIfNecessary: true)!
      precondition(!checkFieldFlag(grid, "design.auto", row: 1).isEnabled)
      checkFieldFlag(grid, "design.primary", row: 0).performClick(nil)
      precondition(checkFieldFlag(grid, "design.auto", row: 1).isEnabled)
      checkFieldFlag(grid, "design.auto", row: 0).performClick(nil)
      precondition(!checkFieldFlag(grid, "design.auto", row: 1).isEnabled)
      precondition(grid.view(atColumn: 1, row: 1, makeIfNecessary: true) === other)
      designer.fields = original
      designer.reload(1)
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

    /// 保存期间分别停在写入、字段回读和定义回读，避免只检查恢复后的最终选区。
    func checkFieldSave(_ ws: Workspace, _ folder: String) {
      guard let node = ws.nodes.first?.children.first, node.kind == "table" else { preconditionFailure() }
      let shape = TableShape(database: "sales", table: node.title, lite: false, view: false)
      let line = 21, count = 48
      func definition(_ length: Int) -> Object {
        let fields = (0..<count).map { "`c\($0)` varchar(\($0 == line ? length : 64)) DEFAULT NULL" }
        let ddl = "CREATE TABLE \(SQL.ident(shape.table)) (\n" + fields.joined(separator: ",\n") + "\n) ENGINE=InnoDB;"
        return ["columns": ["Table", "Create Table"], "rows": [[shape.table, ddl]]]
      }
      func fields(_ length: Int) -> Object {
        let rows: Cells = (0..<count).map { row in
          ["c\(row)", "varchar(\(row == line ? length : 64))", "utf8mb4_bin", "YES", "", NSNull(), "", "", ""]
        }
        return ["columns": ["Field", "Type", "Collation", "Null", "Key", "Default", "Extra", "Privileges", "Comment"],
          "rows": rows]
      }
      let original = ws.schemaSender, measurementBeforeTest = node.measurement
      defer {
        ws.schemaSender = original
        node.resetDetails(in: ws.tree)
        node.measurement = measurementBeforeTest
        SchemaStore.shared.invalidate(ws.profile.executionID)
      }
      var holding = false, length = 64, reads = [String](), writes = [String]()
      var receipt: SchemaStore.Reply?, columns: SchemaStore.Reply?, ddl: SchemaStore.Reply?
      ws.schemaSender = { request, reply in
        switch request.str("op") {
        case "query":
          let sql = request.str("sql")
          reads.append(sql)
          if sql == shape.query(0) {
            if holding { columns = reply } else { reply(.success(fields(length))) }
          } else {
            precondition(sql == shape.query(4), sql)
            if holding { ddl = reply } else { reply(.success(definition(length))) }
          }
        case "start":
          precondition(request.flag("confirmed") && request.str("database") == shape.database)
          writes.append(request.str("sql"))
          reply(.success(["job": "length", "lease": "private"]))
        case "page": receipt = reply
        case "close": reply(.success(true))
        default: preconditionFailure()
        }
      }
      let store = SchemaStore.shared
      store.invalidate(ws.profile.executionID)
      precondition(store.canReuse(in: ws, tab: ws.current!, shape: shape))
      ws.presentStructure(shape)
      guard let sheet = ws.inspector, sheet.acceptsInlineInput else { preconditionFailure() }
      precondition(store.cached(ws.schemaKey(shape, tab: ws.current!), .columns)?.rows.count == count)
      ws.tree.expandItem(node)
      guard let group = node.children.first, group.children.count == count, ws.tree.isItemExpanded(node)
      else { preconditionFailure("Missing expanded fields") }
      let treeColumn = group.children[line], sibling = group.children[line - 1]
      let measurement = TableMeasurement(.exact(17))
      node.measurement = measurement
      let grid = sheet.grid, table = grid.table
      let name = table.column(withIdentifier: .init("0"))
      let size = table.column(withIdentifier: .init("9"))
      func aligned() -> Bool {
        [line - 1, line, line + 1].allSatisfy { row in
          [0, name, size].allSatisfy { column in
            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) else { return false }
            let rect = table.convert(cell.bounds, from: cell)
            let expected = table.frameOfCell(atColumn: column, row: row)
            return abs(rect.minX - expected.minX) <= 1 && abs(rect.width - expected.width) <= 1
          }
        }
      }
      sheet.root.layoutSubtreeIfNeeded()
      table.tableColumns[name].width += 17
      let resizedWidth = table.tableColumns[name].width
      func edit(_ size: Int, finish: Bool = true) {
        sheet.beginInline(line, .length)
        guard let editor = sheet.activeCell?.textField?.currentEditor() as? NSTextView else { preconditionFailure() }
        editor.selectAll(nil)
        editor.insertText(String(size), replacementRange: editor.selectedRange())
        if finish { sheet.activeCell?.finish(cancel: false) }
      }
      edit(128)
      let sql = sheet.text.string
      precondition(sql.uppercased().contains("VARCHAR(128)") && sheet.saveColumns.isEnabled)
      sheet.root.layoutSubtreeIfNeeded()
      sheet.root.displayIfNeeded()
      table.scrollRowToVisible(line + 1)
      sheet.root.layoutSubtreeIfNeeded()
      sheet.root.displayIfNeeded()
      // AppKit applies the user's column resize on the next layout pass.
      precondition(table.tableColumns[name].width == resizedWidth, "SQL preview changed the user-resized column")
      waitForControl { aligned() }
      let number = (table.view(atColumn: 0, row: line, makeIfNecessary: false) as? NSTableCellView)?.textField
      precondition(number.map { $0.bounds.width >= $0.intrinsicContentSize.width } == true)
      let neighbor = table.view(atColumn: name, row: line - 1, makeIfNecessary: true)!
      let position = grid.position, reloads = table.fullReloads
      let treeLoads = ws.tree.fullReloads
      table.changedRows = []
      let generation = ws.refreshID, directory = ws.directory
      reads.removeAll()
      let visible = IndexSet(integersIn: Range(table.rows(in: table.visibleRect))!)
      func checkPaint(_ stage: String, expected: IndexSet = []) {
        guard sheet.paintedFieldRows != nil else { return }
        sheet.panel.visibleWindow?.displayIfNeeded()
        CATransaction.flush()
        let rows = sheet.paintedFieldRows!
        print("QA field paint", stage, "original", rows.intersection(visible).count, "new", rows.subtracting(visible).count)
        precondition(rows.intersection(visible) == expected, "Unexpected field redraw during \(stage)")
        sheet.paintedFieldRows = []
      }
      if ProcessInfo.processInfo.environment["SQLPIER_SCHEMA_BENCH"] == "1" {
        CATransaction.flush()
        sheet.paintedFieldRows = []
        for row in visible {
          table.view(atColumn: name, row: row, makeIfNecessary: true)?.needsDisplay = true
        }
        checkPaint("control", expected: visible)
      }
      let success: Object = ["done": true, "error": NSNull(), "sets": 1, "affected": 0]
      sheet.saveColumns.performClick(nil)
      precondition(receipt != nil && sheet.panel.submitting && !sheet.panel.canSaveWorkPage)
      precondition(table.isEnabled && !table.acceptsGridInput && table.waitingRows == count)
      precondition(sheet.status.stringValue == L("tableChange.running") && !sheet.segment.isEnabled)
      precondition(!sheet.saveColumns.isEnabled && !sheet.tableNote.isEnabled && sheet.panel.closeState == .busy)
      let covered = sheet.root.subviews.contains { $0 is NSVisualEffectView && $0.frame == sheet.root.bounds }
      checkPaint("submit")
      snapshot(sheet.root, "field-saving", folder)
      sheet.paintedFieldRows?.removeAll() // Exclude drawing requested by the snapshot itself.
      precondition(aligned())
      sheet.saveColumnEdits()
      sheet.dismiss()
      precondition(writes == [sql] && reads == [shape.query(4)])
      holding = true
      length = 128
      receipt?(.success(success))
      checkPaint("receipt")
      let keptCount = !sheet.count.stringValue.isEmpty && grid.rows.count == count && !grid.boxView.isHidden
      precondition(columns != nil && !sheet.saveColumns.isEnabled && !sheet.hasInlineChanges)
      precondition(table.isEnabled && !table.acceptsGridInput && table.waitingRows == count)
      columns?(.success(fields(length)))
      checkPaint("columns")
      precondition(ddl != nil && !sheet.copySQL.isEnabled)
      ddl?(.success(definition(length)))
      checkPaint("ddl", expected: [line])
      sheet.paintedFieldRows = nil
      precondition(node.measurement === measurement && node.children.first === group)
      precondition(group.children[line] === treeColumn && treeColumn.detail == "varchar(128)")
      precondition(group.children[line - 1] === sibling && group.columnRows?[line][1] as? String == treeColumn.detail)
      table.layoutSubtreeIfNeeded()
      let retained = table.view(atColumn: name, row: line - 1, makeIfNecessary: true) === neighbor
      let value = table.view(atColumn: size, row: line, makeIfNecessary: true) as? InlineColumnCell
      precondition(sheet.acceptsInlineInput && !sheet.hasInlineChanges && value?.textField?.stringValue == "128")
      precondition(sheet.inlineColumns?.value(line, .length) == "128" && !sheet.inlineSQLValid)
      precondition(writes == [sql] && reads == [shape.query(4), shape.query(0), shape.query(4)])
      precondition(ws.refreshID == generation && ws.directory === directory)
      snapshot(sheet.root, "field-saved", folder)
      precondition(aligned())
      precondition(table.selectedRow == line && position.widths == grid.position.widths && position.point == grid.position.point)
      print("QA field length save: veil", covered, "count kept", keptCount, "full reloads", table.fullReloads - reloads,
        "tree reloads", ws.tree.fullReloads - treeLoads, "row reloads", table.changedRows?.count ?? -1,
        "neighbor retained", retained, "writes", writes.count, "reads", reads.count)
      precondition(!covered && keptCount && table.fullReloads == reloads && retained)
      precondition(ws.tree.fullReloads == treeLoads && table.changedRows == [line])
      table.changedRows = nil
      precondition(sheet.panel.visibleWindow?.firstResponder === table)
      ws.tree.collapseItem(node)
      // Revert without rebuilding, then apply a second change with DDL first.
      holding = false
      edit(130)
      sheet.revertSelectedColumn()
      precondition(!sheet.hasInlineChanges && sheet.inlineColumns?.value(line, .length) == "128")
      edit(192, finish: false)
      precondition(sheet.activeCell?.textField?.currentEditor() != nil && sheet.panel.canSaveWorkPage)
      table.changedRows = []
      sheet.panel.saveWorkPage()
      precondition(writes.count == 2 && writes.last?.uppercased().contains("VARCHAR(192)") == true)
      precondition(sheet.panel.submitting && sheet.activeCell == nil)
      precondition(table.changedRows == [line] && table.fullReloads == reloads)
      table.changedRows = nil
      holding = true
      length = 192
      receipt?(.success(success))
      // Cells first requested during readback must still be editable afterwards.
      table.scrollRowToVisible(count - 1)
      table.layoutSubtreeIfNeeded()
      let scrolled = grid.position
      let last = table.view(atColumn: size, row: count - 1, makeIfNecessary: true) as? InlineColumnCell
      precondition(last?.textField?.stringValue == "64" && !sheet.acceptsInlineInput)
      ddl?(.success(definition(length)))
      precondition(!sheet.acceptsInlineInput && !sheet.hasInlineChanges)
      columns?(.success(fields(length)))
      precondition(sheet.acceptsInlineInput && sheet.inlineColumns?.value(line, .length) == "192")
      precondition(table.fullReloads == reloads && table.selectedRow == line)
      precondition(scrolled.point == grid.position.point && scrolled.point != position.point)
      sheet.beginInline(count - 1, .length)
      precondition(sheet.activeCell?.textField?.currentEditor() != nil)
      sheet.activeCell?.finish(cancel: true)
      holding = false
      edit(240)
      sheet.saveColumnEdits()
      holding = true
      length = 240
      receipt?(.success(success))
      columns?(.failure(PierError("offline")))
      ddl?(.success(definition(length)))
      sheet.saveColumnEdits()
      precondition(writes.count == 3 && !sheet.ready && !sheet.hasInlineChanges && !sheet.saveColumns.isEnabled)
      precondition(sheet.status.stringValue.contains("offline") && !table.acceptsGridInput && table.fullReloads == reloads)
      precondition(sheet.status.stringValue.contains(L("structure.savedReadFailed")))
      holding = false
      sheet.refresh()
      precondition(sheet.acceptsInlineInput && sheet.inlineColumns?.value(line, .length) == "240")
      precondition(writes.count == 3)
      edit(255)
      sheet.saveColumnEdits()
      holding = true
      length = 255
      let beforeFailure = table.fullReloads
      receipt?(.success(success))
      ddl?(.failure(PierError("definition unavailable")))
      columns?(.success(fields(length)))
      precondition(!sheet.ready && !sheet.hasInlineChanges && !sheet.copySQL.isEnabled && !sheet.saveColumns.isEnabled)
      precondition(!table.acceptsGridInput && !grid.boxView.isHidden && table.fullReloads == beforeFailure)
      precondition(sheet.status.stringValue.contains(L("structure.savedReadFailed")))
      sheet.panel.saveWorkPage()
      holding = false
      sheet.refresh()
      precondition(writes.count == 4 && sheet.acceptsInlineInput && sheet.inlineColumns?.value(line, .length) == "255")
      edit(512)
      sheet.panel.saveWorkPage()
      receipt?(.success(["done": true, "error": "connection lost", "sessionLost": true, "sets": 0] as Object))
      precondition(ws.tableWrite == nil && sheet.panel.showingReceipt && !sheet.panel.submitting)
      precondition(!sheet.panel.canSaveWorkPage && !sheet.acceptsInlineInput)
      sheet.panel.saveWorkPage()
      sheet.saveColumnEdits()
      precondition(writes.count == 5 && ws.refreshID == generation && ws.directory === directory)
      ws.closeCurrent()
      precondition(!sheet.panel.presented)
    }

    /// Use the actual editors, save buttons and alerts, changing the returned
    /// metadata only after a successful receipt. No SQL leaves this fixture.
    func checkRelatedSaves(_ ws: Workspace) {
      guard let node = ws.nodes.first?.children.first, node.kind == "table" else { preconditionFailure() }
      let shape = TableShape(database: "sales", table: node.title, lite: false, view: false)
      let sender = ws.schemaSender, catalog = ws.catalogSender
      defer { ws.schemaSender = sender; ws.catalogSender = catalog }
      var index = "", relation = "", comment = "Initial", note = true
      var pendingIndex: (() -> Void)?
      var receipt: SchemaStore.Reply?, options: SchemaStore.Reply?
      var writes = [String](), reads = [String]()
      let generation = ws.refreshID, directory = ws.directory
      func definition() -> String {
        var parts = ["`id` int NOT NULL", "`parent_id` int DEFAULT NULL"]
        if note { parts.append("`note` varchar(64) DEFAULT NULL") }
        parts.append("PRIMARY KEY (`id`)")
        if !index.isEmpty { parts.append("KEY `\(index)` (`parent_id`)") }
        if !relation.isEmpty { parts.append("CONSTRAINT `\(relation)` FOREIGN KEY (`parent_id`) REFERENCES `parent` (`id`)") }
        return "CREATE TABLE \(SQL.ident(shape.table)) (\n  " + parts.joined(separator: ",\n  ") + "\n) ENGINE=InnoDB COMMENT='\(comment)';"
      }
      ws.schemaSender = { frame, done in
        switch frame.str("op") {
        case "query":
          let sql = frame.str("sql")
          reads.append(sql)
          switch sql {
          case shape.query(0), ws.columnSQL(shape.table):
            var rows: Cells = [
              ["id", "int", NSNull(), "NO", "PRI", NSNull(), "", "", ""],
              ["parent_id", "int", NSNull(), "YES", index.isEmpty ? "" : "MUL", NSNull(), "", "", ""],
            ]
            if note { rows.append(["note", "varchar(64)", "utf8mb4_bin", "YES", "", NSNull(), "", "", ""]) }
            if sql == shape.query(0) {
              done(.success(["columns": ["Field", "Type", "Collation", "Null", "Key", "Default", "Extra", "Privileges", "Comment"],
                "rows": rows] as Object))
            } else {
              done(.success(["columns": ["Field", "Type", "Null", "Key", "Default", "Extra"],
                "rows": rows.map { row in [0, 1, 3, 4, 5, 6].map { row[$0] } }] as Object))
            }
          case shape.query(1):
            var rows = [["PRIMARY", "id", "0", "1", "BTREE", "A"]]
            if !index.isEmpty { rows.append([index, "parent_id", "1", "1", "BTREE", "A"]) }
            let data: Object = ["columns": ["Key_name", "Column_name", "Non_unique", "Seq_in_index", "Index_type", "Collation"],
              "rows": rows]
            if writes.count == 1 {
              precondition(pendingIndex == nil)
              pendingIndex = { done(.success(data)) }
            } else { done(.success(data)) }
          case shape.query(2):
            let rows = relation.isEmpty ? [] : [[relation, "parent_id", "parent", "id"]]
            done(.success(["columns": ["name", "column", "parent", "reference"], "rows": rows] as Object))
          case shape.query(3):
            done(.success(["columns": ["name", "timing", "event", "statement"], "rows": Cells()] as Object))
          case shape.query(4): done(.success(["columns": ["Table", "Create Table"], "rows": [[shape.table, definition()]]] as Object))
          case ws.columnSQL("parent"): done(.success(["rows": [["id"]]]))
          default: preconditionFailure(sql)
          }
        case "start":
          precondition(frame.str("database") == shape.database && frame.flag("confirmed"))
          writes.append(frame.str("sql"))
          done(.success(["job": "structure", "lease": "private"]))
        case "page": receipt = done
        case "close": done(.success(true))
        default: preconditionFailure()
        }
      }
      func values() -> Object { ["rows": [["InnoDB", "utf8mb4", "utf8mb4_bin", "DYNAMIC", "12", comment, ""]]] }
      let server = sampleCatalogRows()
      ws.catalogSender = { request, done in
        switch request.str("sql") {
        case MySQLCatalog.query("sales"): done(.success(["rows": server]))
        case TableOptions.query(shape):
          if comment == "Initial" { done(.success(values())) } else { options = done }
        default: preconditionFailure()
        }
      }
      ws.presentStructure(shape)
      let sheet = ws.inspector!, fields = sheet.grid.table, initial = fields.fullReloads
      func section(_ page: Int) {
        sheet.segment.selectedSegment = page
        sheet.selectSection()
        precondition(sheet.ready && sheet.page == page)
      }
      func finish(_ expected: String) {
        guard let done = receipt else { preconditionFailure(expected) }
        receipt = nil
        precondition(writes.last?.contains(expected) == true && sheet.panel.submitting)
        precondition(!sheet.panel.canSaveWorkPage && sheet.writeHint.stringValue == L("tableChange.running"))
        precondition(sheet.panel.toolContent?.subviews.contains { $0 is NSVisualEffectView } == false)
        reads.removeAll()
        done(.success(["done": true, "error": NSNull(), "sets": 1, "affected": 0] as Object))
        precondition(!sheet.panel.submitting && sheet.panel.toolContent === sheet.root)
        if writes.count == 1 {
          precondition(pendingIndex != nil && !sheet.ready && !sheet.grid.table.acceptsGridInput)
          pendingIndex?()
          pendingIndex = nil
        }
        precondition(ws.refreshID == generation && ws.directory === directory)
        var expectedReads = sheet.page < 4 ? [shape.query(sheet.page), shape.query(4)] : [shape.query(4)]
        if ws.tree.isItemExpanded(node) { expectedReads.append(ws.columnSQL(shape.table)) }
        precondition(reads == expectedReads)
      }
      let normalCatalog = ws.catalogSender
      var delayedCatalog: SchemaStore.Reply?
      ws.catalogSender = { _, done in delayedCatalog = done }
      sheet.definition("note", "varchar(64) DEFAULT NULL")
      guard let column = sheet.columnDesigner, let delayedCatalog else { preconditionFailure() }
      column.type.stringValue = "varchar(80)"
      column.refresh()
      precondition(column.apply.isEnabled)
      sheet.panel.setSubmitting(L("tableChange.running"))
      delayedCatalog(.success(["rows": server]))
      precondition(!column.apply.isEnabled && !column.encoding.charset.isEnabled)
      precondition(column.message.stringValue == L("tableChange.running"))
      sheet.panel.setSubmitting(nil)
      precondition(column.encoding.charset.isEnabled && column.apply.isEnabled && column.type.stringValue == "varchar(80)")
      column.back()
      ws.catalogSender = normalCatalog
      section(1)
      let keys = sheet.grid.table, keyReloads = keys.fullReloads
      ws.tree.expandItem(node)
      guard let indexes = node.children.first(where: { $0.kind == "indexes" }) else { preconditionFailure() }
      ws.tree.expandItem(indexes)
      precondition(indexes.children.map(\.title) == ["PRIMARY"] && ws.tree.isItemExpanded(indexes))
      let treeLoads = ws.tree.fullReloads
      sheet.addField()
      guard let designer = sheet.indexDesigner else { preconditionFailure() }
      designer.name.stringValue = "idx_parent"
      // A viewport change may create new editors while the request is in flight.
      designer.left.selectRowIndexes([0, 1, 2], byExtendingSelection: false)
      designer.includeRows()
      let right = designer.right, height = designer.selected.frame.height
      designer.selected.frame.size.height = 57
      right.scrollRowToVisible(0)
      func order(_ row: Int) -> NSPopUpButton {
        right.view(atColumn: right.column(withIdentifier: .init("index.direction")),
                   row: row, makeIfNecessary: true) as! NSPopUpButton
      }
      let firstOrder = order(0)
      precondition(firstOrder.isEnabled)
      sheet.panel.setSubmitting(L("tableChange.running"))
      precondition(!firstOrder.isEnabled)
      right.scrollRowToVisible(2)
      let prefix = (right.view(atColumn: right.column(withIdentifier: .init("index.prefix")),
                              row: 2, makeIfNecessary: true) as! InlineFieldCell).textField!
      let lastOrder = order(2)
      precondition(!prefix.isEnabled && !lastOrder.isEnabled)
      sheet.panel.setSubmitting(nil)
      precondition(prefix.isEnabled && lastOrder.isEnabled)
      designer.selected.frame.size.height = height
      right.selectAll(nil)
      designer.excludeRows()
      designer.left.selectRowIndexes([1], byExtendingSelection: false)
      designer.includeRows()
      let direction = order(0)
      designer.apply.performClick(nil)
      precondition(!designer.name.isEnabled && !designer.apply.isEnabled && !direction.isEnabled)
      index = "idx_parent"
      finish("CREATE INDEX `idx_parent`")
      precondition(indexes.children.map(\.title) == ["PRIMARY", index])
      precondition(keys.fullReloads == keyReloads && keys.numberOfRows == 2 && fields.fullReloads == initial)
      keys.selectRowIndexes([1], byExtendingSelection: false)
      sheet.editField()
      guard let edit = sheet.indexDesigner else { preconditionFailure() }
      edit.name.stringValue = "idx_parent_new"
      edit.refresh()
      edit.apply.performClick(nil)
      index = "idx_parent_new"
      finish("ADD INDEX `idx_parent_new`")
      precondition(indexes.children.map(\.title) == ["PRIMARY", index] && ws.tree.fullReloads == treeLoads)
      ws.tree.collapseItem(node, collapseChildren: true)
      precondition(keys.fullReloads == keyReloads && sheet.grid.rows[1][0] as? String == index && sheet.selectionName == index)
      section(2)
      let references = sheet.grid.table, referenceReloads = references.fullReloads
      sheet.preselect = "parent_id"
      sheet.addField()
      guard let fk = sheet.foreignEditor else { preconditionFailure() }
      fk.name.stringValue = "fk_parent"
      fk.parent.stringValue = "parent"
      _ = fk.parent.sendAction(fk.parent.action, to: fk.parent.target)
      fk.refresh()
      let addPair = fk.root.subviews.compactMap { $0 as? NSButton }.first { $0.title == L("design.addMapping") }!
      precondition(addPair.isEnabled)
      fk.apply.performClick(nil)
      fk.root.frame.size.width += 20
      fk.layout()
      fk.refresh()
      precondition(!addPair.isEnabled && !fk.apply.isEnabled && fk.model.pairs.count == 1)
      relation = "fk_parent"
      finish("ADD CONSTRAINT `fk_parent`")
      precondition(addPair.isEnabled)
      precondition(references.numberOfRows == 1 && references.fullReloads == referenceReloads)
      references.selectRowIndexes([0], byExtendingSelection: false)
      respondToAlert(true)
      sheet.dropField()
      relation = ""
      finish("DROP FOREIGN KEY `fk_parent`")
      precondition(references.numberOfRows == 0 && references.fullReloads == referenceReloads)
      section(1)
      keys.selectRowIndexes([1], byExtendingSelection: false)
      let beforeDrop = keys.fullReloads
      respondToAlert(true)
      sheet.dropField()
      index = ""
      finish("DROP INDEX `idx_parent_new`")
      precondition(keys.numberOfRows == 1 && keys.fullReloads == beforeDrop)
      section(TableSections.optionsPage)
      let form = sheet.tableOptions!
      form.options.comment.stringValue = "Revised"
      form.refresh()
      form.apply.performClick(nil)
      comment = "Revised"
      finish("COMMENT=")
      precondition(options != nil && !form.area.isHidden && !form.apply.isEnabled && !form.dirty)
      precondition(!form.options.comment.isEnabled && form.options.comment.stringValue == comment)
      options?(.success(values()))
      precondition(sheet.ready && form.options.comment.isEnabled && form.options.original?.comment == comment)
      precondition(fields.fullReloads == initial)
      section(0)
      fields.selectRowIndexes([2], byExtendingSelection: false)
      let before = fields.fullReloads
      respondToAlert(false)
      sheet.dropField()
      precondition(writes.count == 6 && receipt == nil && sheet.selectionName == "note")
      respondToAlert(true)
      sheet.dropField()
      note = false
      finish("DROP COLUMN `note`")
      precondition(writes.count == 7 && fields.fullReloads == before && fields.numberOfRows == 2)
      precondition(sheet.inlineColumns?.names == ["id", "parent_id"] && sheet.selectionName == nil)
      // Trigger creation opens an SQL draft. It must never enter the direct save path.
      section(3)
      let source = ws.current
      sheet.add.performClick(nil)
      guard let trigger = ws.activeTool, trigger.workKind == .object,
        let name = trigger.preferredFocus as? NSTextField, let input = name.currentEditor() as? NSTextView
      else { preconditionFailure() }
      input.insertText("trg_tickets", replacementRange: input.selectedRange())
      guard let sql = trigger.draftSQL?(), sql.contains("CREATE TRIGGER"), sql.contains(shape.target),
        trigger.canSaveWorkPage else { preconditionFailure() }
      trigger.saveWorkPage()
      precondition(ws.current !== source && ws.current?.editor.string.hasSuffix(sql) == true)
      precondition(ws.current?.job.isEmpty == true && writes.count == 7 && ws.refreshID == generation)
      ws.showTool(sheet.panel)
      sheet.dismiss()
      print("QA: index add/replace/drop, foreign add/drop, table comment, column cancel/drop and hidden grids OK")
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
      var metadata: Object = [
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
            let old = metadata.rows
            var title = old[1]
            title[8] = "New column"
            metadata["rows"] = [old[0], old[2], title]
            latest = """
              CREATE TABLE `records` (
                `id` bigint unsigned NOT NULL AUTO_INCREMENT,
                `amount` decimal(8,2) NOT NULL DEFAULT 0.00,
                `title` varchar(80) DEFAULT NULL COMMENT 'New column',
                PRIMARY KEY (`id`)
              ) ENGINE=InnoDB COMMENT='Changed again';
              """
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
      section(4)
      latest = definition.replacingOccurrences(of: "COMMENT='A'", with: "COMMENT='B'")
      sheet.invalidateDDL(afterAlter: true)
      precondition(sheet.ready && sheet.text.string == latest)
      precondition(options.dirty && options.options.comment.stringValue == "C")
      precondition(options.baseline == definition && starts.isEmpty)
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
      delay = true
      sheet.saveColumnEdits()
      precondition(pending != nil && sheet.draftCheck != nil)
      sheet.invalidateDDL()
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      sheet.copyDefinition(to: board)
      precondition(board.string(forType: .string) == definition && sheet.analysisSections.isEmpty)
      pending?(.success(["rows": [[shape.table, latest]]]))
      pending = nil
      delay = false
      precondition(sheet.draftCheck == nil && starts.isEmpty && sheet.hasInlineChanges && sheet.saveColumns.isEnabled)
      sheet.saveColumnEdits()
      precondition(starts == [preview] && !sheet.panel.submitting && sheet.hasInlineChanges)
      reject = false
      let generation = ws.refreshID, directory = ws.directory
      let reloads = sheet.grid.table.fullReloads
      sheet.saveColumnEdits()
      precondition(starts == [preview, preview] && !sheet.hasInlineChanges && !sheet.acceptsInlineInput)
      precondition(ws.refreshID == generation && ws.directory === directory)
      precondition(sheet.selectionName == "title")
      precondition(pending != nil && !sheet.copySQL.isEnabled)
      pending?(.success(["rows": [[shape.table, latest]]]))
      precondition(sheet.copySQL.isEnabled && sheet.acceptsInlineInput)
      precondition(sheet.grid.table.fullReloads == reloads && sheet.grid.table.selectedRow == 2)
      precondition(sheet.originalComment == "Changed again" && sheet.inlineColumns?.value(2, .comment) == "New column")
      precondition(sheet.sourceRow(2) == 2 && sheet.selectionName == "title")
      for page in [0, 1] {
        if page != sheet.page { section(page) }
        precondition(!sheet.analysisSections.isEmpty && sheet.ready)
        let baseline = sheet.ddl
        latest = baseline.replacingOccurrences(of: "varchar(\(80 + page))", with: "varchar(\(81 + page))")
        precondition(latest != baseline)
        SchemaStore.shared.invalidate(ws.profile.executionID)
        sheet.invalidateDDL(afterAlter: true)
        precondition(sheet.analysisSections.isEmpty && sheet.copySQL.isEnabled)
        pending = nil
        delay = true
        sheet.copyDefinition(to: board)
        precondition(pending != nil)
        QueryPane.publishText("newer clipboard", to: board)
        pending?(.success(["rows": [[shape.table, latest]]]))
        precondition(board.string(forType: .string) == "newer clipboard")
        pending = nil
        delay = false
        sheet.copyDefinition(to: board)
        precondition(board.string(forType: .string) == latest && sheet.ddl == baseline)
      }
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
