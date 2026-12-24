import AppKit

final class TableDesigner: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSComboBoxDelegate
{
  let database: String, lite: Bool
  let panel = ToolPanel(
    contentRect: NSRect(x: 0, y: 0, width: 960, height: 570), styleMask: [.titled, .resizable],
    backing: .buffered, defer: false)
  let body = Panel(.windowBackgroundColor), grid = NSTableView(), preview = NSTextView()
  let tableName = field(), heading = label(L("ui.table"), InterfaceType.panelTitle, .semibold),
    target = label("", 12, .medium)
  let count = label("", 12, .semibold), status = label("", 12),
    sqlTitle = label(L("index.preview"), 12, .semibold)
  lazy var rows = scrollPane(grid)
  lazy var sqlPane = scrollPane(preview, horizontal: false)
  lazy var add = Button(L("design.add"), "plus") { [weak self] in self?.addField() }
  lazy var duplicate = Button(L("design.duplicate"), "plus.square.on.square") { [weak self] in
    self?.duplicateField()
  }
  lazy var paste = Button(L("design.paste"), "doc.on.clipboard", tip: L("design.pasteTip")) {
    [weak self] in
    guard let names = NSPasteboard.general.string(forType: .string) else {
      NSSound.beep()
      return
    }
    self?.pasteNames(names)
  }
  lazy var remove = Button(L("design.remove"), "minus") { [weak self] in self?.removeField() }
  lazy var up = Button("", "arrow.up", tip: L("index.up")) { [weak self] in self?.move(-1) }
  lazy var down = Button("", "arrow.down", tip: L("index.down")) { [weak self] in self?.move(1) }
  lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(dismiss))
  lazy var apply = NSButton(title: L("database.create"), target: self, action: #selector(accept))
  var fields = [
    ColumnDraft(name: "id", type: "INTEGER", primary: true, automatic: true),
    ColumnDraft(name: "", type: "VARCHAR(255)"),
  ]
  var destination: TableTarget?
  let options = TableOptionControls(), reader = OptionReader()
  let tabs = NSSegmentedControl(
    labels: [L("structure.cols"), L("options.title")],
    trackingMode: .selectOne, target: nil, action: nil)
  let fieldOptions = Panel(Design.surface)
  let columnSet = EncodingControls()
  let columnLabel = label("", 12, .semibold), fieldNote = field("", L("options.columnComment"))
  let unsigned = NSButton(checkboxWithTitle: L("options.unsigned"), target: nil, action: nil)
  lazy var retry = Button(L("options.retry"), "arrow.clockwise") { [weak self] in
    if let self, let workspace = self.workspace { self.loadOptions(workspace) }
  }
  weak var workspace: Workspace?
  var optionError: String?
  var storageVisible: Bool { !lite && tabs.selectedSegment == 1 }
  private let flags: [WritableKeyPath<ColumnDraft, Bool>] = [
    \.primary, \.required, \.automatic, \.unique,
  ]
  init(database: String, lite: Bool) {
    self.database = database
    self.lite = lite
    super.init()
    panel.isReleasedWhenClosed = false
    panel.title = L("menu.designer")
    panel.contentMinSize = NSSize(width: 840, height: 450)
    panel.contentView = body
    target.stringValue = (lite ? "SQLite" : "MySQL / MariaDB") + "    ·    " + database
    target.textColor = Design.muted
    target.alignment = .right
    tableName.delegate = self
    tableName.setAccessibilityLabel(heading.stringValue)
    grid.rowHeight = 32
    grid.style = .plain
    grid.usesAlternatingRowBackgroundColors = true
    grid.allowsColumnReordering = false
    grid.setAccessibilityLabel(L("ui.columns"))
    let keys = [
      "#", "ui.name", "ui.type", "design.primary", "design.required", "design.auto",
      "design.unique", "structure.default",
    ]
    let widths: [CGFloat] = [36, 167, 168, 68, 80, 74, 68, 158]
    for (i, key) in keys.enumerated() {
      let column = NSTableColumn(identifier: .init(key))
      column.title = i == 0 ? key : L(key)
      column.width = widths[i]
      column.minWidth = [1, 2, 7].contains(i) ? 112 : widths[i] - 6
      column.resizingMask =
        [1, 2, 7].contains(i) ? [.userResizingMask, .autoresizingMask] : [.userResizingMask]
      column.headerCell.alignment = i == 0 || (3...6).contains(i) ? .center : .left
      grid.addTableColumn(column)
    }
    grid.delegate = self
    grid.dataSource = self
    rows.borderType = .bezelBorder
    sqlPane.borderType = .bezelBorder
    preview.isEditable = false
    preview.isRichText = false
    preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    preview.textContainerInset = NSSize(width: 9, height: 6)
    preview.autoresizingMask = [.width]
    preview.backgroundColor = Design.canvas
    preview.textColor = Design.keyword
    cancel.keyEquivalent = "\u{1b}"
    apply.keyEquivalent = "\r"
    apply.keyEquivalentModifierMask = .command
    apply.bezelColor = Design.primary
    body.add(
      tableName, heading, target, count, add, duplicate, paste, remove, up, down, rows, sqlTitle,
      sqlPane, status, cancel, apply)
    if !lite {
      panel.contentMinSize = NSSize(width: 876, height: 565)
      panel.setContentSize(NSSize(width: 986, height: 628))
      tabs.selectedSegment = 0
      tabs.target = self
      tabs.action = #selector(chooseSection)
      options.changed = { [weak self] in
        self?.refresh()
        self?.loadColumnOptions()
      }
      columnSet.changed = { [weak self] in self?.saveColumnOptions() }
      fieldNote.delegate = self
      unsigned.target = self
      unsigned.action = #selector(saveColumnOptions)
      fieldOptions.add(columnLabel, columnSet.charset, columnSet.collation, unsigned, fieldNote)
      fieldOptions.edges = .minYEdge
      body.add(options.header, options.body, tabs, fieldOptions, retry)
      options.body.isHidden = true
      retry.isHidden = true
      target.stringValue = database
      target.toolTip = database
    }
    body.onResize = { [weak self] in self?.layout() }
    layout()
    reload(1)
  }
  func layout() {
    let w = body.bounds.width
    let h = body.bounds.height
    heading.box(20, h - 40, 88, 23)
    let targetEnd = w - (!lite && !retry.isHidden ? 130 : 22)
    target.box(targetEnd - 276, h - 39, 276, 22)
    tableName.box(107, h - 43, target.frame.minX - 117, 28)
    if !lite {
      options.header.box(0, h - 116, w, 63)
      tabs.box(17, h - 154, 226, 31)
      retry.box(w - 120, h - 41, 99, 27)
    }
    let y = h - (lite ? 84 : 153)
    var x: CGFloat = lite ? 15 : 249
    for b in [add, duplicate, paste, remove, up, down] {
      let width = b.intrinsicContentSize.width + 5
      b.box(x, y, width, 28)
      x += width + 3
    }
    count.alignment = .right
    count.box(x, y + 2, w - x - 22, 22)
    let bottom = floor(min(240, max(162, h * (lite ? 0.37 : 0.32))))
    let strip: CGFloat = lite ? 0 : 44
    rows.box(20, bottom + strip, w - 40, y - bottom - strip - 8)
    if !lite {
      options.body.box(0, bottom, w, y - bottom - 8)
      fieldOptions.box(20, bottom, w - 40, 44)
      let first = min(184, floor(w * 0.165))
      columnLabel.box(10, 12, first - 15, 20)
      columnSet.charset.box(first, 7, 154, 30)
      columnSet.collation.box(first + 158, 7, 249, 30)
      unsigned.box(first + 4, 10, 169, 24)
      let noteX = first + (unsigned.isHidden ? 418 : 183)
      fieldNote.box(noteX, 9, w - 51 - noteX, 26)
    }
    sqlTitle.box(21, bottom - 30, 260, 21)
    sqlPane.box(20, 61, w - 40, bottom - 94)
    preview.frame.size.width = sqlPane.contentSize.width
    let edge = DialogActions(width: w, centerY: 29).trailing([(cancel, 96), (apply, 110)])
    status.box(21, 18, edge - 21 - DialogActions.gap, 22)
  }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int { fields.count }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let column, fields.indices.contains(row), let i = grid.tableColumns.firstIndex(of: column)
    else { return nil }
    let c = fields[row]
    let a11y = "\(row+1) · " + column.title
    if i == 0 {
      let n = label(String(row + 1), 12)
      let cell = InlineFieldCell(n)
      n.font = .monospacedDigitSystemFont(ofSize: InterfaceType.body, weight: .regular)
      n.alignment = .center
      n.textColor = Design.muted
      return cell
    }
    if i == 2 {
      let box = InlineTypePicker(frame: .zero)
      box.isButtonBordered = false
      box.addItems(withObjectValues: ColumnDraft.types)
      box.stringValue = c.type
      box.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
      box.target = self
      box.action = #selector(changeType(_:))
      box.delegate = self
      box.tag = row
      box.toolTip = L("design.typeHelp")
      box.setAccessibilityLabel(a11y)
      return InlineFieldCell(box)
    }
    if (3...6).contains(i) {
      let b = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggle(_:)))
      b.identifier = column.identifier
      b.tag = row
      b.setAccessibilityLabel(a11y)
      // Primary keys are always non-null in the generated definition. Keep
      // the original checkbox value for when the primary key is removed.
      let requiredByKey = i == 4 && c.primary
      b.state = requiredByKey || c[keyPath: flags[i - 3]] ? .on : .off
      b.isEnabled = !requiredByKey
      let cell = NSView(frame: NSRect(x: 0, y: 0, width: column.width, height: grid.rowHeight))
      b.box((column.width - 18) / 2, 6, 18, 20)
      b.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
      cell.add(b)
      return cell
    }
    let f = InlineTextField(string: i == 1 ? c.name : c.value)
    f.identifier = column.identifier
    f.tag = row
    f.delegate = self
    f.setAccessibilityLabel(a11y)
    return InlineFieldCell(f)
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    buttons()
    loadColumnOptions()
  }
  func buttons() {
    let n = grid.selectedRow
    duplicate.isEnabled = fields.indices.contains(n)
    remove.isEnabled = duplicate.isEnabled && fields.count > 1
    up.isEnabled = n > 0
    down.isEnabled = duplicate.isEnabled && n + 1 < fields.count
  }
  func select(_ i: Int) {
    guard fields.indices.contains(i), grid.selectedRow != i else { return }
    grid.selectRowIndexes([i], byExtendingSelection: false)
  }
  func controlTextDidBeginEditing(_ n: Notification) {
    if let f = n.object as? NSTextField, f !== tableName, f !== fieldNote { select(f.tag) }
  }
  func controlTextDidChange(_ n: Notification) {
    guard let f = n.object as? NSTextField else { return }
    if f === fieldNote {
      saveColumnOptions()
      return
    }
    if f !== tableName, fields.indices.contains(f.tag) {
      if let combo = f as? NSComboBox {
        changeType(combo)
        return
      }
      if f.identifier?.rawValue == "ui.name" {
        fields[f.tag].name = f.stringValue
        columnLabel.stringValue = f.stringValue
      } else {
        fields[f.tag].value = f.stringValue
      }
    }
    refresh()
  }
  @objc func changeType(_ sender: NSComboBox) {
    guard fields.indices.contains(sender.tag) else { return }
    select(sender.tag)
    fields[sender.tag].type = sender.stringValue.trimmingCharacters(in: .whitespaces).uppercased()
    if ColumnDraft.validType(fields[sender.tag].type) {
      if !ColumnDraft.characterType(fields[sender.tag].type) {
        fields[sender.tag].encoding = CharacterOptions()
      }
      if !ColumnDraft.numericType(fields[sender.tag].type) { fields[sender.tag].unsigned = false }
    }
    loadColumnOptions()
    refresh()
  }
  @objc func toggle(_ sender: NSButton) {
    guard let id = sender.identifier,
      let i = grid.tableColumns.firstIndex(where: { $0.identifier == id }), (3...6).contains(i),
      fields.indices.contains(sender.tag)
    else { return }
    select(sender.tag)
    fields[sender.tag][keyPath: flags[i - 3]] = sender.state == .on
    if i == 3 {
      grid.reloadData(forRowIndexes: IndexSet(integer: sender.tag), columnIndexes: IndexSet(integer: 4))
    }
    refresh()
  }
  func reload(_ i: Int) {
    grid.reloadData()
    select(i)
    grid.scrollRowToVisible(i)
    loadColumnOptions()
    refresh()
  }
  func insert(_ drafts: [ColumnDraft], focus: Bool = false) {
    guard !drafts.isEmpty else { return }
    let i = grid.selectedRow < 0 ? fields.count : grid.selectedRow + 1
    fields.insert(contentsOf: drafts, at: i)
    reload(i + drafts.count - 1)
    if focus, let cell = grid.view(atColumn: 1, row: i, makeIfNecessary: true) as? InlineFieldCell,
      let input = cell.textField
    {
      panel.makeFirstResponder(input)
      input.selectText(nil)
    }
  }
  func pasteNames(_ text: String) {
    let names = text.split(whereSeparator: { $0.isNewline || $0 == "\t" }).map {
      $0.trimmingCharacters(in: .whitespaces)
    }.filter { !$0.isEmpty }
    insert(names.map { ColumnDraft(name: $0, type: "VARCHAR(255)") })
  }
  func addField() { insert([ColumnDraft(name: "", type: "VARCHAR(255)")], focus: true) }
  func duplicateField() {
    let i = grid.selectedRow
    guard fields.indices.contains(i) else { return }
    var c = fields[i]
    let base = c.name + "_copy"
    c.name = base
    let taken = Set(fields.map { $0.name.lowercased() })
    var index = 2
    while taken.contains(c.name.lowercased()) {
      c.name = base + String(index)
      index += 1
    }
    c.automatic = false
    c.primary = false
    insert([c], focus: true)
  }
  func removeField() {
    let i = grid.selectedRow
    guard fields.indices.contains(i), fields.count > 1 else { return }
    fields.remove(at: i)
    reload(min(i, fields.count - 1))
  }
  func move(_ by: Int) {
    let i = grid.selectedRow
    guard fields.indices.contains(i), fields.indices.contains(i + by) else { return }
    fields.swapAt(i, i + by)
    reload(i + by)
  }
  func refresh() {
    let active = fields.compactMap { c -> ColumnDraft? in
      var item = c
      item.name = c.name.trimmingCharacters(in: .whitespaces)
      if item.name.isEmpty && !c.primary && !c.automatic && !c.required && !c.unique
        && c.value.isEmpty && !c.hasOptions && c.type == "VARCHAR(255)"
      {
        return nil
      }
      return item
    }
    count.stringValue = L("design.count", ["n": String(active.count)])
    if !lite { options.updateAuto(active.contains(where: \.automatic)) }
    buttons()
    let name = tableName.stringValue.trimmingCharacters(in: .whitespaces)
    do {
      preview.string = try ColumnDraft.create(
        database: database, name: name, columns: active, lite: lite, options: options.value,
        server: options.server)
      if storageVisible {
        preview.scrollRangeToVisible(
          NSRange(location: (preview.string as NSString).length, length: 0))
      } else {
        preview.scrollRangeToVisible(NSRange(location: 0, length: 0))
      }
      apply.isEnabled = true
      status.stringValue = L("design.typeHelp")
      status.textColor = Design.muted
    } catch {
      preview.string = ""
      apply.isEnabled = false
      status.textColor = name.isEmpty ? Design.muted : .systemRed
      status.stringValue = name.isEmpty ? L("design.missingTable") : error.localizedDescription
    }
    if let optionError {
      status.stringValue = optionError
      status.textColor = .systemOrange
    } else if storageVisible, apply.isEnabled {
      status.stringValue = L("options.inheritHint")
    }
    status.toolTip = status.stringValue
  }
  @objc func accept() {
    guard !panel.submitting, !panel.showingReceipt, let destination, panel.makeFirstResponder(nil) else { return }
    refresh()
    guard apply.isEnabled else { return }
    let name = tableName.stringValue.trimmingCharacters(in: .whitespaces)
    let shape = TableShape(database: database, table: name, lite: lite, view: false)
    do {
      let change = try TableChange.create(shape, sql: preview.string)
      destination.submit(change, panel: panel, completed: { [weak self] in
        self?.panel.finishTool(.OK)
      }, rejected: { [weak self] error in self?.showError(error) })
    } catch { showError(error.localizedDescription) }
  }
  private func showError(_ error: String) {
    status.stringValue = error
    status.toolTip = error
    status.textColor = .systemRed
    panel.makeFirstResponder(tableName)
  }
  @objc func dismiss() { panel.finishTool() }
}

