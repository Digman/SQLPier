import AppKit

private final class ShortcutTable: NSTableView {
  var record: (() -> Void)?
  override func keyDown(with event: NSEvent) {
    if [36, 76].contains(event.keyCode), selectedRow >= 0, !event.isARepeat {
      record?()
    } else {
      super.keyDown(with: event)
    }
  }
}

private final class ShortcutCell: NSTableCellView {
  let value = label("", 13)
  var keyCap = false
  var custom = false
  override init(frame: NSRect) {
    super.init(frame: frame)
    value.lineBreakMode = .byTruncatingTail
    textField = value
    add(value)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    let size = value.intrinsicContentSize
    let h = ceil(size.height)
    let width = keyCap ? min(bounds.width - 4, max(44, ceil(size.width) + 18)) : bounds.width - 4
    value.box(2, (bounds.height - h) / 2, width, h)
  }
  override func draw(_ dirty: NSRect) {
    super.draw(dirty)
    guard keyCap else { return }
    let rect = NSRect(
      x: value.frame.minX, y: bounds.midY - 11, width: value.frame.width, height: 22)
    let shape = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
    (custom ? Design.primary : NSColor.labelColor).withAlphaComponent(0.075).setFill()
    shape.fill()
    NSColor.labelColor.withAlphaComponent(0.16).setStroke()
    shape.lineWidth = 0.8
    shape.stroke()
  }
}

