import AppKit

/// The same ordered mapping is used for an inline CREATE constraint and an
/// ALTER statement. Only a new SQLite table accepts inline foreign keys.
final class ForeignKeyEditor: NSObject, NSComboBoxDelegate {
  private let shape: TableShape
  private let columns: [String]
  private let newTable: Bool
  private let source: TableTarget?
  private let tablePicker: SchemaNamePicker
  var parent: NSComboBox { tablePicker.control }
  let root = Panel(Design.canvas)
  let name = field()
  let message = label("", 12)
  private let title = label(L("ui.foreign_key"), InterfaceType.panelTitle, .semibold)
  private let target = label("", InterfaceType.caption)
  private let caption = label(L("index.preview"), 12, .semibold)
  private let text = SQLPreview()
  private lazy var preview = scrollPane(text, horizontal: false)
  private let labels = ["structure.constraintName", "ui.parent_table", "ui.column", "ui.parent_column"]
    .map { label(L($0), 12, .medium) }
  private let deleting = label("ON DELETE", 12, .medium), updating = label("ON UPDATE", 12, .medium)
  private let onDelete: NSPopUpButton, onUpdate: NSPopUpButton
  private let mappings = DesignRows()
  private lazy var list = scrollPane(mappings, horizontal: false)
  private var pairs = [(local: NSPopUpButton, remote: NSComboBox, remove: Button)]()
  private var references = [String]()
  private var request = 0
  var submitting = false
  private lazy var append = Button(L("design.addMapping"), "plus") { [weak self] in
    self?.insert(local: nil, remote: "")
  }
  private lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(back))
  lazy var apply = NSButton(title: L("ui.save"), target: self, action: #selector(accept))
  var finish: ((String?) -> Void)?

  init(shape: TableShape, columns: [String], preselect: String?, tables: [String],
       newTable: Bool = false, source: TableTarget? = nil) {
    self.shape = shape
    self.columns = columns
    self.newTable = newTable
    self.source = source
    tablePicker = SchemaNamePicker(L("ui.parent_table"), names: tables, source: source)
    let actions = ForeignKeyDraft.Action.allCases.map { $0 == .implicit ? L("structure.default") : $0.rawValue }
    onDelete = popup(actions)
    onUpdate = popup(actions)
    super.init()
    target.stringValue = shape.target
    target.textColor = Design.muted
    name.delegate = self
    name.setAccessibilityLabel(labels[0].stringValue)
    tablePicker.select = { [weak self] table in
      self?.refresh()
      self?.readReferences(table)
    }
    tablePicker.changed = { [weak self] in
      self?.request += 1
      self?.updateReferences([])
      self?.refresh()
    }
    for control in [onDelete, onUpdate] {
      control.target = self
      control.action = #selector(refresh)
    }
    onDelete.setAccessibilityLabel("ON DELETE")
    onUpdate.setAccessibilityLabel("ON UPDATE")
    for caption in labels { root.add(caption) }
    text.isRichText = false
    text.textContainerInset = NSSize(width: 10, height: 8)
    text.font = TextRole.sql.font
    text.backgroundColor = Design.surface
    text.autoresizingMask = .width
    text.setAccessibilityLabel(caption.stringValue)
    list.borderType = .bezelBorder
    cancel.useLocalKey("\u{1b}")
    apply.useLocalKey("\r", .command)
    apply.bezelColor = Design.primary
    root.add(title, target, name, parent, list, append, deleting, onDelete, updating, onUpdate,
             caption, preview, message, cancel, apply)
    root.onResize = { [weak self] in self?.layout() }
    insert(local: preselect, remote: "id")
  }

  func load(_ draft: ForeignKeyDraft) {
    name.stringValue = draft.name
    tablePicker.reset(draft.parent)
    onDelete.selectItem(at: ForeignKeyDraft.Action.allCases.firstIndex(of: draft.delete) ?? 0)
    onUpdate.selectItem(at: ForeignKeyDraft.Action.allCases.firstIndex(of: draft.update) ?? 0)
    mappings.subviews.forEach { $0.removeFromSuperview() }
    pairs = []
    for pair in draft.pairs { insert(local: pair.local, remote: pair.remote) }
    readReferences(draft.parent)
  }

  private func insert(local: String?, remote: String) {
    guard !submitting else { return }
    let src = popup(columns)
    if let local { src.selectItem(withTitle: local) }
    else if let next = columns.first(where: { candidate in
      !pairs.contains(where: { SQL.sameName($0.local.titleOfSelectedItem, candidate) })
    }) { src.selectItem(withTitle: next) }
    src.setAccessibilityLabel(labels[2].stringValue)
    src.target = self
    src.action = #selector(refresh)
    let dst = NSComboBox()
    dst.completes = true
    dst.addItems(withObjectValues: references)
    dst.stringValue = remote
    dst.placeholderString = labels[3].stringValue
    dst.setAccessibilityLabel(labels[3].stringValue)
    dst.delegate = self
    let remove = Button("", "minus.circle", tip: L("design.remove")) { [weak self, weak src] in
      guard let self, !self.submitting, let i = self.pairs.firstIndex(where: { $0.local === src }),
        self.pairs.count > 1 else { return }
      let pair = self.pairs.remove(at: i)
      pair.local.removeFromSuperview()
      pair.remote.removeFromSuperview()
      pair.remove.removeFromSuperview()
      self.layoutMappings()
      self.refresh()
    }
    pairs.append((src, dst, remove))
    mappings.add(src, dst, remove)
    layoutMappings()
    mappings.scrollToVisible(src.frame)
    refresh()
  }

  private func readReferences(_ table: String) {
    request += 1
    let ticket = request
    if newTable && TableKeys.sameIdentifier(table, shape.table, lite: shape.lite) {
      updateReferences(columns)
      return
    }
    if !references.isEmpty { updateReferences([]) }
    guard let source, let ws = source.workspace, SQL.sameName(ws.database, source.database),
      StoredObject.valid(table) else { return }
    ws.readColumnNames(table, from: source) { [weak self] result in
      guard let self, self.request == ticket, SQL.sameName(self.parent.stringValue, table),
        (self.parent.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
      do {
        self.updateReferences(try result.get())
      } catch {
        self.tablePicker.allowResubmission()
        guard !self.submitting else { return }
        self.message.stringValue = error.localizedDescription
        self.message.toolTip = self.message.stringValue
        self.message.textColor = .systemRed
      }
    }
  }

  private func updateReferences(_ names: [String]) {
    references = names
    for pair in pairs {
      let text = pair.remote.stringValue
      pair.remote.removeAllItems()
      pair.remote.addItems(withObjectValues: names)
      pair.remote.stringValue = text
    }
  }

  func layout() {
    let w = root.bounds.width, h = root.bounds.height
    let inset = DialogActions.inset
    let width = floor((w - 3 * inset) / 2)
    title.box(inset, h - 37, 190, 23)
    target.box(inset + 190, h - 35, w - 2 * inset - 190, 20)
    let rhs = inset * 2 + width
    labels[0].box(inset, h - 65, width, 20)
    labels[1].box(rhs, h - 65, width, 20)
    name.box(inset, h - 96, width, 26)
    parent.box(rhs, h - 96, width, 26)
    labels[2].box(inset, h - 130, width, 20)
    labels[3].box(rhs - 23, h - 130, width - 146, 20)
    append.box(w - inset - 138, h - 135, 138, 29)
    let boundary = min(205, max(139, floor(h * 0.32)))
    list.box(inset, boundary + 50, w - 2 * inset, h - boundary - 190)
    layoutMappings()
    deleting.box(inset, boundary + 13, 94, 20)
    onDelete.box(inset + 96, boundary + 9, width - 96, 28)
    updating.box(rhs, boundary + 13, 94, 20)
    onUpdate.box(rhs + 96, boundary + 9, width - 96, 28)
    caption.box(inset, boundary - 19, w - 2 * inset, 20)
    preview.box(inset, 60, w - 2 * inset, boundary - 83)
    text.frame.size.width = preview.contentSize.width
    let edge = DialogActions(width: w, centerY: 28).trailing([(cancel, 96), (apply, 110)])
    message.box(inset, 17, edge - inset - DialogActions.gap, 22)
  }
  private func layoutMappings() {
    let width = max(410, list.contentSize.width)
    mappings.frame.size = NSSize(width: width, height: 10 + CGFloat(pairs.count) * 36)
    let half = (width - 60) / 2
    for (i, pair) in pairs.enumerated() {
      let y = 5 + CGFloat(i) * 36
      pair.local.box(7, y, half, 28)
      pair.remote.box(half + 17, y + 1, half, 26)
      pair.remove.box(width - 35, y, 29, 28)
      pair.remove.isEnabled = !submitting && pairs.count > 1
    }
    append.isEnabled = !submitting && pairs.count < columns.count
  }

  var model: ForeignKeyDraft {
    ForeignKeyDraft(name: name.stringValue, parent: parent.stringValue, pairs: pairs.map {
      ForeignKeyDraft.Pair(local: $0.local.titleOfSelectedItem ?? "", remote: $0.remote.stringValue)
    }, delete: ForeignKeyDraft.Action(rawValue: onDelete.titleOfSelectedItem ?? "") ?? .implicit,
       update: ForeignKeyDraft.Action(rawValue: onUpdate.titleOfSelectedItem ?? "") ?? .implicit)
  }

  func sql() throws -> String {
    guard newTable || !shape.lite else { throw PierError(L("structure.invalid")) }
    let clause = try model.declaration(shape, columns: columns)
    return newTable ? clause : "ALTER TABLE " + shape.target + " ADD " + clause + ";"
  }

  func controlTextDidChange(_ obj: Notification) { refresh() }
  func comboBoxSelectionDidChange(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in self?.refresh() }
  }
  @objc func refresh() {
    guard !submitting else { return }
    let sql = try? sql()
    text.showSQL(sql ?? "", lite: shape.lite)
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