extension TableDesigner {
  func loadOptions(_ ws: Workspace) {
    guard !lite else { return }
    workspace = ws
    optionError = nil
    retry.isHidden = true
    target.stringValue = L("options.loading")
    layout()
    reader.load(ws) { [weak self] result in
      guard let self, self.panel.presented else { return }
      do {
        let (server, _) = try result.get()
        self.installOptions(server)
      } catch {
        self.optionError = L("options.missing") + " " + error.localizedDescription
        self.retry.isHidden = false
        self.target.stringValue = self.database
        self.layout()
        self.refresh()
      }
    }
  }
  func installOptions(_ server: MySQLCatalog) {
    options.configure(server)
    target.stringValue =
      database + "   ·   "
      + L(
        "options.live",
        [
          "n": String(server.charsets.count),
          "m": String(server.collations.values.reduce(0) { $0 + $1.count }),
        ])
    target.toolTip = target.stringValue
    optionError = nil
    retry.isHidden = true
    loadColumnOptions()
    refresh()
  }

  @objc func chooseSection() {
    panel.makeFirstResponder(nil)
    let storage = storageVisible
    for v: NSView in [count, add, duplicate, paste, remove, up, down, rows, fieldOptions] {
      v.isHidden = storage
    }
    options.body.isHidden = !storage
    layout()
    refresh()
  }
  func loadColumnOptions() {
    guard !lite else { return }
    let row = grid.selectedRow
    let available = fields.indices.contains(row)
    let c = available ? fields[row] : ColumnDraft(name: "", type: "")
    columnLabel.stringValue = c.name.isEmpty ? L("ui.column") : c.name
    columnLabel.toolTip = L("options.currentColumn", ["column": c.name])
    let isText = ColumnDraft.characterType(c.type)
    unsigned.isHidden = !ColumnDraft.numericType(c.type)
    unsigned.state = c.unsigned ? .on : .off
    columnSet.charset.isHidden = !unsigned.isHidden
    columnSet.collation.isHidden = !unsigned.isHidden
    let inherited = options.encoding.value.charset
    columnSet.set(
      options.server, value: c.encoding,
      inherit: inherited.isEmpty ? L("options.table") : L("options.table") + " · " + inherited,
      enabled: isText)
    if !isText {
      columnSet.charset.toolTip = L("options.notText")
      columnSet.collation.toolTip = L("options.notText")
    }
    fieldNote.isEnabled = available
    if fieldNote.stringValue != c.comment { fieldNote.stringValue = c.comment }
    layout()
  }
  @objc func saveColumnOptions() {
    let i = grid.selectedRow
    guard fields.indices.contains(i) else { return }
    if ColumnDraft.characterType(fields[i].type) { fields[i].encoding = columnSet.value }
    if ColumnDraft.numericType(fields[i].type) { fields[i].unsigned = unsigned.state == .on }
    fields[i].comment = fieldNote.stringValue
    refresh()
  }
}
