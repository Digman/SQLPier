import AppKit

extension TableShape {
  /// Inserts can advance the live counter without changing the schema. Only
  /// ignore that numeric table option at the known start of the engine line.
  static func sameDDL(_ captured: String, _ current: String) -> Bool {
    guard !captured.isEmpty else { return false }
    if SQL.sameName(captured, current) { return true }
    func comparable(_ ddl: String) -> String {
      ddl.replacingOccurrences(
        of: #"(?m)^(\) ENGINE=[A-Za-z0-9_]+) AUTO_INCREMENT=[0-9]+(?= |;|$)"#,
        with: "$1", options: .regularExpression)
    }
    return SQL.sameName(comparable(captured), comparable(current))
  }

  static func metadataRow(in rows: Cells, key: Int, preferred: String?) -> Int? {
    guard let preferred else { return rows.indices.first }
    return rows.firstIndex { row in
      row.indices.contains(key) && SQL.sameName(row[key] as? String, preferred)
    }
  }

  func indexDefinition(_ name: String, ddl: String) -> String? {
    guard !lite, !view, !name.isEmpty else { return nil }
    let patterns =
      name == "PRIMARY"
      ? ["PRIMARY KEY ("]
      : ["KEY ", "UNIQUE KEY ", "FULLTEXT KEY ", "SPATIAL KEY "].map { $0 + SQL.ident(name) + " " }
    let found = ddl.components(separatedBy: .newlines).compactMap { raw -> String? in
      let line = raw.trimmingCharacters(in: .whitespaces)
      guard patterns.contains(where: { line.utf8.starts(with: $0.utf8) }) else { return nil }
      return line.hasSuffix(",") ? String(line.dropLast()) : line
    }
    return found.count == 1 ? found[0] : nil
  }

  func matchesColumns(_ names: [String], ddl: String) -> Bool {
    let lines = ddl.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
    guard let first = lines.first, first.hasPrefix("CREATE TABLE "), first.hasSuffix("("),
      lines.count >= names.count + 2, !lines[names.count + 1].hasPrefix("`") else { return false }
    return names.indices.allSatisfy { i in
      !names[i].isEmpty && lines[i + 1].utf8.starts(with: (SQL.ident(names[i]) + " ").utf8)
    }
  }
}

/// An editable secondary index must be expressible without loss. Compare the
/// normalized SHOW INDEX parts to the server's original key definition before
/// proposing a replacement. A column, option or comment we cannot preserve
/// keeps the original index read-only in the designer.
struct ExistingIndex {
  let name: String
  let kind: IndexDraft.Kind
  let columns: [IndexColumn]

  init(name: String, fields: [IndexColumn], headers: [String], rows: Cells, ddl: String) throws {
    let unsupported = PierError(L("index.unsupportedEdit"))
    let labels = headers.map { $0.lowercased() }
    guard name.uppercased() != "PRIMARY", !name.isEmpty,
      name.rangeOfCharacter(from: .controlCharacters) == nil,
      Set(labels).count == labels.count, !labels.isEmpty
    else { throw unsupported }
    let positions = Dictionary(uniqueKeysWithValues: zip(labels, labels.indices))
    func text(_ row: [Any], _ key: String) -> String? {
      guard let i = positions[key], row.indices.contains(i), !(row[i] is NSNull) else { return nil }
      return cellText(row[i])
    }
    var unique: Bool?
    var ordered = [Int: IndexColumn]()
    for row in rows where SQL.sameName(text(row, "key_name"), name) {
      guard row.count == labels.count, text(row, "index_type")?.uppercased() == "BTREE",
        let bit = text(row, "non_unique"), ["0", "1"].contains(bit),
        unique == nil || unique == (bit == "0"),
        let sequence = text(row, "seq_in_index").flatMap(Int.init), sequence > 0,
        ordered[sequence] == nil,
        let column = text(row, "column_name"),
        var part = fields.first(where: { SQL.sameName($0.name, column) }),
        let order = text(row, "collation"), ["A", "D"].contains(order),
        text(row, "expression") == nil, (text(row, "index_comment") ?? "").isEmpty,
        (text(row, "comment") ?? "").isEmpty, (text(row, "visible") ?? "YES") == "YES",
        (text(row, "ignored") ?? "NO") == "NO"
      else { throw unsupported }
      unique = bit == "0"
      part.order = order == "D" ? "DESC" : ""
      part.prefix = text(row, "sub_part") ?? ""
      ordered[sequence] = part
    }
    guard let unique, !ordered.isEmpty,
      ordered.keys.sorted() == Array(1...ordered.count)
    else { throw unsupported }
    let parts = ordered.keys.sorted().compactMap { ordered[$0] }
    let expressions = try parts.map { try $0.expression(lite: false, fullText: false) }
    let prefix = (unique ? "UNIQUE KEY " : "KEY ") + SQL.ident(name) + " ("
    let acceptable = [",", ", "].map { prefix + expressions.joined(separator: $0) + ")" }
    let lines = ddl.components(separatedBy: .newlines).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    let matches = lines.filter { line in
      let clause = line.hasSuffix(",") ? String(line.dropLast()) : line
      return acceptable.contains { SQL.sameName($0, clause) }
    }
    guard matches.count == 1 else { throw unsupported }
    self.name = name
    kind = unique ? .unique : .regular
    columns = parts
  }
}

