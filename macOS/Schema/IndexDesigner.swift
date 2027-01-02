import AppKit

struct IndexColumn: Equatable {
  let name: String
  let type: String
  var prefix = ""
  var order = ""
  var base: String { String(type.uppercased().prefix { $0.isLetter }) }
  var textual: Bool {
    ["CHAR", "VARCHAR", "TEXT", "TINYTEXT", "MEDIUMTEXT", "LONGTEXT"].contains(base)
  }
  var binary: Bool {
    ["BINARY", "VARBINARY", "BLOB", "TINYBLOB", "MEDIUMBLOB", "LONGBLOB"].contains(base)
  }
  func expression(lite: Bool, fullText: Bool) throws -> String {
    guard !name.isEmpty, ["", "ASC", "DESC"].contains(order) else {
      throw PierError(L("index.invalid"))
    }
    let args = ["column": name]
    var key = SQL.ident(name)
    if fullText {
      guard textual else { throw PierError(L("index.charOnly")) }
      return key
    }
    if !prefix.isEmpty {
      guard !lite, textual || binary else { throw PierError(L("index.noPrefix", args)) }
      guard let length = Int(prefix), length > 0 else {
        throw PierError(L("index.prefixInvalid", args))
      }
      if let start = type.firstIndex(of: "("),
        let limit = Int(type[type.index(after: start)...].prefix(while: { $0.isNumber })),
        length > limit
      {
        throw PierError(L("index.prefixInvalid", args))
      }
      key += "(\(length))"
    } else if !lite && (base.hasSuffix("BLOB") || base.hasSuffix("TEXT")) {
      throw PierError(L("index.prefixInvalid", args))
    }
    return key + (order.isEmpty ? "" : " " + order)
  }
}
struct IndexDraft {
  enum Kind: Int { case regular, unique, primary, fullText }
  var shape: TableShape
  var columns: [IndexColumn] = []
  var name = ""
  var kind = Kind.regular
  var existing = Set<String>()
  var hasPrimary = false
  var original: ExistingIndex?
  var suggestion: String {
    let prefix = kind == .unique ? "uq" : kind == .fullText ? "ft" : "idx"
    let auto = prefix + "_" + shape.table + "_" + (columns.first?.name ?? "")
    var candidate = String(auto.prefix(64))
    var i = 2
    while existing.contains(candidate.lowercased()) {
      let suffix = "_\(i)"
      candidate = String(auto.prefix(64 - suffix.count)) + suffix
      i += 1
    }
    return candidate
  }
  private func checked() throws -> (name: String, keyword: String, parts: String) {
    guard !columns.isEmpty else { throw PierError(L("index.pick")) }
    guard Set(columns.map { Data($0.name.utf8) }).count == columns.count, !shape.view,
      !(shape.lite && (kind == .primary || kind == .fullText)), !(kind == .primary && hasPrimary)
    else { throw PierError(L("index.invalid")) }
    let parts = try columns.map { try $0.expression(lite: shape.lite, fullText: kind == .fullText) }
      .joined(separator: ", ")
    if original != nil && (shape.lite || kind == .primary || kind == .fullText) {
      throw PierError(L("index.unsupportedEdit"))
    }
    if kind == .primary {
      return ("PRIMARY", "PRIMARY KEY", parts)
    }
    let entered = original == nil ? name.trimmingCharacters(in: .whitespacesAndNewlines) : name
    let n = entered.isEmpty ? suggestion : entered
    guard !n.contains("\0"), shape.lite || (n.count <= 64 && n.uppercased() != "PRIMARY") else {
      throw PierError(L("index.invalid"))
    }
    guard !existing.contains(n.lowercased()) || SQL.sameName(original?.name, n) else {
      throw PierError(L("index.duplicate"))
    }
    let keyword = kind == .unique ? "UNIQUE " : kind == .fullText ? "FULLTEXT " : ""
    return (n, keyword, parts)
  }

