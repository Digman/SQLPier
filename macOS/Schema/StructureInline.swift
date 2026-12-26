import AppKit

extension Structure {
  var changedComment: String? {
    guard page == 0, let originalComment, !SQL.sameName(originalComment, tableNote.stringValue) else { return nil }
    return tableNote.stringValue
  }
  var hasInlineChanges: Bool { inlineColumns?.hasChanges == true || changedComment != nil }

  var acceptsInlineInput: Bool {
    guard let ws = workspace, attached, ws.owner?.active === ws,
      ws.profile.num("revision") == profileRevision, SQL.sameName(ws.database, shape.database)
    else { return false }
    return (panel.surface == nil || ws.activeTool === panel) && writable && ready && page == 0
      && panel.toolContent === root && !loadingFields && !panel.submitting && !panel.showingReceipt
      && inlineColumns != nil
  }

  func sourceRow(_ line: Int) -> Int {
    guard let batch = inlineColumns, batch.order.indices.contains(line) else { return line }
    return batch.order[line]
  }

  func prepareInline() {
    guard page == 0, ready, !ddl.isEmpty, inlineColumns == nil else { return }
    if hasOptions {
      originalComment = TableComment.read(ddl)
      tableNote.stringValue = originalComment ?? ""
      tableNote.toolTip = L(originalComment == nil ? "design.commentUnavailable" : "design.commentHelp")
    }
    guard writable else { return }
    if let options = tableOptions, options.dirty {
      guard let baseline = options.baseline, TableShape.sameDDL(baseline, ddl) else {
        describe(L("design.stale"), error: true)
        return
      }
      guard !options.otherChanges, let old = options.options.original, SQL.sameName(originalComment, old.comment) else {
        describe(L("design.optionsPending"), error: true)
        return
      }
      tableNote.stringValue = options.options.comment.stringValue
    }
    let reused = savedInline != nil
    inlineColumns = savedInline ?? InlineColumns(shape, rows: columnDetails, ddl: ddl, sqliteVersion: sqliteVersion)
    savedInline = nil
    guard let batch = inlineColumns else {
      describe(L("inline.noDDL"), error: true)
      rename.isEnabled = false
      return
    }
    if let server = tableOptions?.options.server { batch.catalog = server }
    if advanced.selected { loadAdvancedFields() }
    tableNote.isEnabled = hasOptions && originalComment != nil
    if !reused {
      let selected = grid.table.selectedRowIndexes
      grid.table.reloadData()
      if !selected.isEmpty { grid.table.selectRowIndexes(selected, byExtendingSelection: false) }
    }
    selectionChanged()
    if hasInlineChanges { inlineChanged(); return }
    if columns.isEmpty || grid.table.selectedRow < 0 { return }
    describe(L(shape.lite ? "inline.lite" : "inline.hint"))
    if let expected = renameWhenReady {
      renameWhenReady = nil
      guard SQL.sameName(selectionName, expected) else {
        describe(L("structure.changed"), error: true)
        return
      }
      beginInline(grid.table.selectedRow, .name)
    }
  }

  func controlTextDidChange(_ notification: Notification) {
    guard notification.object as? NSTextField === tableNote, acceptsInlineInput else { return }
    if let options = tableOptions, !options.otherChanges, let old = options.options.original,
      SQL.sameName(originalComment, old.comment), let baseline = options.baseline, TableShape.sameDDL(baseline, ddl) {
      options.options.comment.stringValue = tableNote.stringValue
    }
    inlineChanged()
  }

  func refreshFieldOrder(select line: Int?) {
    guard let batch = inlineColumns else { return }
    grid.rows = batch.order.map { fieldRow(columnDetails[$0]) }
    grid.table.reloadData()
    if let line, batch.order.indices.contains(line) {
      grid.table.selectRowIndexes([line], byExtendingSelection: false)
      grid.table.scrollRowToVisible(line)
    }
  }

  func fieldRow(_ values: [Any]) -> [Any] {
    guard hasOptions, writable, values.count == 9 else { return values }
    // 保留 SHOW FULL COLUMNS 的原始九列；扩展列不参与元数据和 SQL 身份判断。
    return values + Array(repeating: "", count: 7)
  }

  func toggleAdvanced() {
    guard page == 0, hasOptions, !panel.submitting else { return }
    activeCell?.finish(cancel: false)
    advanced.selected.toggle()
    applyFieldVisibility()
    let first = grid.table.column(withIdentifier: .init(writable ? "13" : "2"))
    if first >= 0 { grid.table.scrollColumnToVisible(advanced.selected ? first : 0) }
    if advanced.selected { loadAdvancedFields() }
  }

  private func loadAdvancedFields() {
    guard let batch = inlineColumns, batch.catalog == nil, let ws = workspace else { return }
    fieldReader.load(ws) { [weak self, weak batch] result in
      guard let self, let batch, self.inlineColumns === batch, self.page == 0 else { return }
      do {
        batch.catalog = try result.get().0
        let columns = self.grid.table.tableColumns.indices.filter { i in
          [.charset, .collation, .binary].contains(self.fieldAt(i))
        }
        self.grid.table.reloadData(forRowIndexes: IndexSet(batch.order.indices), columnIndexes: IndexSet(columns))
      } catch { self.describe(error.localizedDescription, error: true) }
    }
  }

