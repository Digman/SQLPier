import AppKit

/// Hosts a native field editor in the actual table cell. The table remains
/// responsible for scrolling, column resizing, selection and context menus.
final class InlineColumnCell: InlineFieldCell, NSTextFieldDelegate {
  private weak var inspector: Structure?
  private let column: InlineColumns.Field
  private let row: Int
  private let input = InlineTextField()
  private var checkbox: NSButton?
  private var original: String?
  private var modified = false

  init(_ owner: Structure, _ row: Int, _ column: InlineColumns.Field, title: String) {
    self.inspector = owner
    self.row = row
    self.column = column
    super.init(column == .nullable ? nil : input)
    let description = L("inline.editHint", ["column": owner.columns[row], "property": title])
    if column == .nullable {
      let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle))
      button.controlSize = .small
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
      checkbox.title = display
    } else if original == nil {
      input.stringValue = display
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
    inspector.grid.table.selectRowIndexes([row], byExtendingSelection: false)
    batch.set(row, column, checkbox?.state == .on ? "YES" : "NO")
    present()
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
    input.stringValue = text
    input.placeholderString = column == .defaultValue ? L("inline.empty") : nil
    input.isEditable = true
    input.isSelectable = true
    input.textColor = Design.text
    input.lineBreakMode = .byClipping
    input.cell?.isScrollable = true
    inspector.activeCell = self
    inspector.close.keyEquivalent = ""
    needsDisplay = true
    guard window.makeFirstResponder(input) else {
      finish(cancel: true)
      return
    }
    // Calling selectText on the control can end the edit just started by makeFirstResponder.
    input.currentEditor()?.selectAll(nil)
    if column == .defaultValue { inspector.describe(L("inline.default")) }
    if column == .type {
      let flags = batch.numericFlags(row)
      inspector.describe(flags.isEmpty ? L("design.typeHelp") : L("inline.flags", ["flags": flags]))
    }
  }

  func controlTextDidChange(_ notification: Notification) {
    guard let inspector, let batch = inspector.inlineColumns, original != nil else { return }
    batch.set(row, column, input.stringValue)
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
    let value = cancel ? old : input.stringValue
    original = nil
    inspector.activeCell = nil
    inspector.inlineColumns?.set(row, column, value)
    if input.currentEditor() != nil { _ = input.abortEditing() }
    input.isEditable = false
    input.isSelectable = false
    editing = false
    input.placeholderString = nil
    input.cell?.isScrollable = false
    input.lineBreakMode = .byTruncatingTail
    inspector.close.keyEquivalent = "\u{1b}"
    present()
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
    inspector.panel.makeFirstResponder(inspector.grid.table)
    if step != 0 { inspector.advanceInline(row: row, field: column, direction: step) }
    return true
  }
}