extension Structure {
  var metadataKey: Int {
    page == 1 && !shape.lite ? (indexHeaders.firstIndex { $0.lowercased() == "key_name" } ?? -1) : 0
  }
  var selectionName: String? {
    if page == 0 && inlineColumns?.isNew(sourceRow(grid.table.selectedRow)) == true { return nil }
    guard let selected, selected.indices.contains(metadataKey) else { return nil }
    return selected[metadataKey] as? String
  }

  var canDesign: Bool {
    guard let ws = workspace, ws.owner?.active === ws, attached,
      ws.profile.num("revision") == profileRevision, SQL.sameName(ws.database, shape.database)
    else { return false }
    return (panel.surface == nil || ws.activeTool === panel) && writable && ready && !shape.lite && !ddl.isEmpty && !loadingFields && !hasInlineChanges
      && panel.toolContent === root && selected != nil
  }

  var canChangeIndex: Bool {
    guard page == 1, let name = selectionName else { return false }
    return name.uppercased() != "PRIMARY" && !(shape.lite && name.hasPrefix("sqlite_autoindex_"))
  }

  func selectionChanged() {
    guard page != 4, !panel.submitting else { return }
    close.title = L(hasInlineChanges && draftCheck != nil ? "ui.cancel" : "ui.close")
    close.refreshLocalHint()
    let canMove = acceptsInlineInput && !shape.lite && draftCheck == nil
    let index = grid.table.selectedRow
    if page == 0 { add.isEnabled = acceptsInlineInput && draftCheck == nil }
    let inserted = inlineColumns?.isNew(sourceRow(index)) == true
    moveUp.isEnabled = canMove && index > 0
    moveDown.isEnabled = canMove && index >= 0 && index + 1 < grid.rows.count
    let mutable =
      ready && !ddl.isEmpty && writable && !inserted && selected != nil && !loadingFields && (page != 1 || canChangeIndex)
    rename.isEnabled = mutable && (page != 0 || acceptsInlineInput)
    drop.isEnabled = mutable && !hasInlineChanges
    revertColumn.isEnabled = (inserted || inlineColumns?.changed(sourceRow(index)) == true) && draftCheck == nil
    revertColumns.isEnabled = hasInlineChanges && draftCheck == nil
    saveColumns.isEnabled = hasInlineChanges && inlineSQLValid && draftCheck == nil
    showColumnSQL.isEnabled = hasInlineChanges && draftCheck == nil
    edit.isEnabled = page == 3 ? ready && selected != nil : mutable && canDesign && page <= 1
  }

  func moveSelected(_ offset: Int) {
    let source = grid.table.selectedRow
    let destination = source + offset
    guard acceptsInlineInput, !shape.lite, draftCheck == nil, let batch = inlineColumns,
      batch.order.indices.contains(source), batch.order.indices.contains(destination) else { return }
    activeCell?.finish(cancel: false)
    do {
      let order = batch.order
      try batch.move(from: source, to: destination)
      refreshFieldOrder(from: order, select: destination)
      inlineChanged()
    } catch { describe(error.localizedDescription, error: true) }
  }

