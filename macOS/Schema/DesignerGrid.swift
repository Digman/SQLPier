import AppKit

class FieldTable: EditableTable {
  private var insertingField = false
  private var fittedWidth: CGFloat = 0

  func configureFieldGrid() {
    style = .plain
    rowHeight = max(32, Preferences.gridHeight)
    headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 25))
    gridStyleMask = []
    columnAutoresizingStyle = .noColumnAutoresizing
    intercellSpacing = NSSize(width: 3, height: 1)
    usesAlternatingRowBackgroundColors = true
    allowsColumnReordering = false
    setAccessibilityLabel(L("ui.columns"))
  }

  static func numberCell(_ row: Int, invalid: Bool = false) -> InlineFieldCell {
    let n = label(String(row + 1), 12)
    n.font = .monospacedDigitSystemFont(ofSize: InterfaceType.body, weight: .regular)
    n.alignment = .center
    n.textColor = invalid ? .systemRed : Design.muted
    return InlineFieldCell(n)
  }

  // Size only when the viewport changes. A draft edit must not reset user-resized columns.
  func fitFields(_ basic: [NSTableColumn], flexible: [NSTableColumn], reset: Bool = false) {
    let width = floor(enclosingScrollView?.contentSize.width ?? 0)
    guard width > 0, reset || width != fittedWidth, !flexible.isEmpty else { return }
    fittedWidth = width
    let total = basic.reduce(CGFloat(0)) { $0 + $1.width + intercellSpacing.width }
    var remaining = width - total - 4
    for (index, column) in flexible.enumerated() {
      let share = index == flexible.count - 1 ? remaining : floor(remaining / CGFloat(flexible.count + 1 - index))
      let old = column.width
      column.width = max(column.minWidth, old + share)
      remaining -= column.width - old
    }
  }

  func revealField(row: Int, column: Int, in page: NSView) {
    enclosingScrollView?.layoutSubtreeIfNeeded()
    scrollRowToVisible(row)
    scrollColumnToVisible(column)
    layoutSubtreeIfNeeded()
    // A narrow workspace scrolls the whole tool as well as the table inside it.
    page.scrollToVisible(convert(frameOfCell(atColumn: column, row: row), to: page))
  }

  // The first click can place a checkbox or picker under the second click.
  func handleInsertion(_ event: NSEvent, at point: NSPoint, add: () -> Void) -> Bool {
    if event.clickCount == 1 {
      insertingField = belowLastRow(point)
      if insertingField { add() }
    }
    return insertingField
  }
}

final class DesignerTable: FieldTable {
  private var designer: TableDesigner? {
    guard isEnabled, let owner = delegate as? TableDesigner, !owner.panel.submitting,
      !owner.panel.showingReceipt, owner.activeSection == 0 else { return nil }
    return owner
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let designer, designer.panel.focus(self) else { return nil }
    let line = row(at: convert(event.locationInWindow, from: nil))
    let menu = NSMenu()
    menu.entry("ui.add_column", "plus") { [weak designer] in designer?.addField() }
    if designer.fields.indices.contains(line) {
      designer.select(line)
      menu.entry("design.duplicate", "plus.square.on.square") { [weak designer] in designer?.duplicateField() }
      menu.entry("design.paste", "doc.on.clipboard") { [weak designer] in designer?.paste.performAction() }
      menu.divide()
      menu.entry("structure.moveUp", "arrow.up", designer.up.isEnabled) { [weak designer] in designer?.move(-1) }
      menu.entry("structure.moveDown", "arrow.down", designer.down.isEnabled) { [weak designer] in designer?.move(1) }
      menu.entry("design.remove", "minus", designer.remove.isEnabled) { [weak designer] in designer?.removeField() }
    }
    return menu
  }

  override func mouseDown(with event: NSEvent) {
    guard let designer,
      event.modifierFlags.intersection([.control, .command, .shift, .option]).isEmpty
    else { super.mouseDown(with: event); return }
    let point = convert(event.locationInWindow, from: nil)
    if handleInsertion(event, at: point, add: designer.addField) { return }
    let line = row(at: point), index = column(at: point)
    guard line >= 0, index >= 0,
      let cell = view(atColumn: index, row: line, makeIfNecessary: true) as? InlineFieldCell,
      let input = cell.textField, input.isEnabled, input.isEditable
    else { super.mouseDown(with: event); return }
    designer.select(line)
    // Keep native caret placement, word selection and combo buttons inside the control.
    if input.bounds.contains(input.convert(event.locationInWindow, from: nil)) {
      input.mouseDown(with: event)
    } else if input.currentEditor() == nil && designer.panel.focus(input) {
      input.currentEditor()?.selectAll(nil)
    }
  }
}