  func applyFieldVisibility() {
    for column in grid.table.tableColumns {
      guard let index = Int(column.identifier.rawValue) else { continue }
      if index == 2 || index == 7 || index >= 11 { column.isHidden = !advanced.selected }
    }
  }

  func inlineCell(row: Int, index: Int, title: String) -> NSView? {
    guard page == 0, let batch = inlineColumns, batch.order.indices.contains(row),
      let field = InlineColumns.Field.forColumn(index, lite: shape.lite) else { return nil }
    let id = batch.order[row]
    if field == .charset || field == .collation {
      let value = batch.value(id, field)
      let fallback = L(field == .charset ? "options.table" : "options.auto")
      let button = FieldChoice(value.isEmpty ? fallback : value, label: title)
      button.isEnabled = batch.supports(id, field)
      button.choices = { [weak batch] in
        guard let batch, let server = batch.catalog else { return [] }
        let values = field == .charset ? server.charsets : (server.collations[batch.value(id, .charset)] ?? [])
        return [(fallback, "")] + values.map { ($0, $0) }
      }
      button.changed = { [weak self, weak batch] choice in
        guard let self, let batch, self.inlineColumns === batch, self.acceptsInlineInput,
          self.draftCheck == nil, self.sourceRow(row) == id, batch.set(id, field, choice) else { return }
        self.reloadProperties(row)
        self.inlineChanged()
      }
      return button
    }
    let editable = batch.supports(id, field)
    // ZEROFILL 隐含的 UNSIGNED 仍须显示，但不能独立取消。
    guard editable || (field == .unsigned && batch.supports(id, .zerofill)) else { return nil }
    return InlineColumnCell(self, row, field, title: title, editable: editable)
  }

  func reloadProperties(_ row: Int, except field: InlineColumns.Field? = nil) {
    guard page == 0, grid.rows.indices.contains(row) else { return }
    let columns = grid.table.tableColumns.indices.filter { i in
      !grid.table.tableColumns[i].isHidden && (field == nil || fieldAt(i) != field)
    }
    grid.table.reloadData(forRowIndexes: [row], columnIndexes: IndexSet(columns))
  }

  func fieldAt(_ column: Int) -> InlineColumns.Field? {
    guard page == 0, grid.table.tableColumns.indices.contains(column),
      let i = Int(grid.table.tableColumns[column].identifier.rawValue)
    else { return nil }
    return .forColumn(i, lite: shape.lite)
  }

  func beginInline(_ row: Int, _ field: InlineColumns.Field?) {
    guard writable, page == 0, ready, grid.rows.indices.contains(row), draftCheck == nil else { return }
    guard acceptsInlineInput, let batch = inlineColumns else {
      describe(L(tableOptions?.dirty == true ? "design.optionsPending" : "inline.noDDL"), error: true)
      return
    }
    guard let field, batch.supports(sourceRow(row), field) else {
      let message: String
      if shape.lite && (field == .type || field == .defaultValue) {
        message = "inline.rebuild"
      } else if !shape.lite && field != nil && field != .nullable {
        message = "inline.advanced"
      } else { message = "inline.bound" }
      describe(L(message))
      return
    }
    let table = grid.table
    let column = table.column(withIdentifier: .init(String(field.index(lite: shape.lite))))
    guard column >= 0 else { return }
    activeCell?.finish(cancel: false)
    table.selectRowIndexes([row], byExtendingSelection: false)
    table.scrollRowToVisible(row)
    table.scrollColumnToVisible(column)
    table.layoutSubtreeIfNeeded()
    let cell = table.view(atColumn: column, row: row, makeIfNecessary: true)
    if let choice = cell as? FieldChoice { choice.performClick(nil) }
    else { (cell as? InlineColumnCell)?.begin() }
  }

  func advanceInline(row: Int, field: InlineColumns.Field, direction: Int) {
    guard let batch = inlineColumns else { return }
    let fields = grid.table.tableColumns.indices.filter { !grid.table.tableColumns[$0].isHidden }.compactMap(fieldAt).filter {
      !$0.toggle && $0 != .charset && $0 != .collation
    }
    guard let position = fields.firstIndex(of: field) else { return }
    var i = row * fields.count + position + direction
    while i >= 0 && i < batch.names.count * fields.count {
      let next = fields[i % fields.count]
      let line = i / fields.count
      if batch.supports(sourceRow(line), next) {
        beginInline(line, next)
        return
      }
      i += direction
    }
  }

