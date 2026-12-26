import AppKit

enum TableSections {
  static let optionsPage = 5
  static func control(options: Bool) -> NSSegmentedControl {
    let titles = ["structure.cols", "ui.indexes", "ui.relations", "ui.triggers"].map { L($0) }
      + ["DDL"] + (options ? [L("options.section")] : [])
    let control = NSSegmentedControl(labels: titles, trackingMode: .selectOne, target: nil, action: nil)
    control.segmentStyle = .rounded
    control.segmentDistribution = .fillEqually
    control.font = InterfaceType.actionFont
    control.setAccessibilityLabel(L("structure.open"))
    return control
  }
  static func width(options: Bool) -> CGFloat { options ? 546 : 455 }
}

extension TableDesigner {
  func reloadKeys(selecting: Int? = nil) {
    let data: Object
    let fields = activeFields
    let widths: [CGFloat]
    if activeSection == 1 {
      let names = ["index.regular", "index.unique", "index.primary", "index.fulltext"].map { L($0) }
      var rows: Cells = keys.indexes.map { index in
        let columns = (try? index.columns(fields)) ?? []
        let definition = columns.map { part in
          part.name + (part.prefix.isEmpty ? "" : "(\(part.prefix))") + (part.order.isEmpty ? "" : " " + part.order)
        }
        return [index.name, names[index.kind.rawValue], definition.joined(separator: ", ")]
      }
      let primary = fields.filter(\.primary).map(\.name)
      if !primary.isEmpty { rows.append(["PRIMARY", L("index.primary"), primary.joined(separator: ", ")]) }
      for field in fields where field.unique && !keys.isUnique(field.id) {
        rows.append([L("design.inFields"), L("index.unique"), field.name])
      }
      data = ["columns": [L("ui.index_name"), L("ui.type"), L("ui.columns")], "rows": rows]
      widths = [215, 156, 435]
    } else {
      let rows: Cells = keys.relations.map { key in
        guard let model = try? key.binding(fields, table: tableName.stringValue.trimmingCharacters(in: .whitespaces))
        else { return [key.foreign.name, L("design.keyMissing"), "", "", "", ""] }
        return [model.name, model.pairs.map(\.local).joined(separator: ", "), model.parent,
                model.pairs.map(\.remote).joined(separator: ", "), model.delete.rawValue, model.update.rawValue]
      }
      let names = ["structure.constraintName", "ui.columns", "ui.parent_table", "ui.parent_column"]
        .map { L($0) } + ["ON DELETE", "ON UPDATE"]
      data = ["columns": names, "rows": rows]
      widths = [176, 135, 144, 123, 106, 106]
    }
    keyGrid.table.setAccessibilityLabel(L(activeSection == 1 ? "ui.indexes" : "ui.relations"))
    keyGrid.set(data, widths: widths)
    if !keyGrid.rows.isEmpty {
      let row = min(max(0, selecting ?? 0), keyGrid.rows.count - 1)
      keyGrid.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
      keyGrid.table.scrollRowToVisible(row)
    }
    updateKeySelection()
  }

  @objc func updateKeySelection() {
    let row = keyGrid.table.selectedRow
    let editable = activeSection == 1 ? keys.indexes.indices.contains(row) : keys.relations.indices.contains(row)
    updateKey.isEnabled = editable
    removeKey.isEnabled = editable
    let hint = !editable && row >= 0 ? L("design.inFields") : nil
    updateKey.toolTip = hint
    removeKey.toolTip = hint
  }

  @objc func editSelectedKey() {
    let row = keyGrid.table.selectedRow
    guard keyGrid.rows.indices.contains(row) else { return }
    if activeSection == 1 && !keys.indexes.indices.contains(row) {
      tabs.selectedSegment = 0
      chooseSection()
      return
    }
    editKey(at: row)
  }

  func removeSelectedKey() {
    let row = keyGrid.table.selectedRow
    if activeSection == 1, keys.indexes.indices.contains(row) { keys.indexes.remove(at: row) }
    else if activeSection == 2, keys.relations.indices.contains(row) { keys.relations.remove(at: row) }
    else { return }
    grid.reloadData()
    reloadKeys(selecting: row)
    refresh()
  }