extension TableDesigner {
  enum Property: String, CaseIterable {
    case number = "#", name = "ui.name", type = "ui.type", length = "design.length"
    case unsigned = "options.unsigned", required = "design.required", primary = "design.primary"
    case auto = "design.auto", unique = "design.unique", value = "structure.default", note = "structure.comment"
    case charset = "options.charset", collation = "options.collation", update = "design.update"
    case zerofill = "design.zero", binary = "design.binary"

    var check: WritableKeyPath<ColumnDraft, Bool>? {
      switch self {
      case .primary: return \.primary
      case .required: return \.required
      case .auto: return \.automatic
      case .unique: return \.unique
      case .unsigned: return \.unsigned
      case .zerofill: return \.zerofill
      case .binary: return \.binary
      case .update: return \.onUpdate
      default: return nil
      }
    }
    var advanced: Bool { [.charset, .collation, .update, .zerofill, .binary].contains(self) }
    var mysql: Bool { advanced || self == .unsigned || self == .note }
    var width: CGFloat {
      switch self {
      case .number: return 50
      case .name: return 116
      case .type: return 111
      case .length: return 64
      case .value: return 106
      case .note: return 126
      case .charset: return 126
      case .collation: return 186
      default: return max(46, ceil((L(rawValue) as NSString).size(withAttributes: [.font: InterfaceType.actionFont]).width) + 16)
      }
    }
  }

  func buildFields() {
    for property in Property.allCases where !lite || !property.mysql {
      let key = property.rawValue
      let column = NSTableColumn(identifier: .init(key))
      column.headerCell = ColumnTitle(textCell: property == .number ? key : L(property == .name ? "ui.column" : key))
      let flexible = [.name, .type, .value, .note].contains(property)
      column.width = property.width
      column.minWidth = flexible ? 90 : property.width - 3
      column.resizingMask = [.userResizingMask]
      column.headerCell.alignment = property == .number || property.check != nil ? .center : .left
      column.isHidden = property.advanced
      grid.addTableColumn(column)
    }
  }

  func fitFieldColumns() {
    let basic = grid.tableColumns.filter { Property(rawValue: $0.identifier.rawValue)?.advanced == false }
    let flexible = [Property.name, .type, .value, .note].compactMap {
      grid.tableColumn(withIdentifier: .init($0.rawValue))
    }
    grid.fitFields(basic, flexible: flexible)
  }

  func toggleAdvanced() {
    guard panel.focus(nil) else { return }
    advanced.selected.toggle()
    for column in grid.tableColumns where Property(rawValue: column.identifier.rawValue)?.advanced == true {
      column.isHidden = !advanced.selected
    }
    if advanced.selected {
      grid.scrollColumnToVisible(grid.column(withIdentifier: .init(Property.charset.rawValue)))
    } else { grid.scrollColumnToVisible(0) }
  }

  func fieldEnabled(_ p: Property, _ c: ColumnDraft) -> Bool {
    let primary = keys.indexedPrimary
    switch p {
    case .required: return !c.primary && !primary.contains(c.id) && !c.automatic
    case .primary: return primary.isEmpty
    case .unique: return !keys.isUnique(c.id)
    case .length:
      let base = FieldSpec(c.type).base
      return FieldSpec.lengths.contains(base) || (!lite && FieldSpec.integers.contains(base))
    case .auto:
      if c.automatic { return true }
      let valid = lite ? c.type == "INTEGER" : FieldSpec.integers.contains(FieldSpec(c.type).base)
      let ids = keys.primaryIDs(fields)
      return valid && (ids.isEmpty || ids == [c.id]) && c.value.isEmpty && !fields.contains(where: \.automatic)
    case .unsigned: return !c.zerofill && (c.unsigned || ColumnDraft.numericType(c.type))
    case .zerofill: return c.zerofill || ColumnDraft.numericType(c.type)
    case .update: return c.onUpdate || FieldSpec.clock(c.type) != nil
    case .binary: return c.binary || (ColumnDraft.characterType(c.type) && c.encoding.collation.isEmpty)
    case .charset: return options.server != nil && (ColumnDraft.characterType(c.type) || !c.encoding.inherit)
    case .collation: return !c.binary && !c.encoding.charset.isEmpty && options.server != nil
    case .value: return !c.automatic
    default: return true
    }
  }

