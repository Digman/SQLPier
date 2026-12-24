import AppKit

extension Structure {
  var hasInlineChanges: Bool { inlineColumns?.hasChanges == true }

  var acceptsInlineInput: Bool {
    guard let ws = workspace, attached, ws.owner?.active === ws,
      ws.profile.num("revision") == profileRevision, SQL.sameName(ws.database, shape.database)
    else { return false }
    return writable && ready && page == 0 && panel.contentView === root && !loadingFields
      && inlineColumns != nil
  }

  func prepareInline() {
    guard writable, page == 0, ready, !ddl.isEmpty, inlineColumns == nil else { return }
    inlineColumns = InlineColumns(shape, rows: grid.rows, ddl: ddl, sqliteVersion: sqliteVersion)
    guard inlineColumns != nil else {
      describe(L("inline.noDDL"), error: true)
      rename.isEnabled = false
      return
    }
    let selected = grid.table.selectedRowIndexes
    grid.table.reloadData()
    if !selected.isEmpty { grid.table.selectRowIndexes(selected, byExtendingSelection: false) }
    selectionChanged()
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

  func inlineCell(row: Int, index: Int, title: String) -> NSView? {
    guard page == 0, let batch = inlineColumns,
      let field = InlineColumns.Field.forColumn(index, lite: shape.lite),
      batch.supports(row, field)
    else { return nil }
    return InlineColumnCell(self, row, field, title: title)
  }

  func fieldAt(_ column: Int) -> InlineColumns.Field? {
    guard page == 0, grid.table.tableColumns.indices.contains(column),
      let i = Int(grid.table.tableColumns[column].identifier.rawValue)
    else { return nil }
    return .forColumn(i, lite: shape.lite)
  }

  func beginInline(_ row: Int, _ field: InlineColumns.Field?) {
    guard writable, page == 0, ready, grid.rows.indices.contains(row), draftCheck == nil else {
      return
    }
    guard acceptsInlineInput, let batch = inlineColumns else {
      describe(L("inline.noDDL"), error: true)
      return
    }
    guard let field, batch.supports(row, field) else {
      let message: String
      if shape.lite && (field == .type || field == .defaultValue) {
        message = "inline.rebuild"
      } else if !shape.lite && field != nil && field != .nullable {
        message = "inline.advanced"
      } else {
        message = "inline.bound"
      }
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
    (table.view(atColumn: column, row: row, makeIfNecessary: true) as? InlineColumnCell)?.begin()
  }

  func advanceInline(row: Int, field: InlineColumns.Field, direction: Int) {
    guard let batch = inlineColumns else { return }
    // Tab navigates text inputs. Passing a checkbox must never toggle it.
    let fields = grid.table.tableColumns.indices.compactMap(fieldAt).filter { $0 != .nullable }
    guard let position = fields.firstIndex(of: field) else { return }
    var i = row * fields.count + position + direction
    while i >= 0 && i < batch.names.count * fields.count {
      let next = fields[i % fields.count]
      let line = i / fields.count
      if batch.supports(line, next) {
        beginInline(line, next)
        return
      }
      i += direction
    }
  }

  func inlineChanged() {
    guard let batch = inlineColumns, page == 0 else { return }
    let dirty = batch.hasChanges
    for button in [revertColumn, revertColumns, saveColumns, showColumnSQL] { button.isHidden = !dirty }
    if !dirty || !sqlBox.isHidden { displayColumnSQL(false) }
    for button in [add, drop, rename] { button.isHidden = dirty || !writable }
    edit.isHidden = dirty || shape.lite || !writable
    for button in [moveUp, moveDown] { button.isHidden = edit.isHidden }
    copySQL.isHidden = dirty
    layoutActions()
    reload.isEnabled = !dirty
    add.isEnabled = !dirty && ready && writable && !loadingFields
    selectionChanged()
    describe(
      dirty
        ? L("inline.pending", ["n": String(batch.count)])
        : L(shape.lite ? "inline.lite" : "inline.hint"))
  }

  func mayLeaveColumns() -> Bool {
    activeCell?.finish(cancel: false)
    guard !hasInlineChanges else {
      inlineChanged()
      status.textColor = .systemOrange
      return false
    }
    return true
  }

  func revertInline(row: Int?, field: InlineColumns.Field? = nil) {
    guard acceptsInlineInput, let batch = inlineColumns, draftCheck == nil else { return }
    activeCell?.finish(cancel: false)
    if let row, let field {
      batch.revertCell(row, field)
    } else {
      batch.revert(row)
    }
    if let row {
      grid.table.reloadData(
        forRowIndexes: [row], columnIndexes: IndexSet(grid.table.tableColumns.indices))
    } else {
      grid.table.reloadData()
    }
    inlineChanged()
    panel.makeFirstResponder(grid.table)
  }

  @objc func revertSelectedColumn() {
    let row = grid.table.selectedRow
    if row >= 0 { revertInline(row: row) }
  }
  @objc func revertAllColumns() { revertInline(row: nil) }

  @objc func toggleColumnSQL() {
    activeCell?.finish(cancel: false)
    guard hasInlineChanges, draftCheck == nil else { return }
    if sqlBox.isHidden {
      do { text.string = try inlineColumns?.sql() ?? "" }
      catch { describe(error.localizedDescription, error: true); return }
    }
    displayColumnSQL(sqlBox.isHidden)
  }

  private func displayColumnSQL(_ show: Bool) {
    sqlBox.isHidden = !show
    grid.boxView.isHidden = show
    showColumnSQL.title = L(show ? "structure.cols" : "index.preview")
    if show { text.scrollToBeginningOfDocument(nil) }
  }

  @objc func saveColumnEdits() {
    activeCell?.finish(cancel: false)
    guard let batch = inlineColumns, acceptsInlineInput, hasInlineChanges, draftCheck == nil else {
      return
    }
    do {
      let sql = try batch.sql()
      let snapshot = batch.generation
      recheckDefinition { owner in
        guard owner.acceptsInlineInput, owner.inlineColumns === batch,
          snapshot == batch.generation, owner.activeCell == nil
        else {
          owner.describe(L("inline.newer"), error: true)
          return
        }
        owner.saveStructure(sql, applyingColumns: true)
      }
    } catch {
      describe(error.localizedDescription, error: true)
    }
  }
}
