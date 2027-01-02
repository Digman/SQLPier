import AppKit

/// A transaction carries only the affected table identities. Catalog nodes
/// may be replaced while a write is running, or differ between pinned tabs.
struct GridWrite {
  let shape: TableShape
  let changesCount: Bool

  func publish(to profile: Object, source: QueryPane? = nil) {
    for ws in SchemaStore.shared.matching(profile) { ws.tableWritten(self, source: source) }
  }
}

extension QueryPane {
  func recordGridWrite(_ shape: TableShape, changesCount: Bool) {
    guard !sessionLost, !closedSession else { return }
    let write = GridWrite(shape: shape, changesCount: changesCount)
    guard isolatesCount else { write.publish(to: profile, source: self); return }
    if changesCount, let node = localMeasurement?.node,
      SQL.sameName(dbName, shape.database), SQL.sameName(node.title, shape.table) {
      workspace?.counts.resetPage(node, isolatedTo: self)
    }
    guard profile.str("id") != "demo" else { return }
    let key = Data(shape.target.utf8)
    if deferredGridWrites[key]?.changesCount != true { deferredGridWrites[key] = write }
  }

  func finishGridTransaction(_ end: SQLScript.TransactionEnd?) {
    guard !sessionLost, !failed, let status = closeRisk.status, status != .unknown,
      !closeRisk.mayRollback || end != nil else { return }
    localMeasurement = nil
    guard !deferredGridWrites.isEmpty else { return }
    defer { deferredGridWrites.removeAll() }
    guard end != .rollback else { return }
    for write in deferredGridWrites.values { write.publish(to: profile, source: self) }
  }
}

extension Workspace {
  func tableNodes(_ shape: TableShape, catalog: [Data: Node]? = nil) -> Set<Node> {
    var result = Set<Node>()
    if SQL.sameName(database, shape.database) {
      if let old = directory?.retained[Data(shape.table.utf8)] { result.insert(old) }
      let node: Node?
      if let catalog { node = catalog[Data(shape.table.utf8)] }
      else { node = nodes.first?.children.first { SQL.sameName($0.title, shape.table) } }
      if let node { result.insert(node) }
    }
    for tab in tabs where SQL.sameName(tab.dbName, shape.database) && SQL.sameName(tab.tableName, shape.table) {
      if let node = tab.dedicatedObject { result.insert(node) }
      if let node = tab.catalogObject, SQL.sameName(node.title, shape.table) { result.insert(node) }
    }
    return result
  }

  func resetTableCount(_ shape: TableShape, replacing: Bool = false, catalog: [Data: Node]? = nil) {
    for node in tableNodes(shape, catalog: catalog) {
      if replacing { node.resetDetails(in: tree) }
      counts.resetPage(node, isolatedTo: profile.str("id") == "demo" ? current : nil)
    }
  }

  func tableWritten(_ write: GridWrite, source: QueryPane? = nil, replacing: Bool = false,
    catalog: [Data: Node]? = nil) {
    let target = write.shape.target
    if write.changesCount { resetTableCount(write.shape, replacing: replacing, catalog: catalog) }
    if replacing {
      for tab in tabs { tab.tableDefinitionChanged(write.shape) }
      return
    }
    for other in tabs where other !== source && !other.isolatesCount
      && (SQL.sameName(other.tableSnapshot?.request.shape.target, target)
        || (other.previewLoading && other.mode == "classic.table_data"
          && SQL.sameName(other.previewTarget, target)))
    {
      // Keep the displayed snapshot and any edits usable until the user
      // refreshes or returns to this page. Never run another pane's SQL.
      if other.staleTableRequest == other.requestNumber { continue }
      other.staleTableRequest = other.requestNumber
      if other === current && other.gridEditing.browsing { other.gridEditing.update() }
    }
  }
}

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
      let target = destination ?? Destination(row: draft.row, column: column)
      GridSave(
        self, source: draft.source, kind: draft.model.action == .update ? .update : .insert,
        sql: plan.sql, expected: plan.expected, destination: target,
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
        editing, source: source, kind: .delete, sql: sql, expected: records.count,
        destination: .init(row: selected.first ?? 0, column: editing.column)
      ).start()
    }
  }

  func acknowledged(
    _ source: GridSource, destination: Destination, message: String,
    affected: Int, expected: Int, kind: GridSave.Kind
  ) {
    let partial = affected != expected
    let update = !partial && kind == .update
    let keepPreview = !partial && tab.previewActive && source.preview == tab.tableSnapshot?.request
    // Keep the mounted insertion row through readback. Removing it now and
    // inserting it again on reply makes a bottom-aligned viewport jump twice.
    let old = draft
    draft = nil
    defer { finishDraftRow(old) }
    needsManualSave = false
    note(message, problem: partial)
    guard !tab.sessionLost, !tab.closedSession else {
      if let preview = source.preview, tab.tableSnapshot?.request == preview {
        tab.tableSnapshot = nil
        tab.preview.releaseRows()
      }
      note(message + " · " + L("row.noReload"), problem: true)
      return
    }
    tab.recordGridWrite(source.shape, changesCount: !update)
    if !keepPreview { tab.tableSnapshot = nil }
    if let preview = source.preview {
      guard tab.tableBar.isCurrent(preview) else {
        tab.reconcilePreview()
        return
      }
      let removedPage = kind == .delete && !tab.tableBar.more && rows.count == affected
      let start = removedPage ? max(0, preview.offset - preview.limit) : preview.offset
      if !tab.showSection("classic.table_data", refresh: true, offset: start, afterWrite: keepPreview ? kind : nil) {
        tab.tableSnapshot = nil
      }
      if tab.previewLoading { returnTo = destination }
    } else {
      returnTo = destination
      returnPage = source.page
      let state = tab.rowReadback(expected: expected, update: update, affected: affected)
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
      editing.reloadCell(row, field: column)
      editing.note()
    }
  }
}