  func declaration() throws -> String {
    guard !shape.lite, original == nil else { throw PierError(L("index.invalid")) }
    let (name, keyword, parts) = try checked()
    if kind == .primary { return "PRIMARY KEY (" + parts + ")" }
    return keyword + "INDEX " + SQL.ident(name) + " (" + parts + ")"
  }

  func sql() throws -> String {
    let (n, keyword, parts) = try checked()
    if kind == .primary { return "ALTER TABLE " + shape.target + " ADD PRIMARY KEY (" + parts + ");" }
    if let original {
      let entered = name
      guard !entered.isEmpty, entered.last != " ",
        entered.rangeOfCharacter(from: .controlCharacters) == nil
      else { throw PierError(L("index.invalid")) }
      let prior = try original.columns.map { try $0.expression(lite: false, fullText: false) }
        .joined(separator: ", ")
      guard !SQL.sameName(original.name, n) || kind != original.kind || !SQL.sameName(prior, parts)
      else { throw PierError(L("row.noChange")) }
      return
        "ALTER TABLE \(shape.target)\n  DROP INDEX \(SQL.ident(original.name)),\n  ADD \(keyword)INDEX \(SQL.ident(n)) (\(parts));"
    }
    return "CREATE " + keyword + "INDEX "
      + (shape.lite ? SQL.qualified(shape.database, n) : SQL.ident(n))
      + " ON " + (shape.lite ? SQL.ident(shape.table) : shape.target) + " (" + parts + ");"
  }
}

