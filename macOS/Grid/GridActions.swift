import AppKit

extension GridEditing {
  func commit(to destination: Destination? = nil) {
    guard ready else { return }
    finishEditor()
    guard let draft else { return }
    guard draft.source.matches(tab), table.selectedRow == draft.row else {
      note(L("row.stale"), problem: true)
      return
    }
    do {
      let plan = try draft.savePlan()
      let target = (destination ?? Destination(row: draft.row, column: column))
        .anchored(in: rows, keys: draft.source.keys)
      GridSave(
        self, source: draft.source, sql: plan.sql, expected: plan.expected, destination: target,
        parameters: plan.parameters
      ).start()
    } catch let issue as RowMutation.Issue {
      if let column = issue.column { table.scrollColumnToVisible(visualColumn(column)) }
      note(L(issue.key), problem: true)
    } catch { note(error.localizedDescription, problem: true) }
  }

  func showStatement() {
    finishEditor()
    guard !saving, let draft else { return }
    do {
      let plan = try draft.savePlan()
      let files = draft.replacements.sorted { $0.key < $1.key }.map { index, replacement in
        SQL.ident(draft.model.columns[index].name) + " · " + replacement.title
      }
      showText(L("gridEdit.sql"), ([plan.sql] + files).joined(separator: "\n\n"))
    } catch let issue as RowMutation.Issue {
      note(L(issue.key), problem: true)
    } catch { note(error.localizedDescription, problem: true) }
  }

  func remove() {
    guard ready, canLeave(), let source = GridSource(tab) else { return }
    let selected = table.selectedRowIndexes
    let values = selected.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
    guard !source.keys.isEmpty, RowBudget.changes.contains(values.count) else {
      note(L("ui.select_1_100_rows_with_a"), problem: true)
      return
    }
    resolve(values, source: source) { editing, records in
      let sql = try source.deletion(records)
      let pane = editing.tab
      let review = SQLReview(
        sql, table: source.shape.table, expected: records.count,
        profile: pane.profile, database: source.shape.database)
      guard review.run(), source.matches(pane), editing.ready, editing.draft == nil,
        editing.table.selectedRowIndexes == selected
      else { return }
      GridSave(
        editing, source: source, sql: sql, expected: records.count,
        destination: .init(row: selected.first ?? 0, column: editing.column)
      ).start()
    }
  }

  func acknowledged(
    _ source: GridSource, destination: Destination, message: String,
    affected: Int, expected: Int, deleted: Bool
  ) {
    let partial = affected != expected
    clearDraft()
    needsManualSave = false
    note(message, problem: partial)
    tab.tableSnapshot = nil
    if let ws = tab.workspace {
      if SQL.sameName(ws.browserShape?.target, source.shape.target), let node = ws.browserNode {
        ws.counts.resetPage(node)
      }
      for other in ws.tabs
      where other !== tab
        && SQL.sameName(other.tableSnapshot?.request.shape.target, source.shape.target)
        && !other.gridEditing.pending
      {
        other.tableSnapshot = nil
      }
    }
    guard !tab.sessionLost, !tab.closedSession else {
      note(message + " · " + L("row.noReload"), problem: true)
      return
    }
    if let preview = source.preview {
      guard tab.tableBar.isCurrent(preview) else {
        tab.reconcilePreview()
        return
      }
      let removedPage = deleted && !tab.tableBar.more && rows.count == affected
      let start = removedPage ? max(0, preview.offset - preview.limit) : preview.offset
      tab.showSection("classic.table_data", refresh: true, offset: start)
      if tab.previewLoading { returnTo = destination }
    } else {
      returnTo = destination
      returnPage = source.page
      let state = RowChange(
        target: tab.target, expected: expected, filter: tab.filter.stringValue,
        sort: tab.sortIndex, ascending: tab.ascending, columnFilter: tab.columnFilter,
        affected: affected)
      tab.runSQL("SELECT * FROM \(tab.target) LIMIT 1000;", table: true, change: state)
    }
  }

  func addMenu(_ menu: NSMenu, row: Int, column: Int, header: Bool = false) {
    guard visible, let source = GridSource(tab) else { return }
    let valid = rows.indices.contains(row)
    let newRow = row == rows.count && draft?.row == row
    let cell = (valid || newRow) && !header && source.fields.indices.contains(column)
    let canUpdate =
      !source.keys.isEmpty && valid && table.numberOfSelectedRows == 1
      && source.keys.allSatisfy { !(rows[row][$0] is NSNull) }
    let same = draft == nil || draft?.row == row
    let enabled = ready && same
    if cell, canUpdate || newRow {
      let field = source.fields[column]
      let key = source.keys.contains(column)
      let rule = FieldRule(field, primary: key, lite: source.shape.lite)
      let large = valid && ((rows[row][column] as? DeferredCell)?.bytes ?? 0) > FieldCodec.pageThreshold
      menu.entry("ui.edit_cell", "pencil", enabled && rule?.generated == false) { [weak self] in
        self?.begin(row, column, sheet: large)
      }
      if canUpdate && canReplaceFile(row, column) {
        menu.entry("field.replaceFile", "doc", enabled) { [weak self] in
          self?.chooseReplacement(row: row, column: column)
        }
      }
      let modes = RowMutation.quickModes(field, primary: key, lite: source.shape.lite)
        .filter { !newRow || $0 != .databaseDefault }
      if !modes.isEmpty {
        let group = menu.group("gridEdit.set")
        for (mode, label) in [
          (RowMutation.Mode.null, "row.setNull"), (.text, "row.setEmpty"),
          (.emptyBytes, "row.setEmptyBytes"), (.databaseDefault, "row.resetDefault"),
        ]
        where modes.contains(mode) {
          group.entry(label, "", enabled) { [weak self] in self?.preset(row, column, mode) }
        }
      }
    }
    if pending {
      menu.entry("gridEdit.saveRow", "checkmark", !saving) { [weak self] in self?.commit() }
      menu.entry("gridEdit.cancel", "arrow.uturn.backward", !saving) { [weak self] in
        self?.discard()
      }
    } else {
      let actions = valid && browsing ? menu.group("ui.row_actions") : menu
      actions.entry("ui.insert_row", "plus", enabled) { [weak self] in self?.insert() }
      if valid && table.numberOfSelectedRows == 1 {
        actions.entry("ui.duplicate_row", "plus.square.on.square", enabled) { [weak self] in
          self?.insert(copy: true)
        }
      }
      addBlockMenu(actions, source: source, field: column, valid: valid && cell)
      if valid && !source.keys.isEmpty {
        actions.divide()
        actions.entry("ui.delete_selected_rows", "trash", enabled) { [weak self] in self?.remove() }
      }
    }
  }

  func preset(_ row: Int, _ column: Int, _ mode: RowMutation.Mode) {
    guard ready, let source = GridSource(tab), rows.indices.contains(row) || draft?.row == row,
      source.fields.indices.contains(column), table.selectedRow == row,
      draft == nil || draft?.row == row,
      RowMutation.quickModes(
        source.fields[column], primary: source.keys.contains(column),
        lite: source.shape.lite
      ).contains(mode)
    else { return }
    finishEditor()
    withDraft(row, column, source: source) { editing in
      editing.draft?.replacements[column] = nil
      editing.draft?.model.stage(.init(mode: mode), at: column)
      editing.endEmptyDraft()
      editing.table.reloadData(forRowIndexes: [row], columnIndexes: [editing.visualColumn(column)])
      editing.note()
    }
  }
}
