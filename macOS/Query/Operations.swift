import AppKit
import UniformTypeIdentifiers

extension Workspace {
  static let tableToolKeys = [
    "ui.columns", "ui.indexes", "ui.relations", "ui.triggers", "ui.definition", "ui.preview",
    "ui.create_table", "ui.add_column", "ui.create_index", "ui.foreign_key", "ui.filter_rows",
  ]

  func tableToolsMenu() -> NSMenu {
    let menu = NSMenu()
    let target = shape?.target
    let db = database
    for (i, key) in Self.tableToolKeys.enumerated() {
      if [5, 6, 10].contains(i) { menu.divide() }
      menu.entry(key, "", owner?.permits(key) == true) { [weak self] in
        guard let self, self.owner?.permits(key) == true else { return }
        self.tableTools(i)
      }
    }
    menu.requireTarget { [weak self] in
      guard let self, self.owner?.active === self, self.window?.attachedSheet == nil,
        SQL.sameName(self.database, db) else { return false }
      if let target { return SQL.sameName(self.shape?.target, target) }
      return self.shape == nil
    }
    return menu
  }

  func tableTools(_ direct: Int? = nil) {
    guard let i = direct else {
      current?.present(tableToolsMenu(), under: strip)
      return
    }
    let t = shape?.table ?? ""
    if i != 6 && t.isEmpty {
      notice(L("ui.select_a_table_first"))
      return
    }
    let target = SQL.qualified(database, t)
    switch i {
    case 0...4:
      showStructure(i)
      return
    case 5:
      readStatement("SELECT * FROM " + target + " LIMIT 100", label: t)
      return
    case 6:
      designTable()
      return
    case 10:
      composeQuery(filter: true)
      return
    case 7...9:
      guard !profile.flag("readonly"), let shape, !shape.view else {
        notice(L("structure.viewOnly"))
        return
      }
      if i == 9 && shape.lite {
        notice(L("ui.sqlite_requires_rebuilding_the_table_to"))
        return
      }
      showStructure(i - 7, adding: true)
    default: return
    }
  }
}
extension QueryPane {
  var target: String { SQL.qualified(dbName, tableName) }
  func editRows(_ direct: Int? = nil, at clicked: Int? = nil, resolved: Cells? = nil) {
    if direct == nil, gridEditing.visible {
      let menu = NSMenu()
      gridEditing.addMenu(menu, row: gridEditing.table.selectedRow, column: gridEditing.column)
      menu.popUp(positioning: nil, at: .init(x: 6, y: gridEditing.bounds.height), in: gridEditing)
      return
    }
    guard canUseGrid else {
      notice(L("ui.query_results"), L("classic.no_result"))
      return
    }
    guard let i = direct else {
      let column = max(grid.cellColumns.first ?? grid.selectedColumn, 0)
      let version = gridVersion
      let selection = grid.selectedRowIndexes
      let menu = NSMenu()
      let keys = [
        "ui.edit_cell", "ui.insert_row", "ui.duplicate_row", "ui.delete_selected_rows",
        "ui.paste_tsv", "ui.copy_insert", "ui.copy_update", "ui.copy_in_list", "row.edit",
      ]
      for index in [0, 8, 1, 2, 3, 4, 5, 6, 7] {
        if [1, 4, 5].contains(index) { menu.divide() }
        menu.entry(keys[index], "", allowsRowAction(index, column: column)) { [weak self] in
          guard let self, self.allowsRowAction(index, column: column) else { return }
          self.editRows(index, at: column)
        }
      }
      menu.requireTarget { [weak self] in
        guard let self else { return false }
        return self.workspace?.current === self && self.window?.attachedSheet == nil
          && self.gridVersion == version && self.grid.selectedRowIndexes == selection
      }
      let visible = grid.visibleRect
      menu.popUp(positioning: nil, at: NSPoint(x: visible.minX + 8, y: visible.minY + 4), in: grid)
      return
    }
    let chosen = resolved ?? selectedRows
    let idx = clicked ?? max(grid.cellColumns.first ?? grid.selectedColumn, 0)
    guard cols.indices.contains(idx) else { return }
    let lite = profile.lite
    if !typedPage {
      notice(L("field.legacy"))
      return
    }
    if resolved == nil && ![1, 4].contains(i) && !(i == 0 && chosen.count == 1)
      && chosen.containsDeferred
    {
      var indexes = IndexSet(cols.indices)
      if i == 7 { indexes = IndexSet(integer: idx) }
      if i == 5 { indexes = insertColumns }
      withValues(chosen, columns: indexes, board: [5, 6, 7].contains(i) ? .general : nil) {
        pane, values in
        pane.editRows(i, at: idx, resolved: values)
      }
      return
    }
    if i == 7 {
      clipboard(
        "IN (" + chosen.map { SQL.literal($0[idx], lite: lite) }.joined(separator: ", ") + ")")
      return
    }
    if i == 0 && chosen.count == 1 {
      if gridEditing.visible {
        gridEditing.begin(grid.selectedRow, idx)
      } else {
        inspect(row: grid.selectedRow, column: idx)
      }
      return
    }
    guard baseTableMetadata
    else {
      notice(L("ui.open_a_base_table_and_wait"))
      return
    }
    guard !profile.flag("readonly") || [5, 6, 7].contains(i) else {
      notice(L("ui.read_only_connection"))
      return
    }
    let context = RowContext(self)
    switch i {
    case 0, 1, 2, 8:
      openRow(i == 1 ? .insert : (i == 2 ? .duplicate : .update), resolved: chosen, prefer: idx)
    case 4:
      do {
        let (statement, count) = try insertClipboard()
        reviewChange(statement, context: context, expected: count)
      } catch { notice(error.localizedDescription) }
      return
    case 5:
      let indexes = insertColumns
      guard let data = transfer(chosen, indexes: indexes) else { return }
      do {
        clipboard(
          try data.insert(
            target, columns: cols, selected: indexes, generated: generatedColumns, lite: lite,
            inlineLimit: inlineLimit))
      } catch { notice(error.localizedDescription) }
      return
    case 3, 6:
      guard !pk.isEmpty, (1...100).contains(chosen.count), !chosen.containsDeferred else {
        notice(L("ui.select_1_100_rows_with_a"))
        return
      }
      let plan = RowStatements(target: target, names: cols, keys: pk, lite: lite)
      let records = chosen.map { $0.map(FieldValue.init) }
      do {
        if i == 6 {
          clipboard(try plan.copyUpdates(records, columns: updateColumns))
        } else {
          reviewChange(try plan.delete(records), context: context, expected: records.count)
        }
      } catch let issue as RowMutation.Issue {
        notice(L(issue.key))
      } catch { notice(error.localizedDescription) }
    default: break
    }
  }

  var insertColumns: IndexSet {
    grid.cellColumns.isEmpty ? IndexSet(cols.indices) : grid.cellColumns
  }
  var updateColumns: IndexSet {
    insertColumns.subtracting(generatedColumns).subtracting(IndexSet(pk))
  }
}