final class IndexDesigner: NSObject, NSTableViewDataSource, NSTableViewDelegate,
  NSSearchFieldDelegate
{
  let root = Panel(.windowBackgroundColor)
  let name = field(), search = NSSearchField(), kind = NSPopUpButton()
  let left = NSTableView(), right = NSTableView(), preview = SQLPreview()
  lazy var available = scrollPane(left)
  lazy var selected = scrollPane(right)
  lazy var statement = scrollPane(preview, horizontal: false)
  let title = label(L("index.title"), InterfaceType.panelTitle, .semibold), target = label("", 12),
    message = label("", 12)
  let nameTitle = label(L("ui.index_name"), 12, .medium),
    typeTitle = label(L("index.kind"), 12, .medium)
  let sourceTitle = label(L("index.left"), 12, .semibold),
    chosenTitle = label(L("index.right"), 12, .semibold)
  let sqlTitle = label(L("index.preview"), 12, .semibold)
  lazy var include = Button("", "arrow.right", tip: L("index.add")) { [weak self] in
    self?.includeRows()
  }
  lazy var exclude = Button("", "arrow.left", tip: L("index.remove")) { [weak self] in
    self?.excludeRows()
  }
  lazy var up = Button("", "arrow.up", tip: L("index.up")) { [weak self] in self?.move(-1) }
  lazy var down = Button("", "arrow.down", tip: L("index.down")) { [weak self] in self?.move(1) }
  lazy var cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(back))
  lazy var apply = NSButton(title: L("ui.save"), target: self, action: #selector(accept))
  let all: [IndexColumn]
  var remaining = [IndexColumn]()
  var model: IndexDraft
  var inNewTable = false
  var finish: ((String?) -> Void)?
  private let rowType = NSPasteboard.PasteboardType("app.sqlpier.index-row")
  init(shape: TableShape, fields: [IndexColumn], existing: [String], primary: Bool) {
    all = fields
    model = IndexDraft(
      shape: shape, existing: Set(existing.map { $0.lowercased() }), hasPrimary: primary)
    super.init()
    target.stringValue = shape.target
    target.toolTip = shape.target
    target.textColor = Design.muted
    name.delegate = self
    name.setAccessibilityLabel(nameTitle.stringValue)
    search.delegate = self
    search.placeholderString = L("index.find")
    kind.addItems(
      withTitles: [L("index.regular"), L("index.unique")]
        + (shape.lite ? [] : [L("index.primary"), L("index.fulltext")]))
    kind.autoenablesItems = false
    if !shape.lite { kind.item(at: 2)?.isEnabled = !primary }
    kind.target = self
    kind.action = #selector(changeKind)
    kind.setAccessibilityLabel(typeTitle.stringValue)
    for (table, keys) in [
      (left, ["ui.column", "ui.type"]),
      (right, ["#", "ui.column"] + (shape.lite ? [] : ["index.prefix"]) + ["index.direction"]),
    ] {
      table.rowHeight = 29
      table.style = .plain
      table.usesAlternatingRowBackgroundColors = true
      table.allowsMultipleSelection = true
      table.allowsColumnReordering = false
      for key in keys {
        let col = NSTableColumn(identifier: .init(key))
        col.title = key == "#" ? "#" : L(key)
        col.width =
          key == "#"
          ? 30
          : key == "index.prefix"
            ? 82 : key == "index.direction" ? 94 : key == "ui.type" ? 106 : 156
        col.minWidth = key == "#" ? 27 : 60
        col.resizingMask =
          key == "ui.column" ? [.autoresizingMask, .userResizingMask] : [.userResizingMask]
        table.addTableColumn(col)
      }
      table.delegate = self
      table.dataSource = self
      table.target = self
      if table === left { table.doubleAction = #selector(includeRows) }
      table.setAccessibilityLabel(table === left ? L("index.left") : L("index.right"))
    }
    right.registerForDraggedTypes([rowType])
    right.setDraggingSourceOperationMask(.move, forLocal: true)
    for pane in [available, selected, statement] { pane.borderType = .bezelBorder }
    preview.isRichText = false
    preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    preview.textContainerInset = NSSize(width: 9, height: 6)
    preview.autoresizingMask = [.width]
    preview.backgroundColor = Design.canvas
    preview.setAccessibilityLabel(sqlTitle.stringValue)
    cancel.useLocalKey("\u{1b}")
    apply.bezelStyle = .rounded
    apply.useLocalKey("\r", .command)
    root.add(
      title, target, nameTitle, name, typeTitle, kind, search, sourceTitle, chosenTitle, available,
      selected, include, exclude, up, down, sqlTitle, statement, message, cancel, apply)
    root.onResize = { [weak self] in self?.layout() }
    root.box(0, 0, 860, 520)
    layout()
    reload()
  }
  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let split = floor(w * 0.40)
    title.box(20, h - 39, 210, 26)
    target.alignment = .right
    target.box(234, h - 37, w - 255, 20)
    nameTitle.box(21, h - 79, 87, 22)
    name.box(109, h - 82, w - 440, 28)
    typeTitle.box(w - 315, h - 79, 104, 22)
    kind.box(w - 218, h - 83, 201, 30)
    sourceTitle.box(21, h - 120, split - 195, 21)
    search.box(split - 176, h - 123, 176, 26)
    chosenTitle.box(split + 50, h - 120, w - split - 150, 22)
    up.box(w - 93, h - 124, 32, 28)
    down.box(w - 56, h - 124, 32, 28)
    available.box(20, 163, split - 20, h - 295)
    selected.box(split + 48, 163, w - split - 68, h - 295)
    include.box(split + 7, available.frame.midY + 3, 34, 28)
    exclude.box(split + 7, available.frame.midY - 32, 34, 28)
    sqlTitle.box(21, 135, 216, 21)
    statement.box(20, 61, w - 40, 70)
    preview.frame.size.width = statement.contentSize.width
    let edge = DialogActions(width: w, centerY: 29).trailing([(cancel, 102), (apply, 186)])
    message.box(20, 19, edge - 20 - DialogActions.gap, 22)
  }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int {
    tableView === left ? remaining.count : model.columns.count
  }
  private var canOrder: Bool { right.isEnabled && model.kind != .fullText }
  private func canSetPrefix(_ column: IndexColumn) -> Bool {
    canOrder && (column.textual || column.binary)
  }
  // NSTableView 的启用状态不会传给行内控件。现有行和滚动后创建的行遵循同一规则。
  func updateColumnEditors() {
    let prefix = right.column(withIdentifier: .init("index.prefix"))
    let order = right.column(withIdentifier: .init("index.direction"))
    right.enumerateAvailableRowViews { row, index in
      guard self.model.columns.indices.contains(index) else { return }
      if prefix >= 0, let cell = row.view(atColumn: prefix) as? InlineFieldCell {
        cell.textField?.isEnabled = self.canSetPrefix(self.model.columns[index])
      }
      (row.view(atColumn: order) as? NSPopUpButton)?.isEnabled = self.canOrder
    }
  }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    let source = tableView === left
    let rows = source ? remaining : model.columns
    guard rows.indices.contains(row) else { return nil }
    let col = rows[row]
    let key = column?.identifier.rawValue
    if key == "index.prefix" {
      let input = InlineTextField(string: model.kind == .fullText ? "" : col.prefix)
      input.placeholderString = "—"
      input.tag = row
      input.delegate = self
      input.controlSize = .small
      input.isEnabled = canSetPrefix(col)
      input.setAccessibilityLabel(L("index.prefix") + " · " + col.name)
      return InlineFieldCell(input)
    }
    if key == "index.direction" {
      let p = popup([L("index.implicit"), "ASC", "DESC"])
      p.tag = row
      p.selectItem(
        at: model.kind == .fullText ? 0 : col.order == "ASC" ? 1 : col.order == "DESC" ? 2 : 0)
      p.controlSize = .small
      p.isEnabled = canOrder
      p.target = self
      p.action = #selector(changeOrder(_:))
      return p
    }
    let value = key == "#" ? String(row + 1) : key == "ui.type" ? col.type : col.name
    let text = label(value, 12, key == "ui.column" ? .medium : .regular)
    let cell = InlineFieldCell(text)
    text.toolTip = key == "#" ? nil : value
    if key != "ui.column" { text.textColor = Design.muted }
    return cell
  }
  func tableViewSelectionDidChange(_ notification: Notification) { buttons() }
  func buttons() {
    guard right.isEnabled else { return }
    let i = right.selectedRow
    include.isEnabled = left.numberOfSelectedRows > 0
    exclude.isEnabled = right.numberOfSelectedRows > 0
    up.isEnabled = right.numberOfSelectedRows == 1 && i > 0
    down.isEnabled = right.numberOfSelectedRows == 1 && i + 1 < model.columns.count
  }
  private func filterCandidates() {
    let used = Set(model.columns.map { Data($0.name.utf8) })
    let q = search.stringValue
    remaining = all.filter {
      !used.contains(Data($0.name.utf8))
        && (q.isEmpty || $0.name.localizedCaseInsensitiveContains(q)
          || $0.type.localizedCaseInsensitiveContains(q))
    }
    left.deselectAll(nil)
    left.reloadData()
  }
  func reload(_ selection: Int? = nil) {
    filterCandidates()
    right.deselectAll(nil)
    right.reloadData()
    if let i = selection, model.columns.indices.contains(i) {
      right.selectRowIndexes([i], byExtendingSelection: false)
      right.scrollRowToVisible(i)
    }
    chosenTitle.stringValue = L("index.right") + " · " + String(model.columns.count)
    refresh()
  }
  func edit(_ index: ExistingIndex) {
    title.stringValue = L("index.edit")
    model.original = index
    model.kind = index.kind
    model.columns = index.columns
    name.stringValue = index.name
    kind.selectItem(at: index.kind.rawValue)
    kind.item(at: 2)?.isEnabled = false
    kind.item(at: 3)?.isEnabled = false
    reload(0)
  }

  func refresh() {
    guard right.isEnabled else { return }
    name.isEnabled = model.kind != .primary
    name.placeholderString = model.kind == .primary ? "PRIMARY" : model.suggestion
    if model.kind != .primary { model.name = name.stringValue }
    buttons()
    do {
      let sql = try inNewTable && !model.shape.lite ? model.declaration() : model.sql()
      preview.showSQL(sql, lite: model.shape.lite)
      apply.isEnabled = true
      message.textColor = Design.muted
      message.stringValue = L(model.original == nil ? "index.tip" : "index.replaceHint")
    } catch {
      preview.showSQL("", lite: model.shape.lite)
      apply.isEnabled = false
      message.textColor = model.columns.isEmpty ? Design.muted : .systemRed
      message.stringValue = model.columns.isEmpty ? L("index.hint") : error.localizedDescription
    }
    message.toolTip = message.stringValue
  }
  func controlTextDidChange(_ n: Notification) {
    guard right.isEnabled else { return }
    if n.object as AnyObject? === search {
      guard (search.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
      filterCandidates()
      buttons()
      return
    }
    if let input = n.object as? NSTextField, input !== name,
      model.columns.indices.contains(input.tag)
    {
      model.columns[input.tag].prefix = input.stringValue
    }
    refresh()
  }
  @objc func changeKind() {
    guard let selected = IndexDraft.Kind(rawValue: kind.indexOfSelectedItem) else { return }
    if selected == .primary {
      name.stringValue = "PRIMARY"
    } else if model.kind == .primary {
      name.stringValue = model.name
    }
    model.kind = selected
    reload()
  }
  @objc func changeOrder(_ sender: NSPopUpButton) {
    guard canOrder, model.columns.indices.contains(sender.tag) else { return }
    model.columns[sender.tag].order =
      sender.indexOfSelectedItem == 0 ? "" : sender.titleOfSelectedItem ?? ""
    refresh()
  }
  @objc func includeRows() {
    let added = left.selectedRowIndexes.compactMap {
      remaining.indices.contains($0) ? remaining[$0] : nil
    }
    guard !added.isEmpty else { return }
    model.columns += added
    reload(model.columns.count - 1)
  }
  @objc func excludeRows() {
    let idx = right.selectedRowIndexes
    for i in idx.reversed() where model.columns.indices.contains(i) { model.columns.remove(at: i) }
    reload(min(idx.first ?? 0, model.columns.count - 1))
  }
  func move(_ offset: Int) {
    let i = right.selectedRow
    guard model.columns.indices.contains(i), model.columns.indices.contains(i + offset) else {
      return
    }
    model.columns.swapAt(i, i + offset)
    reload(i + offset)
  }
  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting?
  {
    guard tableView === right, tableView.numberOfSelectedRows == 1 else { return nil }
    let value = NSPasteboardItem()
    value.setString(String(row), forType: rowType)
    return value
  }
  func tableView(
    _ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
    proposedDropOperation operation: NSTableView.DropOperation
  ) -> NSDragOperation {
    guard right.isEnabled, tableView === right, info.draggingSource as? NSTableView === right else { return [] }
    right.setDropRow(row, dropOperation: .above)
    return .move
  }
  func tableView(
    _ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
    dropOperation: NSTableView.DropOperation
  ) -> Bool {
    guard right.isEnabled, info.draggingSource as? NSTableView === right,
      let raw = info.draggingPasteboard.string(forType: rowType), let from = Int(raw),
      model.columns.indices.contains(from), row >= 0, row <= model.columns.count
    else { return false }
    let to = row > from ? row - 1 : row
    let col = model.columns.remove(at: from)
    model.columns.insert(col, at: to)
    reload(to)
    return true
  }
  @objc func back() { finish?(nil) }
  @objc func accept() {
    refresh()
    if apply.isEnabled { finish?(preview.string) }
  }
}