  func fieldCell(_ column: NSTableColumn, row: Int) -> NSView? {
    guard fields.indices.contains(row), let p = Property(rawValue: column.identifier.rawValue) else { return nil }
    let c = fields[row]
    let title = "\(row + 1) · " + column.title
    if p == .number { return FieldTable.numberCell(row, invalid: invalidField == c.id) }
    if let key = p.check {
      let b = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle(_:)))
      b.identifier = column.identifier
      b.tag = row
      b.setAccessibilityLabel(title)
      let primary = c.primary || keys.indexedPrimary.contains(c.id)
      let enforced = (p == .required && (primary || c.automatic)) || (p == .primary && primary)
        || (p == .unique && keys.isUnique(c.id)) || (p == .unsigned && c.zerofill)
      b.state = enforced || c[keyPath: key] ? .on : .off
      b.isEnabled = fieldEnabled(p, c)
      let managed = (p == .primary && !keys.indexedPrimary.isEmpty) || (p == .unique && keys.isUnique(c.id))
      b.toolTip = b.isEnabled ? column.title : L(managed ? "design.keySource" : p == .auto ? "design.autoHint" : "inline.bound")
      return FieldCheckCell(b)
    }
    if p == .charset || p == .collation {
      let current = p == .charset ? c.encoding.charset : c.encoding.collation
      let fallback = L(p == .charset ? "options.table" : "options.auto")
      let choice = FieldChoice(current.isEmpty ? fallback : current, label: title)
      choice.isEnabled = fieldEnabled(p, c)
      choice.choices = { [weak self] in
        guard let server = self?.options.server else { return [] }
        let values = p == .charset ? server.charsets : (server.collations[c.encoding.charset] ?? [])
        return [(fallback, "")] + values.map { ($0, $0) }
      }
      choice.changed = { [weak self] value in
        guard let self, let row = self.fields.firstIndex(where: { $0.id == c.id }),
          !self.panel.submitting, self.fields[row].encoding == c.encoding else { return }
        if p == .charset && c.encoding.charset != value { self.fields[row].encoding = CharacterOptions(charset: value) }
        if p == .collation { self.fields[row].encoding.collation = value }
        self.refreshRow(row)
        self.refresh()
      }
      return choice
    }
    let spec = FieldSpec(c.type)
    let input: NSTextField
    if p == .type || p == .value {
      let box = InlineTypePicker(frame: .zero)
      box.configureField(type: c.type, defaults: p == .value, lite: lite)
      box.stringValue = p == .type ? spec.base : c.value
      box.delegate = self
      input = box
    } else {
      input = InlineTextField(string: p == .name ? c.name : p == .length ? spec.length : c.comment)
      input.toolTip = input.stringValue
      input.delegate = self
    }
    input.isEnabled = fieldEnabled(p, c)
    input.identifier = column.identifier
    input.tag = row
    input.setAccessibilityLabel(title)
    if p == .type || p == .length { input.font = .monospacedSystemFont(ofSize: 12, weight: .regular) }
    return InlineFieldCell(input)
  }

  func refreshRow(_ row: Int, except field: Property? = nil) {
    guard fields.indices.contains(row) else { return }
    let positions = grid.tableColumns.indices.filter { index in
      let column = grid.tableColumns[index]
      return !column.isHidden && column.identifier.rawValue != field?.rawValue
    }
    grid.reloadData(forRowIndexes: [row], columnIndexes: IndexSet(positions))
  }

  @objc func toggle(_ sender: NSButton) {
    guard let name = sender.identifier?.rawValue, let property = Property(rawValue: name),
      let key = property.check, fields.indices.contains(sender.tag), !panel.submitting,
      fieldEnabled(property, fields[sender.tag]) else { return }
    let row = sender.tag
    select(row)
    fields[row][keyPath: key] = sender.state == .on
    updateBlankRow(after: row)
    if property == .auto && sender.state == .on && keys.indexedPrimary.isEmpty { fields[row].primary = true }
    if property == .primary && sender.state == .off { fields[row].automatic = false }
    refreshRow(row)
    if property == .auto || property == .primary {
      // Only the auto-increment choice depends on other rows' primary keys.
      let column = grid.column(withIdentifier: .init(Property.auto.rawValue))
      var others = IndexSet(fields.indices)
      others.remove(row)
      if !others.isEmpty { grid.reloadData(forRowIndexes: others, columnIndexes: [column]) }
    }
    refresh()
  }

  func controlTextDidBeginEditing(_ n: Notification) {
    guard let input = n.object as? NSTextField, input.identifier != nil, fields.indices.contains(input.tag),
      input !== tableName, input !== tableNote else { return }
    select(input.tag)
    editing = fields[input.tag]
  }

  func controlTextDidChange(_ n: Notification) {
    guard let input = n.object as? NSTextField else { return }
    if input !== tableNote && input !== tableName { setInput(input, selection: false) }
    refreshAfterTyping()
  }

  func comboBoxSelectionDidChange(_ notification: Notification) {
    guard let box = notification.object as? NSComboBox,
      let option = box.objectValueOfSelectedItem as? String else { return }
    let clear = box.identifier?.rawValue == Property.value.rawValue && box.indexOfSelectedItem == 0
    box.stringValue = clear ? "" : option
    setInput(box, selection: true)
    refresh()
  }

  private func setInput(_ input: NSTextField, selection: Bool) {
    let i = input.tag
    guard fields.indices.contains(i), let key = input.identifier?.rawValue, let p = Property(rawValue: key) else { return }
    select(i)
    let text = input.stringValue
    let previous = editing.flatMap { $0.id == fields[i].id ? $0.type : nil } ?? fields[i].type
    switch p {
    case .name: fields[i].name = text
    case .note: fields[i].comment = text
    case .value: fields[i].value = text
    case .type:
      let type = FieldSpec.editType(text, previous: previous, selection: selection)
      guard type != fields[i].type else { return }
      fields[i].type = type
      // AppKit 刷新整行会结束该行的现场文本编辑，包括组合输入。
      let length = grid.column(withIdentifier: .init(Property.length.rawValue))
      if let cell = grid.view(atColumn: length, row: i, makeIfNecessary: false) as? InlineFieldCell {
        cell.textField?.stringValue = FieldSpec(type).length
        cell.textField?.isEnabled = fieldEnabled(.length, fields[i])
      }
      if input.currentEditor() == nil {
        input.stringValue = FieldSpec(type).base
        refreshRow(i, except: .type)
      }
    case .length: fields[i].type = FieldSpec.compose(FieldSpec(previous).base, length: text)
    default: return
    }
    updateBlankRow(after: i)
  }

  private func updateBlankRow(after row: Int) {
    if row == fields.count - 1 && !fields[row].blank {
      fields.append(ColumnDraft(name: "", type: "VARCHAR(255)"))
    } else if row == fields.count - 2 && fields[row].blank && fields[row + 1].blank {
      fields.removeLast()
    } else { return }
    grid.noteNumberOfRowsChanged()
  }

  func controlTextDidEndEditing(_ notification: Notification) {
    if let input = notification.object as? NSTextField, let original = editing,
      fields.indices.contains(input.tag), fields[input.tag].id == original.id,
      let key = input.identifier?.rawValue, let p = Property(rawValue: key) {
      if (notification.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.cancel.rawValue {
        fields[input.tag] = original
        updateBlankRow(after: input.tag)
        refreshRow(input.tag)
        refresh()
      } else {
        if p == .type { input.stringValue = FieldSpec(fields[input.tag].type).base }
        if p == .note || p == .name { input.toolTip = input.stringValue }
        if p == .length || p == .value || p == .type { refreshRow(input.tag, except: p) }
      }
    }
    editing = nil
    if preview.refreshPending { refresh() }
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy action: Selector) -> Bool {
    guard !textView.hasMarkedText() else { return false }
    let forward = action == #selector(NSResponder.insertTab(_:))
    let backward = action == #selector(NSResponder.insertBacktab(_:))
    if !lite, tableNote.isEnabled, !tableNote.isHiddenOrHasHiddenAncestor {
      if control === tableName && forward { return panel.focus(tableNote) }
      if control === tableNote && backward { return panel.focus(tableName) }
    }
    if forward, control === (lite ? tableName : tableNote), activeSection == 0, !fields.isEmpty {
      focusField(0, .name)
      return true
    }
    guard let key = control.identifier?.rawValue,
      let p = Property(rawValue: key), fields.indices.contains(control.tag) else { return false }
    let cancel = action == #selector(NSResponder.cancelOperation(_:))
    let enter = action == #selector(NSResponder.insertNewline(_:))
    guard cancel || enter || backward || forward else { return false }
    let row = control.tag
    if cancel, let original = editing, original.id == fields[row].id {
      editing = nil
      _ = control.abortEditing()
      fields[row] = original
      updateBlankRow(after: row)
      refreshRow(row)
      refresh()
    }
    guard panel.focus(grid), !cancel && !enter else { return true }
    let order: [Property] = lite ? [.name, .type, .length, .value] : [.name, .type, .length, .value, .note]
    guard let index = order.firstIndex(of: p) else { return true }
    if backward && row == 0 && index == 0 { return panel.focus(lite ? tableName : tableNote) }
    let step = backward ? -1 : 1
    var offset = row * order.count + index + step
    while offset >= 0 && offset < fields.count * order.count {
      let next = offset / order.count, property = order[offset % order.count]
      if fieldEnabled(property, fields[next]) { focusField(next, property); return true }
      offset += step
    }
    return true
  }

  func focusField(_ row: Int, _ property: Property) {
    let col = grid.column(withIdentifier: .init(property.rawValue))
    guard col >= 0, fields.indices.contains(row) else { return }
    select(row)
    grid.revealField(row: row, column: col, in: body)
    if let cell = grid.view(atColumn: col, row: row, makeIfNecessary: true) as? InlineFieldCell,
      let input = cell.textField, input.isEnabled, panel.focus(input) { input.currentEditor()?.selectAll(nil) }
  }
}
