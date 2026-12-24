import AppKit

final class RowEditorPanel: NSPanel {
  weak var owner: RowEditor?
  override func cancelOperation(_ sender: Any?) { owner?.cancel() }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if let owner, attachedSheet == nil {
      switch Chord(event) {
      case Chord("w", .command): owner.cancel()
      case Chord("f", .command): makeFirstResponder(owner.search)
      case Chord("\r", .command): owner.draft()
      default: return super.performKeyEquivalent(with: event)
      }
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

final class RowEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate,
  NSSearchFieldDelegate
{
  weak var source: QueryPane?
  let context: RowContext
  var model: RowMutation
  let panel = RowEditorPanel(
    contentRect: NSRect(x: 0, y: 0, width: 790, height: 554),
    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  let root = Panel(Design.canvas), header = Panel(Design.surface),
    footer = Panel(.windowBackgroundColor)
  let detail = Panel(Design.surface), search = NSSearchField()
  let title = label("", InterfaceType.panelTitle, .semibold),
    hint = label("", InterfaceType.caption)
  let rows = NSTableView(), empty = label(L("row.findNone"), 13, .medium)
  lazy var table = scrollPane(rows, horizontal: false)
  let active = label("", 12, .semibold), type = label("", 11.5), mode = popup([])
  let text = NSTextView(), help = label("", 11), status = label("", 11.5)
  lazy var editor = scrollPane(text, horizontal: false)
  lazy var abort = NSButton(title: L("ui.cancel"), target: self, action: #selector(cancel))
  lazy var preview = NSButton(title: L("row.draft"), target: self, action: #selector(draft))
  lazy var submit = NSButton(title: L("row.check"), target: self, action: #selector(review))
  lazy var previous = Button("", "chevron.up", tip: L("field.columnPrev")) { [weak self] in
    self?.step(-1)
  }
  lazy var next = Button("", "chevron.down", tip: L("field.columnNext")) { [weak self] in
    self?.step(1)
  }
  let undo = UndoManager()
  private var saved = [Int: [RowMutation.Mode: String]]()
  private(set) var visible = [Int]()
  var current: Int? { visible.indices.contains(rows.selectedRow) ? visible[rows.selectedRow] : nil }

  init(_ tab: QueryPane, context: RowContext, model: RowMutation) {
    source = tab
    self.context = context
    self.model = model
    super.init()
    let action: String
    let detailKey: String
    switch model.action {
    case .insert:
      action = "ui.insert_row"
      detailKey = "row.insertHint"
    case .duplicate:
      action = "ui.duplicate_row"
      detailKey = "row.duplicateHint"
    case .update:
      action = model.batch ? "row.batch" : "row.edit"
      detailKey = model.batch ? "row.batchHint" : "row.keyHint"
    }
    panel.title = L(action).trimmingCharacters(in: CharacterSet(charactersIn: "…"))
    panel.owner = self
    panel.isReleasedWhenClosed = false
    panel.contentMinSize = NSSize(width: 694, height: 440)
    panel.contentView = root
    title.stringValue = tab.profile.str("name") + "   /   " + model.target
    title.toolTip = title.stringValue
    hint.stringValue = L(detailKey, ["n": String(model.records.count)])
    hint.toolTip = hint.stringValue
    search.placeholderString = L("row.search")
    search.setAccessibilityLabel(L("row.search"))
    search.sendsSearchStringImmediately = true
    search.delegate = self
    for item in [type, hint, help, status, empty] { item.textColor = .secondaryLabelColor }
    empty.alignment = .center
    header.edges = .minYEdge
    footer.edges = .maxYEdge
    detail.edges = .maxYEdge
    root.add(header, table, empty, detail, editor, help, footer)
    header.add(title, hint, search)
    footer.add(status, preview, abort, submit)
    detail.add(previous, next, active, type, mode)
    mode.target = self
    mode.action = #selector(pickMode)
    mode.setAccessibilityLabel(L("row.mode"))
    rows.style = .fullWidth
    rows.usesAlternatingRowBackgroundColors = true
    rows.allowsColumnReordering = false
    rows.allowsMultipleSelection = false
    rows.allowsEmptySelection = false
    rows.columnAutoresizingStyle = .noColumnAutoresizing
    rows.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 450, height: 24))
    rows.intercellSpacing = NSSize(width: 0, height: 1)
    rows.rowHeight = 26
    for (index, key) in ["ui.column", "ui.type", "row.mode", "ui.value"].enumerated() {
      let column = NSTableColumn(identifier: .init(String(index)))
      column.headerCell = ColumnTitle(textCell: L(key))
      column.title = L(key)
      column.minWidth = 64
      column.isEditable = false
      rows.addTableColumn(column)
    }
    rows.delegate = self
    rows.dataSource = self
    rows.target = self
    rows.doubleAction = #selector(editSelected)
    rows.toolTip = L("row.valueHint")
    text.isRichText = false
    text.isAutomaticQuoteSubstitutionEnabled = false
    text.isAutomaticDashSubstitutionEnabled = false
    text.isAutomaticSpellingCorrectionEnabled = false
    text.isContinuousSpellCheckingEnabled = false
    text.isAutomaticLinkDetectionEnabled = false
    text.isAutomaticDataDetectionEnabled = false
    text.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
    text.textContainerInset = NSSize(width: 12, height: 10)
    text.backgroundColor = Design.canvas
    text.insertionPointColor = Design.accent
    text.isVerticallyResizable = true
    text.isHorizontallyResizable = false
    text.autoresizingMask = [.width]
    text.textContainer?.widthTracksTextView = true
    text.textContainer?.containerSize = NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude)
    text.allowsUndo = true
    text.delegate = self
    abort.keyEquivalent = "\u{1b}"
    for button in [abort, preview, submit] { button.bezelStyle = .rounded }
    preview.toolTip = L("row.draft") + "   ⌘↩"
    root.onResize = { [weak self] in self?.layout() }
    layout()
    reload(prefer: model.columns.firstIndex { !$0.rule.generated && !$0.primary && !$0.automatic })
    panel.initialFirstResponder = rows
  }

  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let edit = max(90, min(240, floor((h - 110) * 0.26)))
    let y = edit + 123
    header.box(0, h - 58, w, 58)
    title.box(16, 29, w - 280, 19)
    hint.box(16, 9, w - 280, 17)
    search.box(w - 244, 15, 228, 28)
    table.box(0, y, w, h - 58 - y)
    empty.box(10, (y + h - 58) / 2 - 12, w - 20, 24)
    let usable = table.contentSize.width
    let first = floor(usable * 0.25)
    let second = floor(usable * 0.18)
    for (c, width) in zip(rows.tableColumns, [first, second, 144, usable - first - second - 144]) {
      c.width = width
    }
    detail.box(0, y - 42, w, 42)
    previous.box(7, 6, 28, 30)
    next.box(previous.frame.maxX + DialogActions.iconGap, 6, 28, 30)
    active.box(72, 12, first, 18)
    type.box(84 + first, 12, w - first - 285, 18)
    type.alignment = .right
    mode.box(w - 187, 6, 174, 29)
    editor.box(0, 81, w, edit)
    text.frame = editor.contentView.bounds
    help.box(16, 58, w - 32, 20)
    footer.box(0, 0, w, 52)
    let edge = DialogActions(width: w, centerY: 26).trailing([
      (preview, 152), (abort, 97), (submit, 130),
    ])
    status.box(16, 15, edge - 16 - DialogActions.gap, 20)
  }

  func controlTextDidChange(_ obj: Notification) { reload(prefer: current) }
  func reload(prefer: Int? = nil) {
    let q = search.stringValue
    visible = model.columns.indices.filter { i in
      let c = model.columns[i]
      return q.isEmpty || c.name.localizedCaseInsensitiveContains(q)
        || c.type.localizedCaseInsensitiveContains(q)
    }
    rows.reloadData()
    empty.isHidden = !visible.isEmpty
    if let i = visible.firstIndex(of: prefer ?? -1) ?? visible.indices.first {
      rows.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
      rows.scrollRowToVisible(i)
    }
    load()
  }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
  func tableViewSelectionDidChange(_ obj: Notification) { load() }
  func modeName(_ mode: RowMutation.Mode, _ c: RowMutation.Column) -> String {
    switch mode {
    case .omit:
      if c.rule.generated { return L("row.generated") }
      if model.action == .update { return L("row.keep") }
      return L(c.automatic ? "row.auto" : "row.default")
    case .emptyBytes: return L("field.emptyBinary")
    case .databaseDefault: return L("row.resetDefault")
    case .source: return L("row.source")
    case .text: return L("row.text")
    case .null: return "NULL"
    case .hex: return L("row.hex")
    }
  }

  private func snippet(_ i: Int) -> String {
    let input = model.inputs[i]
    let c = model.columns[i]
    switch input.mode {
    case .text: return input.text.isEmpty ? L("field.empty") : String(input.text.prefix(220))
    case .hex: return input.text.isEmpty ? L("field.emptyBinary") : String(input.text.prefix(220))
    case .null: return "NULL"
    case .emptyBytes: return L("field.emptyBinary")
    case .databaseDefault: return "DEFAULT"
    case .source, .omit:
      if model.mixed.contains(i) { return L("row.mixed") }
      if input.mode == .source || model.action == .update, let old = c.original {
        if old.binary {
          return "0x" + FieldCodec.hex(old.data.prefix(60)) + (old.byteCount > 60 ? "…" : "")
        }
        if old == .text("") { return L("field.empty") }
        return String(old.raw.prefix(220))
      }
      if c.rule.generated { return "—" }
      return c.defaultText ?? (c.rule.nullable ? "NULL" : "—")
    }
  }
  func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let id = column?.identifier, visible.indices.contains(row) else { return nil }
    let cell =
      table.makeView(withIdentifier: id, owner: self) as? ComparisonCell ?? ComparisonCell(id)
    let i = visible[row]
    let c = model.columns[i]
    let input = model.inputs[i]
    let muted = input.mode == .omit
    switch id.rawValue {
    case "0":
      cell.set(
        c.name, emphasis: true, field: c.primary ? .primary : c.rule.type)
    case "1": cell.set(c.type, color: .secondaryLabelColor)
    case "2":
      cell.set(
        modeName(input.mode, c),
        color: muted ? Design.muted : (input.mode == .source ? Design.positive : Design.accent),
        emphasis: !muted)
    default:
      cell.set(
        snippet(i).replacingOccurrences(of: "\n", with: " ↵ ").replacingOccurrences(
          of: "\t", with: " ⇥ "),
        color: muted ? .secondaryLabelColor : Design.text, code: true)
    }
    return cell
  }

  private func load() {
    undo.removeAllActions()
    mode.removeAllItems()
    previous.isEnabled = rows.selectedRow > 0
    next.isEnabled = rows.selectedRow >= 0 && rows.selectedRow + 1 < visible.count
    refresh()
    guard let i = current else {
      active.stringValue = ""
      type.stringValue = ""
      text.string = ""
      help.stringValue = ""
      text.isEditable = false
      mode.isEnabled = false
      return
    }
    let c = model.columns[i]
    let input = model.inputs[i]
    active.stringValue = c.name
    active.toolTip = c.name
    type.stringValue = c.type + "  ·  " + L(c.rule.nullable ? "row.optional" : "row.required")
    type.toolTip = type.stringValue
    let options = model.modes(at: i)
    mode.addItems(withTitles: options.map { modeName($0, c) })
    mode.selectItem(at: options.firstIndex(of: input.mode) ?? 0)
    mode.isEnabled = options.count > 1
    let old = (input.mode == .source || model.action == .update) ? c.original : nil
    switch input.mode {
    case .text, .hex: text.string = input.text
    case .emptyBytes: text.string = "X''"
    case .databaseDefault: text.string = "DEFAULT"
    case .null: text.string = "NULL"
    case .source, .omit:
      if let old, old.binary {
        text.string = FieldCodec.hex(old.data.prefix(4096)) + (old.byteCount > 4096 ? "…" : "")
      } else {
        text.string = old?.readable ?? ""
      }
    }
    text.setAccessibilityLabel(c.name)
    text.isEditable =
      mode.isEnabled && ![.null, .emptyBytes, .databaseDefault].contains(input.mode)
      && (old?.binary != true || input.mode == .hex || input.mode == .text)
    text.textColor = text.isEditable ? Design.text : Design.muted
    text.setSelectedRange(NSRange(location: 0, length: 0))
    text.scrollRangeToVisible(text.selectedRange())
    updateHelp(i)
    undo.removeAllActions()
  }

  func updateHelp(_ i: Int) {
    let c = model.columns[i]
    if model.batch && c.primary {
      help.stringValue = L("row.lockedKey")
      help.toolTip = help.stringValue
      return
    }
    if c.rule.generated {
      help.stringValue = L("row.generatedHint")
      help.toolTip = help.stringValue
      return
    }
    switch model.inputs[i].mode {
    case .text:
      help.stringValue =
        text.string.isEmpty
        ? L("row.textHint")
        : L("field.count", ["bytes": String(text.string.utf8.count)])
    case .hex: help.stringValue = L("row.badHex")
    case .null: help.stringValue = L("field.nullTip")
    case .emptyBytes: help.stringValue = L("row.emptyBytesHint")
    case .databaseDefault: help.stringValue = L("row.resetHint")
    case .omit, .source:
      if model.action != .update && model.inputs[i].mode == .omit {
        help.stringValue = L("row.omitHint")
      } else {
        help.stringValue =
          model.mixed.contains(i)
          ? L("row.mixedHint")
          : c.original == .null ? "NULL" : L("row.valueHint")
      }
    }
    help.toolTip = help.stringValue
  }

  private func refresh(_ issue: String? = nil) {
    status.stringValue =
      issue ?? L("row.count", ["n": String(model.count), "total": String(model.columns.count)])
    status.toolTip = status.stringValue
    status.textColor = issue == nil ? .secondaryLabelColor : .systemRed
    submit.isEnabled = source?.rowCheck == nil && (model.action != .update || model.count > 0)
    preview.isEnabled = submit.isEnabled
  }

  func step(_ delta: Int) {
    let row = rows.selectedRow + delta
    guard visible.indices.contains(row) else { return }
    rows.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    rows.scrollRowToVisible(row)
    editSelected()
  }
  @objc func editSelected() {
    if text.isEditable {
      panel.makeFirstResponder(text)
      text.selectAll(nil)
    } else if mode.isEnabled {
      panel.makeFirstResponder(mode)
    }
  }
  @objc func pickMode() {
    guard let i = current else { return }
    let choices = model.modes(at: i)
    guard choices.indices.contains(mode.indexOfSelectedItem) else { return }
    let selected = choices[mode.indexOfSelectedItem]
    guard selected != model.inputs[i].mode else { return }
    let c = model.columns[i]
    let before = model.inputs[i]
    if before.mode == .text || before.mode == .hex {
      saved[i, default: [:]][before.mode] = before.text
    }
    var input = RowMutation.Input(mode: selected)
    if let cached = saved[i]?[selected] {
      input.text = cached
    } else if before.mode == .source || model.action == .update {
      if selected == .text { input.text = c.original?.readable ?? "" }
      if selected == .hex, let old = c.original { input.text = FieldCodec.hex(old.data) }
    }
    model.inputs[i] = input
    reloadCell()
    load()
    editSelected()
  }
  private func reloadCell() {
    if rows.selectedRow >= 0 {
      rows.reloadData(
        forRowIndexes: IndexSet(integer: rows.selectedRow),
        columnIndexes: IndexSet(integersIn: 2...3))
    }
  }
  func undoManager(for view: NSTextView) -> UndoManager? { undo }
  func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
    if command == #selector(NSResponder.insertTab(_:)) {
      step(1)
      return true
    }
    if command == #selector(NSResponder.insertBacktab(_:)) {
      step(-1)
      return true
    }
    return false
  }
  func textDidChange(_ notification: Notification) {
    guard let i = current, text.isEditable else { return }
    let next: RowMutation.Mode = model.inputs[i].mode == .hex ? .hex : .text
    if let index = model.modes(at: i).firstIndex(of: next) { mode.selectItem(at: index) }
    model.inputs[i] = RowMutation.Input(mode: next, text: text.string)
    reloadCell()
    updateHelp(i)
    refresh()
  }

  func setChecking(_ state: Bool, problem: String? = nil) {
    if state {
      submit.isEnabled = false
      preview.isEnabled = false
      status.stringValue = L("row.checkFields")
    } else {
      refresh(problem)
    }
  }

  @objc func cancel() {
    if let source, source.rowCheck != nil {
      source.stop()
      return
    }
    guard panel.attachedSheet == nil,
      !model.dirty || alert(L("row.discard"), confirm: L("field.remove"))
    else { return }
    panel.sheetParent?.endSheet(panel)
  }
  @objc func draft() { finish(run: false) }
  @objc func review() { finish(run: true) }

  private func finish(run: Bool) {
    guard let tab = source, tab.rowCheck == nil, let parent = panel.sheetParent,
      panel.attachedSheet == nil,
      context.matches(tab)
    else {
      refresh(L("row.stale"))
      return
    }
    do {
      let (sql, expected) = try model.plan()
      if run {
        tab.reviewChange(sql, context: context, expected: expected) { [panel] in
          parent.endSheet(panel)
        }
      } else {
        parent.endSheet(panel)
        tab.workspace?.newTab(sql: sql, title: L("ui.change_preview"), draft: true)
      }
    } catch let error as RowMutation.Issue {
      if let i = error.column {
        search.stringValue = ""
        reload(prefer: i)
      }
      refresh(L(error.key))
    } catch { refresh(error.localizedDescription) }
  }
}
