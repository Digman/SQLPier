import AppKit

/// Each connection owns its candidates and selections. Filtering and discovery
/// never grant a database or discard a hidden selection.
final class MCPWriteSelection: NSObject, NSTableViewDelegate, NSTableViewDataSource, NSSearchFieldDelegate {
  private final class Group {
    let profile: Object
    let skipReason: String?
    var changed: Bool { skipReason == nil && selected != prior }
    let prior: Set<Data>
    var selected: Set<Data>
    var loading = false
    var feedback: String?
    private var known = Set<Data>()
    private var names = [String]()
    var matches = [String]()

    init(_ profile: Object) {
      self.profile = profile
      let active = MCPChange.names(profile)
      skipReason = canEdit(profile) ? nil
        : L(MCPLevel.allowsWrite(profile) ? "access.unlistedGrant" : "access.skipped")
      prior = Set(active.map { Data($0.utf8) })
      selected = prior
      if skipReason == nil { append(active + DatabaseScope.names(profile)) }
    }

    func append(_ values: [String]) {
      for value in values where valid(value) && known.insert(Data(value.utf8)).inserted {
        names.append(value)
      }
    }

    func filter(_ text: String) -> Bool {
      let showAll = text.isEmpty || MCPAccess.name(profile).localizedCaseInsensitiveContains(text)
      matches = showAll ? names : names.filter { $0.localizedCaseInsensitiveContains(text) }
      return showAll || !matches.isEmpty
    }

    func contains(_ name: String) -> Bool { selected.contains(Data(name.utf8)) }
    var checked: Int { matches.lazy.filter(contains).count }
    var target: MCPChange.Target {
      .init(profile: profile, databases: names.filter(contains))
    }

    func selectMatches(_ on: Bool) {
      for name in matches {
        if on { selected.insert(Data(name.utf8)) } else { selected.remove(Data(name.utf8)) }
      }
    }
  }

