import AppKit

/// Hosts a native field editor in the actual table cell. The table remains
/// responsible for scrolling, column resizing, selection and context menus.
final class InlineColumnCell: InlineFieldCell, NSComboBoxDelegate {
  private weak var inspector: Structure?
  private let column: InlineColumns.Field
  private let row: Int
  private let input: NSTextField
  private let line: Int
  private var originalType: InlineColumns.TypeDraft?
  private var checkbox: NSButton?
  private var original: String?
  private var modified = false

  init(_ owner: Structure, _ row: Int, _ column: InlineColumns.Field, title: String, editable: Bool) {
    self.inspector = owner
    self.line = row
    self.row = owner.sourceRow(row)
    self.column = column
    if column == .type || column == .defaultValue {
      let box = InlineTypePicker(frame: .zero)
      box.configureField(type: owner.inlineColumns?.value(self.row, .type) ?? "", defaults: column == .defaultValue, lite: owner.shape.lite)
      input = box
    } else { input = InlineTextField() }
    super.init(column.toggle ? nil : input)
    let description = L("inline.editHint", ["column": owner.columns[self.row], "property": title])
    if column.toggle {
      let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle))
      button.controlSize = .small
      button.isEnabled = editable
      button.setAccessibilityLabel(description)
      button.font = TextRole.result.font
      button.refusesFirstResponder = false
      checkbox = button
      addSubview(button)
    } else {
      input.font = TextRole.result.font
      input.isEditable = false
      input.isSelectable = false
      input.lineBreakMode = .byTruncatingTail
      input.setAccessibilityLabel(description)
      input.delegate = self
    }
    present()
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    if let checkbox {
      let w = min(bounds.width - 8, checkbox.intrinsicContentSize.width + 4)
      checkbox.frame = NSRect(x: 7, y: 0, width: max(1, w), height: bounds.height)
    }
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard original != nil || checkbox != nil else { return nil }
    return super.hitTest(point)
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard modified && !editing else { return }
    let color = backgroundStyle == .emphasized ? NSColor.selectedMenuItemTextColor : Design.accent
    color.withAlphaComponent(0.09).setFill()
    bounds.fill()
    color.setFill()
    NSRect(x: 0, y: 2, width: 2, height: bounds.height - 4).fill()
  }

  private func present() {
    guard let batch = inspector?.inlineColumns else { return }
    modified = batch.changed(row, column)
    let display = batch.display(row, column)
    if let checkbox {
      checkbox.state = batch.value(row, column) == "YES" ? .on : .off
      checkbox.title = column == .nullable ? display : ""
    } else if original == nil {
      input.stringValue = column == .type ? FieldSpec(batch.value(row, .type)).base : display
      input.textColor = modified ? Design.accent : Design.text
    }
    toolTip =
      (modified ? L("inline.modified") + " · " : "") + display
      + (column == .defaultValue ? "\n" + L("inline.default") : "")
    needsLayout = true
    needsDisplay = true
  }

  @objc private func toggle() {
    guard let inspector, let batch = inspector.inlineColumns,
      inspector.acceptsInlineInput && inspector.draftCheck == nil
    else {
      present()
      return
    }
    guard inspector.sourceRow(line) == row else { return }
    inspector.grid.table.selectRowIndexes([line], byExtendingSelection: false)
    batch.set(row, column, checkbox?.state == .on ? "YES" : "NO")
    present()
    if column != .nullable { inspector.reloadProperties(line, except: column) }
    inspector.inlineChanged()
  }

  func begin() {
    guard let inspector, let batch = inspector.inlineColumns, let window,
      original == nil, inspector.acceptsInlineInput, inspector.draftCheck == nil
    else { return }
    if let checkbox {
      checkbox.performClick(nil)
      return
    }
    let text = batch.value(row, column)
    original = text
    originalType = batch.typeDraft(row)
    input.stringValue = column == .type ? FieldSpec(text).base : text
    input.placeholderString = column == .defaultValue ? L("inline.empty") : nil
    input.isEditable = true
    input.isSelectable = true
    input.textColor = Design.text
    input.lineBreakMode = .byClipping
    input.cell?.isScrollable = true
    inspector.activeCell = self
    inspector.close.useLocalKey("")
    needsDisplay = true
    guard window.makeFirstResponder(input) else {
      finish(cancel: true)
      return
    }
    // Calling selectText on the control can end the edit just started by makeFirstResponder.
    input.currentEditor()?.selectAll(nil)
    if column == .defaultValue { inspector.describe(L("inline.default")) }
    if column == .type {
      let flags = batch.numericFlags(row).trimmingCharacters(in: .whitespaces)
      inspector.describe(flags.isEmpty ? L("design.typeHelp") : L("inline.flags", ["flags": flags]))
    }
  }

  func comboBoxSelectionDidChange(_ notification: Notification) {
    guard original != nil, let box = notification.object as? NSComboBox,
      let value = box.objectValueOfSelectedItem as? String else { return }
    input.stringValue = column == .defaultValue && box.indexOfSelectedItem == 0 ? "" : value
    updateDraft(selection: true)
  }

  func controlTextDidChange(_ notification: Notification) { updateDraft(selection: false) }

  private func updateDraft(selection: Bool) {
    guard let inspector, let batch = inspector.inlineColumns, original != nil,
      inspector.activeCell === self, let originalType else { return }
    if column == .type {
      let next = FieldSpec.editType(input.stringValue, previous: originalType.type, selection: selection)
      batch.editType(row, next, separateLength: originalType.separateLength)
      if selection && !SQL.sameName(input.stringValue, next) { input.stringValue = next }
      let table = inspector.grid.table
      let index = table.column(withIdentifier: .init(String(InlineColumns.Field.length.index(lite: false))))
      if index >= 0, let cell = table.view(atColumn: index, row: line, makeIfNecessary: false) as? InlineFieldCell {
        cell.textField?.stringValue = FieldSpec(next).length
      }
    } else if column == .length {
      batch.editLength(row, input.stringValue, from: originalType)
    } else { batch.set(row, column, input.stringValue) }
    modified = batch.changed(row, column)
    inspector.inlineChanged()
    needsDisplay = true
  }
  func controlTextDidEndEditing(_ notification: Notification) {
    let movement = notification.userInfo?["NSTextMovement"] as? Int
    finish(cancel: movement == NSTextMovement.cancel.rawValue)
  }

  func finish(cancel: Bool) {
    guard let old = original, let inspector, inspector.activeCell === self else { return }
    if cancel {
      if column == .length || column == .type, let originalType {
        inspector.inlineColumns?.editType(row, originalType.type, separateLength: originalType.separateLength)
      } else { inspector.inlineColumns?.set(row, column, old) }
    } else { updateDraft(selection: false) }
    original = nil
    originalType = nil
    inspector.activeCell = nil
    if input.currentEditor() != nil { _ = input.abortEditing() }
    input.isEditable = false
    input.isSelectable = false
    editing = false
    input.placeholderString = nil
    input.cell?.isScrollable = false
    input.lineBreakMode = .byTruncatingTail
    inspector.close.useLocalKey("\u{1b}")
    present()
    if column == .type || column == .length { inspector.reloadProperties(line, except: column) }
    inspector.inlineChanged()
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy action: Selector) -> Bool {
    guard !textView.hasMarkedText(), let inspector else { return false }
    let step: Int
    switch action {
    case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)):
      step = 0
    case #selector(NSResponder.insertTab(_:)): step = 1
    case #selector(NSResponder.insertBacktab(_:)): step = -1
    default: return false
    }
    finish(cancel: action == #selector(NSResponder.cancelOperation(_:)))
    inspector.panel.focus(inspector.grid.table)
    if step != 0 { inspector.advanceInline(row: line, field: column, direction: step) }
    return true
  }
}