final class KeyboardPane: NSObject, NSTableViewDelegate, NSTableViewDataSource,
  NSSearchFieldDelegate
{
  let root = Panel(.clear)
  let search = NSSearchField()
  let filter = popup([L("keys.commands"), L("keys.assigned"), L("keys.none"), L("keys.custom")])
  let summary = label("", 11, .medium)
  private let doubleShift = NSButton(checkboxWithTitle: L("command.doubleShift"), target: nil, action: nil)
  private let table = ShortcutTable()
  private lazy var boxView = scrollPane(table, horizontal: false)
  private let data = Shortcuts.shared
  private let empty = label(L("ui.empty_search"), 13)
  private let note = label("", 12)
  private lazy var record = NSButton(
    title: L("keys.record"), target: self, action: #selector(begin))
  private lazy var clear = NSButton(
    title: L("keys.clear"), target: self, action: #selector(clearOne))
  private lazy var reset = NSButton(
    title: L("keys.default"), target: self, action: #selector(resetOne))
  private lazy var resetAll = NSButton(
    title: L("keys.all") + "…", target: self, action: #selector(resetEverything))
  private(set) var recording = false
  private(set) var rows = [String]()
  private(set) var current = Shortcuts.run
  private var rebuilding = false

  override init() {
    super.init()
    search.placeholderString = L("keys.search")
    search.setAccessibilityLabel(search.placeholderString)
    search.delegate = self
    filter.setAccessibilityLabel(L("keys.filter"))
    filter.target = self
    filter.action = #selector(filterChanged)
    summary.alignment = .right
    summary.textColor = Design.muted
    table.delegate = self
    table.dataSource = self
    table.target = self
    table.doubleAction = #selector(doubleClick)
    table.record = { [weak self] in self?.begin() }
    table.setAccessibilityLabel(L("settings.shortcuts"))
    table.rowHeight = 32
    table.allowsMultipleSelection = false
    table.allowsColumnReordering = false
    table.allowsColumnResizing = false
    table.columnAutoresizingStyle = .noColumnAutoresizing
    table.style = .plain
    table.intercellSpacing = NSSize(width: 4, height: 0)
    table.usesAlternatingRowBackgroundColors = true
    table.gridColor = Design.rule
    table.backgroundColor = Design.canvas
    for (n, key) in ["keys.command", "keys.menu", "keys.current", "keys.other"].enumerated() {
      let column = NSTableColumn(identifier: .init(String(n)))
      column.title = L(key)
      column.isEditable = false
      column.minWidth = 54
      table.addTableColumn(column)
    }
    boxView.borderType = .lineBorder
    empty.alignment = .center
    empty.textColor = Design.muted
    record.bezelColor = Design.primary
    doubleShift.state = Preferences.doubleShift ? .on : .off
    doubleShift.target = self
    doubleShift.action = #selector(toggleDoubleShift)
    root.add(search, filter, summary, doubleShift, boxView, empty, note, record, clear, reset, resetAll)
    root.onResize = { [weak self] in self?.layout() }
    reload(select: Shortcuts.run)
  }
  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    guard w > 0 && h > 0 else { return }
    search.box(0, h - 28, w - 274, 26)
    filter.box(w - 266, h - 30, 164, 29)
    summary.box(w - 98, h - 25, 98, 20)
    doubleShift.box(0, h - 57, w, 22)
    boxView.box(0, 77, w, h - 142)
    empty.box(12, h / 2, w - 24, 24)
    let colWidth = floor(boxView.contentView.bounds.width - 22)
    for (i, column) in table.tableColumns.enumerated() {
      column.width = floor(colWidth * [0.39, 0.23, 0.18, 0.20][i])
    }
    note.box(0, 46, w, 20)
    let row = DialogActions(width: w, centerY: 17)
    let buttons = [clear, reset, record].map {
      ($0, max(ceil($0.intrinsicContentSize.width) + 8, 80))
    }
    let edge = row.trailing(buttons)
    let available = edge - DialogActions.inset - DialogActions.gap
    row.leading([
      (resetAll, min(available, max(139, ceil(resetAll.intrinsicContentSize.width) + 4)))
    ])
  }
  func numberOfRows(in t: NSTableView) -> Int { rows.count }
  func tableView(_ t: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: t, owner: self)
  }
  func tableView(_ t: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
    guard rows.indices.contains(row), let col, let i = Int(col.identifier.rawValue) else {
      return nil
    }
    let id = rows[row]
    let custom = data.custom(id)
    let value: String
    switch i {
    case 0: value = data.command(id)
    case 1: value = data.category(id)
    case 2: value = data.primary(id)
    default: value = data.other(id).joined(separator: "   ")
    }
    let cell =
      t.makeView(withIdentifier: col.identifier, owner: self) as? ShortcutCell
      ?? ShortcutCell(frame: .zero)
    cell.identifier = col.identifier
    cell.keyCap = i == 2 && !value.isEmpty
    cell.custom = custom
    cell.value.stringValue = i == 2 && value.isEmpty ? "—" : value
    cell.value.alignment = cell.keyCap ? .center : .left
    cell.value.font = .systemFont(
      ofSize: i == 1 ? 12 : 13,
      weight: cell.keyCap ? .medium : i == 0 && custom ? .semibold : .regular)
    cell.value.textColor =
      i == 0 ? Design.text : cell.keyCap ? (custom ? Design.accent : Design.text) : Design.muted
    cell.value.setAccessibilityLabel(cell.value.stringValue)
    cell.toolTip =
      cell.keyCap ? (custom ? L("keys.custom") : value) : data.title(id) + "   " + data.label(id)
    cell.needsLayout = true
    cell.needsDisplay = true
    return cell
  }
  func tableViewSelectionDidChange(_ n: Notification) {
    guard !rebuilding else { return }
    current = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : ""
    cancel()
  }
  @objc private func toggleDoubleShift() { Preferences.doubleShift = doubleShift.state == .on }
  func controlTextDidChange(_ n: Notification) { filterChanged() }
  @objc func filterChanged() { reload(select: current) }
  func reload(select id: String) {
    recording = false
    rebuilding = true
    let matches = data.search(search.stringValue, filter: filter.indexOfSelectedItem)
    let frequent = [
      Shortcuts.run, "ui.run_all_2", Shortcuts.refreshView, "ui.refresh", "ui.stop", "ui.explain_2", "ui.format",
      "ui.complete",
      "ui.browse", "structure.open", "ui.indexes", "structure.copy", "ui.inspect_field",
    ]
    rows = search.stringValue.isEmpty
      ? frequent.filter(matches.contains) + matches.filter { !frequent.contains($0) } : matches
    let index = rows.firstIndex(of: id) ?? 0
    current = rows.isEmpty ? "" : rows[index]
    table.reloadData()
    empty.isHidden = !rows.isEmpty
    summary.stringValue = L("keys.count", ["count": String(rows.count)])
    if !rows.isEmpty {
      table.selectRowIndexes([index], byExtendingSelection: false)
      if table.window != nil { table.scrollRowToVisible(index) }
    }
    rebuilding = false
    cancel()
  }
  private func status(_ text: String, _ color: NSColor) {
    note.stringValue = text
    note.toolTip = text
    note.textColor = color
    note.setAccessibilityLabel(text)
  }
  func cancel() {
    recording = false
    record.title = L("keys.record")
    record.localHint(Chord("\r", []), title: record.title)
    search.localHint(Chord("f", .command), title: search.placeholderString)
    record.isEnabled = !current.isEmpty
    reset.isEnabled = data.custom(current)
    clear.isEnabled =
      !current.isEmpty && (!data.primary(current).isEmpty || !data.other(current).isEmpty)
    resetAll.isEnabled = data.ids.contains(where: data.custom)
    let info = data.standard(current)
    if current.isEmpty {
      status("", Design.muted)
    } else if reset.isEnabled && !info.isEmpty {
      status(L("keys.original", ["name": data.command(current), "key": info]), Design.muted)
    } else {
      status(L("keys.instruction"), Design.muted)
    }
  }
  @objc private func doubleClick() {
    if table.clickedRow >= 0 { begin() }
  }
  @objc func begin() {
    if recording {
      cancel()
      return
    }
    guard !current.isEmpty else { return }
    root.window?.makeFirstResponder(table)
    recording = true
    record.title = L("ui.cancel")
    record.localHint(Chord("\u{1b}", []), title: record.title)
    search.showTip(search.placeholderString ?? "")
    reset.isEnabled = false
    resetAll.isEnabled = false
    clear.isEnabled = false
    status(data.command(current) + " · " + L("keys.wait"), Design.accent)
  }
  func capture(_ event: NSEvent) -> Bool {
    if !recording {
      if Chord(event) == Chord("f", .command) {
        root.window?.makeFirstResponder(search)
        return true
      }
      return false
    }
    if !event.isARepeat {
      if event.keyCode == 53 { cancel() } else { save(Chord(event)) }
    }
    return true
  }
  func save(_ key: Chord?, all: Bool = false) {
    let error = data.change(current, key, all: all)
    reload(select: current)
    status(error ?? L("keys.saved"), error == nil ? Design.positive : .systemRed)
  }
  @objc func resetOne() { save(nil) }
  @objc func clearOne() { save(Shortcuts.clear) }
  @objc private func resetEverything() {
    guard alert(L("keys.resetTitle"), L("keys.resetNote"), confirm: L("keys.all")) else { return }
    save(nil, all: true)
  }
}