  func inlineChanged() {
    guard let batch = inlineColumns, page == 0 else { return }
    let dirty = hasInlineChanges
    for button in [revertColumn, revertColumns, saveColumns, showColumnSQL] { button.isHidden = !dirty }
    if !dirty && !sqlBox.isHidden { displayColumnSQL(false) }
    for button in [add, drop, rename] { button.isHidden = dirty || !writable }
    edit.isHidden = dirty || shape.lite || !writable
    for button in [moveUp, moveDown] { button.isHidden = shape.lite || !writable }
    copySQL.isHidden = dirty
    layoutActions()
    reload.isEnabled = !dirty
    add.isEnabled = !dirty && ready && writable && !loadingFields
    text.cancelRefresh()
    inlineSQLValid = false
    copyPreview.isEnabled = false
    locateError.isHidden = true
    if !dirty {
      text.showSQL("", lite: shape.lite)
      describe(L(shape.lite ? "inline.lite" : "inline.hint"))
    } else if (activeCell != nil || tableNote.currentEditor() != nil) && batch.count >= 64 {
      text.deferRefresh { [weak self, weak batch] in
        guard let self, let batch, self.inlineColumns === batch, self.draftCheck == nil else { return }
        self.refreshColumnSQL(batch)
        self.selectionChanged()
      }
    } else { refreshColumnSQL(batch) }
    selectionChanged()
  }

  private func refreshColumnSQL(_ batch: InlineColumns) {
    do {
      let sql = try batch.sql(tableComment: changedComment)
      inlineSQLValid = true
      copyPreview.isEnabled = true
      if !sqlBox.isHidden { text.showSQL(sql, lite: shape.lite) }
      if batch.count == 0 { describe(L("design.commentOnly")) }
      else { describe(L(changedComment == nil ? "inline.pending" : "design.commentBoth", ["n": String(batch.count)])) }
    } catch {
      inlineSQLValid = false
      copyPreview.isEnabled = false
      locateError.isHidden = batch.invalidRow == nil && changedComment == nil
      text.showSQL("", lite: shape.lite)
      if let id = batch.invalidRow, let row = batch.order.firstIndex(of: id) {
        describe(L("design.atRow", ["row": String(row + 1), "error": error.localizedDescription]), error: true)
      } else { describe(error.localizedDescription, error: true) }
    }
  }

  func mayLeaveColumns() -> Bool {
    activeCell?.finish(cancel: false)
    guard !hasInlineChanges else {
      inlineChanged()
      if inlineSQLValid { status.textColor = .systemOrange }
      return false
    }
    return true
  }

  func revertInline(row: Int?, field: InlineColumns.Field? = nil) {
    guard acceptsInlineInput, let batch = inlineColumns, draftCheck == nil else { return }
    activeCell?.finish(cancel: false)
    panel.focus(grid.table)
    let id = row.map(sourceRow)
    if let id, let field { batch.revertCell(id, field) }
    else { batch.revert(id) }
    if row == nil, let originalComment {
      tableNote.stringValue = originalComment
      if let options = tableOptions, let old = options.options.original, !options.otherChanges {
        options.options.comment.stringValue = old.comment
      }
    }
    refreshFieldOrder(select: id.flatMap { batch.order.firstIndex(of: $0) } ?? grid.table.selectedRow)
    inlineChanged()
  }

  @objc func revertSelectedColumn() {
    let row = grid.table.selectedRow
    if row >= 0 { revertInline(row: row) }
  }
  @objc func revertAllColumns() { revertInline(row: nil) }

  @objc func toggleColumnSQL() {
    activeCell?.finish(cancel: false)
    guard let batch = inlineColumns, hasInlineChanges, draftCheck == nil else { return }
    displayColumnSQL(sqlBox.isHidden)
    if !sqlBox.isHidden {
      refreshColumnSQL(batch)
      text.scrollToBeginningOfDocument(nil)
    }
  }

  private func displayColumnSQL(_ show: Bool) {
    sqlBox.isHidden = !show
    showColumnSQL.title = L(show ? "inline.hideSQL" : "index.preview")
    text.setAccessibilityLabel(L("index.preview"))
    layout()
    if grid.table.selectedRow >= 0 { grid.table.scrollRowToVisible(grid.table.selectedRow) }
  }

  @objc func saveColumnEdits() {
    activeCell?.finish(cancel: false)
    guard let batch = inlineColumns, acceptsInlineInput, hasInlineChanges, draftCheck == nil,
      tableOptions?.otherChanges != true, panel.focus(nil) else { return }
    do {
      let comment = changedComment
      let sql = try batch.sql(tableComment: comment)
      let snapshot = batch.generation
      recheckDefinition(baseline: batch.baseline) { owner in
        guard owner.acceptsInlineInput, owner.inlineColumns === batch,
          snapshot == batch.generation, owner.activeCell == nil, owner.tableNote.currentEditor() == nil,
          SQL.sameName(try? batch.sql(tableComment: owner.changedComment), sql)
        else {
          owner.describe(L("inline.newer"), error: true)
          return
        }
        owner.saveStructure(sql, applyingColumns: true)
      }
    } catch { describe(error.localizedDescription, error: true) }
  }
}