  private let groups: [Group]
  var catalog: CatalogReader.Sender = RPC.catalog
  private var rows = [(group: Group, database: String?)]()
  private let content = Panel(.clear), status = label("", 11), empty = label("", 12)
  let table = AccessTable(), search = NSSearchField()
  lazy var select = NSButton(
    checkboxWithTitle: L("access.allListed"), target: self, action: #selector(toggleAll))
  private lazy var dialog = FormDialog(L("access.pickTitle"), L("access.pickBody"),
    confirm: L("access.review"), content: content, symbol: "cylinder.split.1x2")

  static func valid(_ name: String) -> Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && name.unicodeScalars.count <= 256 && !name.contains("\\")
      && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  /// Keep an older grant intact when the picker cannot represent every name.
  /// Explicitly revoking all writes on that connection remains available.
  static func canEdit(_ profile: Object) -> Bool {
    MCPLevel.allowsWrite(profile) && MCPChange.names(profile).allSatisfy(valid)
  }

  init(_ profiles: [Object]) {
    groups = profiles.map(Group.init)
    super.init()
    let width: CGFloat = 636
    let height: CGFloat = groups.count == 1 ? (profiles[0].lite ? 78 : 212) : 304
    content.box(0, 0, width, height + 72)
    select.allowsMixedState = true
    select.font = InterfaceType.actionFont
    select.box(0, height + 38, 250, 24)
    search.box(258, height + 35, width - 258, 28)
    search.placeholderString = L("access.searchDB")
    search.setAccessibilityLabel(L("access.searchDB"))
    search.delegate = self
    search.sendsSearchStringImmediately = true
    search.isHidden = groups.count == 1 && profiles[0].lite
    table.style = .fullWidth
    table.headerView = nil
    table.columnAutoresizingStyle = .noColumnAutoresizing
    table.intercellSpacing = NSSize(width: 0, height: 1)
    table.usesAlternatingRowBackgroundColors = true
    table.allowsEmptySelection = true
    table.setAccessibilityLabel(L("access.pickTitle"))
    let scroll = scrollPane(table, horizontal: false)
    scroll.borderType = .bezelBorder
    scroll.box(0, 29, width, height)
    for (key, size) in [("database", scroll.contentSize.width - 218), ("actions", 218)] {
      let column = NSTableColumn(identifier: .init(key))
      column.width = size
      table.addTableColumn(column)
    }
    table.dataSource = self
    table.delegate = self
    table.toggle = { [weak self] row in self?.toggle(row) }
    empty.box(8, scroll.frame.midY - 10, width - 16, 20)
    empty.textColor = .secondaryLabelColor
    empty.alignment = .center
    status.box(1, 1, width - 2, 22)
    status.textColor = .secondaryLabelColor
    content.add(select, search, scroll, empty, status)
    filter()
  }

  func controlTextDidChange(_ notification: Notification) { filter() }

  func filter() {
    table.deselectAll(nil)
    rebuild()
    table.scroll(.zero)
  }

  private func rebuild() {
    let term = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    rows.removeAll(keepingCapacity: true)
    for group in groups where group.filter(term) {
      rows.append((group, nil))
      rows.append(contentsOf: group.matches.map { (group, $0) })
    }
    empty.isHidden = !rows.isEmpty
    empty.stringValue = L("access.noMatch")
    update(rowsChanged: true)
  }

  private func update(_ feedback: String? = nil, rowsChanged: Bool = false) {
    let count = groups.reduce(0) { $0 + $1.matches.count }
    let checked = groups.reduce(0) { $0 + $1.checked }
    let selected = groups.reduce(0) { $0 + ($1.skipReason == nil ? $1.selected.count : 0) }
    let changed = groups.lazy.filter(\.changed).count
    select.isEnabled = count > 0
    select.state = checked == 0 ? .off : checked == count ? .on : .mixed
    status.stringValue = feedback ?? L("access.dbCount", [
      "n": String(selected), "changes": String(changed),
    ])
    status.toolTip = status.stringValue
    dialog.apply.isEnabled = changed > 0
    if rowsChanged {
      table.reloadData()
    } else {
      // A full reload clears the keyboard selection on AppKit.
      table.reloadData(forRowIndexes: IndexSet(rows.indices), columnIndexes: IndexSet(table.tableColumns.indices))
    }
  }

  @objc private func toggleAll() {
    let on = groups.contains { $0.checked != $0.matches.count }
    for group in groups { group.selectMatches(on) }
    update()
  }

  func toggle(_ row: Int) {
    guard rows.indices.contains(row) else { return }
    let (group, name) = rows[row]
    guard !group.matches.isEmpty else { return }
    if let name {
      let key = Data(name.utf8)
      if !group.selected.insert(key).inserted { group.selected.remove(key) }
    } else {
      group.selectMatches(group.checked != group.matches.count)
    }
    table.selectRowIndexes([row], byExtendingSelection: false)
    update()
  }

  /// A reply may insert rows above the user's selection. Keep the viewport and
  /// the space-bar target on the same connection, even with concurrent loads.
  private func refresh(_ group: Group, reply: Result<Any, Error>) {
    let first = table.rows(in: table.visibleRect).location
    let selected = table.selectedRow
    let previous = rows
    let keepVisible = previous.indices.contains(selected) && table.visibleRect.intersects(table.rect(ofRow: selected))
    let offset = previous.indices.contains(first) ? table.visibleRect.minY - table.rect(ofRow: first).minY : 0
    group.loading = false
    if case .success(let value) = reply, let page = value as? Object {
      group.append(page.rows.compactMap { $0.first as? String })
      group.feedback = page.flag("truncated") ? L("access.partial") : nil
    } else {
      group.feedback = L("access.loadFailed")
    }
    table.deselectAll(nil)
    rebuild()
    func index(_ old: Int) -> Int? {
      guard previous.indices.contains(old) else { return nil }
      let anchor = previous[old]
      return rows.firstIndex { row in
        row.group === anchor.group && SQL.sameName(row.database ?? "", anchor.database ?? "")
      }
    }
    if let row = index(first) { table.scroll(NSPoint(x: 0, y: table.rect(ofRow: row).minY + offset)) }
    if let row = index(selected) {
      table.selectRowIndexes([row], byExtendingSelection: false)
      if keepVisible { table.scrollRowToVisible(row) }
    }
  }

  private func discover(_ group: Group) {
    let p = group.profile
    guard !group.loading, !p.flag("locked") else { return }
    group.loading = true
    update()
    catalog(["op": "query", "id": p.str("id"), "revision": p.num("revision"),
      "sql": "SHOW DATABASES"]) { [weak self] reply in
      guard let self, self.dialog.panel.isVisible else { return }
      self.refresh(group, reply: reply)
    }
  }

  private func add(_ group: Group) {
    guard let name = inputValue(L("access.addDB"), detail: MCPAccess.identity(group.profile),
      placeholder: L("access.exactDB"), action: L("access.add"), symbol: "cylinder.split.1x2")
    else { return }
    guard Self.valid(name) else { update(L("access.invalidDB")); return }
    group.append([name])
    group.selected.insert(Data(name.utf8))
    search.stringValue = ""
    filter()
    if let index = rows.firstIndex(where: { row in
      row.group === group && row.database.map { SQL.sameName($0, name) } == true
    }) { table.scrollRowToVisible(index) }
  }

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
    // AppKit can ask for a previous row while updating the scroll range.
    guard rows.indices.contains(row), rows[row].database == nil else { return 28 }
    return rows[row].group.feedback == nil ? 46 : 64
  }

  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard rows.indices.contains(row), let column else { return nil }
    let (group, name) = rows[row]
    let p = group.profile
    let title = MCPAccess.name(p)
    if column.identifier.rawValue == "actions" {
      guard name == nil else { return nil }
      if group.skipReason != nil || p.lite {
        let note = label(group.skipReason ?? "SQLite", 11)
        note.toolTip = note.stringValue
        note.textColor = .secondaryLabelColor
        note.alignment = .center
        let cell = NSTableCellView()
        note.box(0, 14, column.width, 18)
        cell.add(note)
        return cell
      }
      let cell = NSTableCellView()
      let loadText = p.flag("locked") ? "access.locked" : group.loading ? "access.loadingDB" : "access.load"
      let load = Button(L(loadText)) { [weak self] in
        self?.discover(group)
      }
      load.isEnabled = !group.loading && !p.flag("locked")
      load.toolTip = p.flag("locked") ? L("access.locked") : "SHOW DATABASES"
      let add = Button(L("access.addDB")) { [weak self] in self?.add(group) }
      for button in [load, add] { button.setAccessibilityLabel(title + " · " + button.title) }
      let bottom: CGFloat = group.feedback == nil ? 8 : 26
      load.box(0, bottom, 110, 30)
      add.box(118, bottom, 96, 30)
      cell.add(load, add)
      return cell
    }
    if let name {
      let cell = table.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView
        ?? NSTableCellView()
      cell.identifier = column.identifier
      let check = cell.subviews.first as? NSButton
        ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(checked(_:)))
      if check.superview == nil { cell.add(check) }
      check.box(32, 4, column.width - 38, 20)
      check.font = InterfaceType.actionFont
      check.cell?.lineBreakMode = .byTruncatingMiddle
      check.title = DatabaseScope.input([name])
      check.toolTip = title + " · " + check.title
      check.setAccessibilityLabel(check.toolTip)
      check.state = group.contains(name) ? .on : .off
      return cell
    }
    let cell = NSTableCellView()
    let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(checked(_:)))
    check.allowsMixedState = true
    check.isEnabled = !group.matches.isEmpty
    let count = group.checked
    check.state = count == 0 ? .off : count == group.matches.count ? .on : .mixed
    check.setAccessibilityLabel(title + " · " + L("access.allListed"))
    let bottom: CGFloat = group.feedback == nil ? 0 : 18
    check.box(6, bottom + 13, 21, 20)
    let scope = MCPLevel.current(p) == .writeAll ? L("access.allDatabases") + " · " : ""
    let heading = label(scope + title + " · " + profileLabel(p.str("environment")), 12, .semibold)
    heading.box(32, bottom + 23, column.width - 38, 18)
    let detail = label(MCPAccess.target(p), 11)
    detail.textColor = .secondaryLabelColor
    detail.lineBreakMode = .byTruncatingMiddle
    detail.box(32, bottom + 4, column.width - 38, 18)
    cell.toolTip = MCPAccess.identity(p)
    cell.add(check, heading, detail)
    if let message = group.feedback {
      let note = label(message, 11)
      note.toolTip = message
      note.textColor = .secondaryLabelColor
      note.box(32, 4, column.width - 38, 18)
      cell.add(note)
    }
    return cell
  }

  @objc private func checked(_ sender: NSButton) { toggle(table.row(for: sender)) }
  var change: MCPChange? { MCPChange(writes: groups.filter(\.changed).map(\.target)) }
  func run() -> MCPChange? { dialog.run() ? change : nil }
}