  /// Read-only verification. A late reply cannot restore a dismissed editor,
  /// change the selected row, or act on a different connection.
  func recheckDefinition(baseline: String? = nil, _ finished: @escaping (Structure) -> Void) {
    guard draftCheck == nil, !panel.submitting else { return }
    guard let ws = workspace, attached, destination.matches, writable, ready,
      !ddl.isEmpty, let content = panel.toolContent
    else {
      showWriteError(L(ddl.isEmpty ? "structure.recheckFailed" : "structure.changed"))
      return
    }
    let token = UUID()
    draftCheck = token
    if hasInlineChanges { selectionChanged() }
    let version = revision
    let captured = baseline ?? ddl
    let hint = writeHint
    hint.stringValue = L("structure.recheck")
    hint.textColor = Design.muted
    hint.toolTip = hint.stringValue
    ws.readSchema(shape.query(4), from: destination) { [weak self, weak ws, weak content] response in
      guard let self, let ws, self.draftCheck == token else { return }
      self.draftCheck = nil
      if self.hasInlineChanges { self.selectionChanged() }
      guard self.panel.toolContent === content, self.revision == version,
        self.workspace === ws, self.attached, self.destination.matches, self.panel.canSubmit(in: ws),
        SQL.sameName(ws.database, self.shape.database), self.writable,
        self.profileRevision == ws.profile.num("revision")
      else { self.showWriteError(L("structure.changed")); return }
      self.columnDesigner?.refresh()
      self.indexDesigner?.refresh()
      if content === self.root { self.describe(L("structure.preview")) }
      guard let raw = try? response.get() as? Object, let latest = try? self.shape.definition(raw),
        self.shape.lite ? SQL.sameName(captured, latest) : TableShape.sameDDL(captured, latest)
      else {
        hint.stringValue = L("structure.recheckFailed")
        hint.textColor = .systemRed
        hint.toolTip = hint.stringValue
        return
      }
      finished(self)
    }
  }

  private func positionMenu(_ menu: NSMenu, source: Int) {
    guard let batch = inlineColumns else { return }
    let positions = menu.group("structure.moveTo")
    let choices = [L("column.first")] + batch.order.indices.filter { $0 != source }.map { line in
      let name = batch.value(batch.order[line], .name)
      return L("column.after", ["name": name.isEmpty ? L("ui.add_column") : name])
    }
    for (index, title) in choices.enumerated() {
      let item = CommandItem(title) { [weak self] in
        guard let self, self.page == 0, self.acceptsInlineInput, self.draftCheck == nil,
          self.grid.table.selectedRow == source, source != index else { return }
        self.moveSelected(index - source)
      }
      item.state = index == source ? .on : .off
      item.available = { source != index }
      positions.addItem(item)
    }
  }

