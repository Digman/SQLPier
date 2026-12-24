import AppKit

/// Uses the same structure window as column and index editing. The preview
/// and the submitted statement are always derived from these four controls.
final class ForeignKeyEditor: NSObject, NSComboBoxDelegate {
  private let shape: TableShape
  private let columns: [String]
  let root = Panel(Design.canvas)
  let name = field(), parent = NSComboBox(), key = field("id")
  let column: NSPopUpButton
  let message = label("", 12)
  private let title = label(L("ui.foreign_key"), InterfaceType.panelTitle, .semibold)
  private let target = label("", InterfaceType.caption)
  private let caption = label(L("index.preview"), 12, .semibold)
  private let text = NSTextView()
  private lazy var preview = scrollPane(text, horizontal: false)
  private let labels = [
    "structure.constraintName", "ui.column", "ui.parent_table", "ui.parent_column",
  ]
  .map { label(L($0), 12, .medium) }
  private lazy var fields: [NSControl] = [name, column, parent, key]
  private lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(back))
  lazy var apply = NSButton(title: L("ui.save"), target: self, action: #selector(accept))
  var finish: ((String?) -> Void)?

  init(shape: TableShape, columns: [String], preselect: String?, tables: [String]) {
    self.shape = shape
    self.columns = columns
    column = popup(columns)
    super.init()
    if let preselect, columns.contains(preselect) { column.selectItem(withTitle: preselect) }
    column.target = self
    column.action = #selector(refresh)
    target.stringValue = shape.target
    target.textColor = Design.muted
    parent.isEditable = true
    parent.completes = true
    parent.addItems(withObjectValues: tables)
    name.delegate = self
    parent.delegate = self
    key.delegate = self
    for (field, caption) in zip(fields, labels) {
      field.setAccessibilityLabel(caption.stringValue)
      root.add(caption, field)
    }
    text.isEditable = false
    text.isRichText = false
    text.textContainerInset = NSSize(width: 10, height: 8)
    text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    text.textColor = Design.keyword
    text.backgroundColor = Design.surface
    text.autoresizingMask = .width
    text.setAccessibilityLabel(caption.stringValue)
    cancel.keyEquivalent = "\u{1b}"
    apply.keyEquivalent = "\r"
    apply.keyEquivalentModifierMask = .command
    apply.bezelColor = Design.primary
    root.add(title, target, caption, preview, message, cancel, apply)
    root.onResize = { [weak self] in self?.layout() }
    refresh()
  }

  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let inset = DialogActions.inset
    let gap = DialogActions.gap
    let width = floor((w - 3 * inset) / 2)
    title.box(inset, h - 37, 190, 23)
    target.box(inset + 190, h - 35, w - 2 * inset - 190, 20)
    for (i, field) in fields.enumerated() {
      let x = inset + CGFloat(i % 2) * (width + inset)
      let y = h - 103 - CGFloat(i / 2) * 67
      labels[i].box(x, y + 31, width, 19)
      field.box(x, y, width, 28)
    }
    caption.box(inset, h - 209, w - 2 * inset, 20)
    preview.box(inset, 60, w - 2 * inset, h - 275)
    text.frame.size.width = preview.contentSize.width
    let edge = DialogActions(width: w, centerY: 28).trailing([(cancel, 96), (apply, 110)])
    message.box(inset, 17, edge - inset - gap, 22)
  }

  func sql() throws -> String {
    guard !shape.lite, !shape.view, let local = column.titleOfSelectedItem,
      columns.contains(where: { SQL.sameName($0, local) }),
      [name, parent, key].allSatisfy({
        StoredObject.valid($0.stringValue) && $0.stringValue.unicodeScalars.count <= 64
      })
    else { throw PierError(L("structure.invalid")) }
    return "ALTER TABLE " + shape.target + " ADD CONSTRAINT " + SQL.ident(name.stringValue)
      + "\n  FOREIGN KEY (" + SQL.ident(local) + ") REFERENCES "
      + SQL.qualified(shape.database, parent.stringValue) + " (" + SQL.ident(key.stringValue) + ");"
  }

  func controlTextDidChange(_ obj: Notification) { refresh() }
  func comboBoxSelectionDidChange(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in self?.refresh() }
  }
  @objc func refresh() {
    let sql = try? sql()
    text.string = sql ?? ""
    apply.isEnabled = sql != nil
    message.textColor = Design.muted
    message.stringValue = sql == nil ? L("tableChange.foreignHint") : L("structure.preview")
    message.toolTip = message.stringValue
  }
  @objc private func back() { finish?(nil) }
  @objc func accept() {
    refresh()
    if apply.isEnabled { finish?(text.string) }
  }
}