  func editKey(at row: Int? = nil) {
    guard !panel.submitting, !panel.showingReceipt, editingRelation == nil, editingIndex == nil,
      activeSection == 1 || activeSection == 2 else { return }
    let name = tableName.stringValue.trimmingCharacters(in: .whitespaces)
    let shape = TableShape(database: database, table: name, lite: lite, view: false)
    let fields = activeFields
    guard StoredObject.valid(name), !fields.isEmpty, fields.allSatisfy({ StoredObject.valid($0.name) }),
      Set(fields.map { $0.name.lowercased() }).count == fields.count else {
      showError(name.isEmpty ? L("design.missingTable") : L("design.names"))
      return
    }
    if activeSection == 1 {
      let existing = keys.indexes.indices.filter { $0 != row }.map { keys.indexes[$0] }
      let primary = fields.contains(where: \.primary) || existing.contains(where: { $0.kind == .primary })
      let designer = IndexDesigner(shape: shape, fields: fields.map { IndexColumn(name: $0.name, type: $0.type) },
                                   existing: existing.map(\.name), primary: primary)
      designer.inNewTable = true
      if let row, keys.indexes.indices.contains(row) {
        let index = keys.indexes[row]
        designer.name.stringValue = index.name
        designer.model.columns = (try? index.columns(fields)) ?? []
        designer.model.kind = index.kind
        designer.kind.selectItem(at: index.kind.rawValue)
      }
      designer.apply.title = L("design.keepKey")
      designer.finish = { [weak self, weak designer] result in
        guard let self, let designer, self.editingIndex === designer else { return }
        if result != nil {
          do {
            let item = try TableKeys.Index(designer.model, fields: fields)
            if let row { self.keys.indexes[row] = item } else { self.keys.indexes.append(item) }
          } catch {
            designer.message.stringValue = error.localizedDescription
            return
          }
        }
        self.finishKeyEditor(selecting: row ?? self.keys.indexes.count - 1)
      }
      editingIndex = designer
      panel.toolContent = designer.root
      designer.layout()
      designer.reload()
      panel.focus(designer.search)
    } else {
      var tables = destination?.workspace?.nodes.first?.children.compactMap { $0.kind == "table" ? $0.title : nil } ?? []
      if !tables.contains(name) { tables.insert(name, at: 0) }
      let editor = ForeignKeyEditor(shape: shape, columns: fields.map(\.name), preselect: nil, tables: tables,
                                    newTable: true, source: destination)
      if let row, keys.relations.indices.contains(row) {
        let item = keys.relations[row]
        do { editor.load(try item.binding(fields, table: name)) }
        catch { showError(error.localizedDescription); return }
      }
      editor.apply.title = L("design.keepKey")
      editor.finish = { [weak self, weak editor] result in
        guard let self, let editor, self.editingRelation === editor else { return }
        if result != nil {
          do {
            let item = try TableKeys.Relation(editor.model, fields: fields, shape: shape)
            _ = try item.resolved(fields, table: name, primary: self.keys.primaryIDs(fields))
            guard !self.keys.relations.indices.contains(where: { i in
              i != row && self.keys.relations[i].foreign.name.lowercased() == item.foreign.name.lowercased()
            }) else { throw PierError(L("design.duplicateRelation")) }
            if let row { self.keys.relations[row] = item } else { self.keys.relations.append(item) }
          } catch {
            editor.message.stringValue = error.localizedDescription
            editor.message.textColor = .systemRed
            return
          }
        }
        self.finishKeyEditor(selecting: row ?? self.keys.relations.count - 1)
      }
      editingRelation = editor
      panel.toolContent = editor.root
      editor.layout()
      panel.focus(editor.name)
    }
  }

  func finishKeyEditor(selecting row: Int? = nil) {
    editingIndex = nil
    editingRelation = nil
    panel.toolContent = body
    grid.reloadData()
    reloadKeys(selecting: row)
    layout()
    refresh()
    panel.focus(keyGrid.table)
  }
}