  func metadataMenu(row: Int, column: Int) -> NSMenu? {
    guard ready, page < 4, !panel.submitting, panel.toolContent === root else { return nil }
    let menu = NSMenu()
    let version = revision
    if grid.rows.indices.contains(row) {
      grid.table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
      selectionChanged()
      if let batch = inlineColumns, batch.isNew(sourceRow(row)) {
        let name = batch.value(sourceRow(row), .name)
        if !name.isEmpty { menu.entry("ctx.copyName") { clipboard(name) } }
      }
      if let name = selectionName {
        let displayed = inlineColumns?.value(sourceRow(row), .name) ?? name
        menu.entry("ctx.copyName", "doc.on.doc") { clipboard(displayed) }
        if page == 0, !shape.lite, let definition = shape.columnDefinition(name, ddl: ddl) {
          menu.entry(hasInlineChanges ? "inline.original" : "structure.copyColumn") {
            clipboard(SQL.ident(name) + " " + definition)
          }
        }
        if page == 1, let definition = shape.indexDefinition(name, ddl: ddl) {
          menu.entry("structure.copyIndex") { clipboard(definition) }
        }
      }
      if grid.table.tableColumns.indices.contains(column) {
        menu.entry("grid.copyCell") { [weak self] in
          self?.grid.copy(.cell, row: row, column: column)
        }
      }
      menu.entry("grid.copyRow") { [weak self] in self?.grid.copy(.rows(false), column: nil) }
      menu.items.last?.useHint("c", .command)
      menu.entry("grid.copyRowsHeader") { [weak self] in self?.grid.copy(.rows(true), column: nil) }
      if page == 3, selectionName != nil {
        menu.divide()
        menu.entry("object.show", "doc.text") { [weak self] in self?.openTrigger(.source) }
        if writable {
          menu.entry("object.alter", "pencil") { [weak self] in self?.openTrigger(.alter) }
          menu.entry("object.rename", "character.cursor.ibeam") { [weak self] in self?.openTrigger(.rename) }
          menu.entry("object.addTrigger", "bolt") { [weak self] in self?.addField() }
        }
      }
      if writable && page <= 2 {
        menu.divide()
        if let field = fieldAt(column), let batch = inlineColumns, batch.supports(sourceRow(row), field) {
          if field != .name || rename.isHidden {
            menu.entry("inline.edit", "pencil", draftCheck == nil) { [weak self] in
              self?.beginInline(row, field)
            }
          }
          if batch.changed(sourceRow(row), field) {
            menu.entry("inline.revertCell", "arrow.uturn.backward", draftCheck == nil) {
              [weak self] in
              self?.revertInline(row: row, field: field)
            }
          }
        }
        if hasInlineChanges {
          menu.entry("inline.revert", "", revertColumn.isEnabled) { [weak self] in
            self?.revertSelectedColumn()
          }
          menu.entry(sqlBox.isHidden ? "index.preview" : "inline.hideSQL", "doc.text", showColumnSQL.isEnabled) { [weak self] in
            self?.toggleColumnSQL()
          }
          menu.entry("tableChange.saveChanges", "checkmark", saveColumns.isEnabled) { [weak self] in
            self?.saveColumnEdits()
          }
        }
        if !add.isHidden {
          menu.entry(page == 0 ? "ui.add_column" : "structure.new", "plus", add.isEnabled) { [weak self] in self?.addField() }
        }
        if !edit.isHidden {
          menu.entry(page == 1 ? "index.edit" : "structure.modify", "pencil", edit.isEnabled) {
            [weak self] in self?.editField()
          }
        }
        if !rename.isHidden {
          menu.entry("structure.rename", "", rename.isEnabled) { [weak self] in self?.renameField()
          }
        }
        if page == 0 && !shape.lite && acceptsInlineInput {
          menu.entry("structure.moveUp", "arrow.up", moveUp.isEnabled) { [weak self] in
            self?.moveSelected(-1)
          }
          menu.entry("structure.moveDown", "arrow.down", moveDown.isEnabled) { [weak self] in
            self?.moveSelected(1)
          }
          if draftCheck == nil && grid.rows.count > 1 { positionMenu(menu, source: row) }
        }
        if !drop.isHidden {
          menu.divide()
          menu.entry("structure.remove", "trash", drop.isEnabled) { [weak self] in self?.dropField()
          }
        }
      }
      menu.divide()
    }
    if page == 0, writable, !grid.rows.indices.contains(row) {
      menu.entry("ui.add_column", "plus", add.isEnabled) { [weak self] in self?.addField() }
      menu.divide()
    }
    menu.entry(
      hasInlineChanges ? "inline.originalDDL" : "structure.copy", "doc.on.doc", !ddl.isEmpty
    ) { [weak self] in self?.copyDDL() }
    menu.entry("ai.copySchema", "doc.on.doc", !analysisSections.isEmpty && !hasInlineChanges) { [weak self] in
      guard let self, let ws = self.workspace, let tab = destination.tab,
        !hasInlineChanges, !analysisSections.isEmpty else { return }
      let source = EditorCatalog.Scope(ws, tab)
      let dialect = SQLDialect(lite: shape.lite, serverVersion: ws.profile.str("serverVersion"))
      let schema = AIContext.schema(shape, sections: analysisSections)
      AIContext(dialect: dialect, database: shape.database, tables: [schema]).preview {
        self.attached && self.revision == version && !self.hasInlineChanges
          && ws.current === tab && ws.owner?.active === ws && EditorCatalog.Scope(ws, tab) == source
      }
    }
    menu.entry(Shortcuts.refreshView, "arrow.clockwise", canRefreshView) { [weak self] in self?.refreshView() }
    let selected = grid.table.selectedRow
    menu.requireTarget { [weak self] in
      guard let self, let ws = self.workspace else { return false }
      return ws.owner?.active === ws && self.attached && ws.current === self.destination.tab
        && (self.panel.surface == nil || ws.activeTool === self.panel)
        && self.panel.toolContent === self.root && !self.panel.submitting
        && self.revision == version && self.ready && self.grid.table.selectedRow == selected
        && ws.profile.num("revision") == self.profileRevision
        && SQL.sameName(ws.database, self.shape.database)
    }
    return menu
  }
}
