import AppKit

/// Snapshot exactly the rows shown in the confirmation. Never infer success
/// from the reply alone or retry a write after losing the reply.
struct MCPChange {
  let profiles: [Object]
  let enable: Bool
  init?(_ selected: [Object], enable: Bool) {
    let diff = selected.filter { $0.flag("mcp") != enable }
    let ids = Set(diff.map { $0.str("id") })
    guard !diff.isEmpty, ids.count == diff.count, !ids.contains(""),
      diff.allSatisfy({ p in
        p["mcp"] is Bool
          && ["revision", "viewRevision", "accessRevision"].allSatisfy {
            p[$0] is Int && p.num($0) >= 0 && p.num($0) < Int.max
          }
      })
    else { return nil }
    self.profiles = diff
    self.enable = enable
  }
  var request: Object {
    let targets: [Object] = profiles.map { p in
      [
        "id": p.str("id"), "revision": p.num("revision"), "viewRevision": p.num("viewRevision"),
        "accessRevision": p.num("accessRevision"), "expectedMCP": p.flag("mcp"),
      ]
    }
    return ["op": "permissions", "enabled": enable, "targets": targets]
  }
  func verified(_ receipt: Any, _ fresh: [Object]) -> Bool {
    guard let changes = receipt as? [Object], changes.count == profiles.count else { return false }
    let grouped = Dictionary(grouping: fresh, by: { $0.str("id") })
    return profiles.enumerated().allSatisfy { i, p in
      let id = p.str("id")
      guard let rows = grouped[id], rows.count == 1, let now = rows.first,
        now["mcp"] as? Bool == enable, now.num("revision") == p.num("revision"),
        now.num("viewRevision") == p.num("viewRevision")
      else { return false }
      guard now["revision"] is Int, now["viewRevision"] is Int else { return false }
      let next = p.num("accessRevision") + 1
      return changes[i].str("id") == id && changes[i]["mcp"] as? Bool == enable
        && changes[i].num("accessRevision") == next && now.num("accessRevision") == next
    }
  }
}

final class AccessTable: NSTableView {
  var toggle: ((Int) -> Void)?
  override func mouseDown(with event: NSEvent) {
    guard isEnabled else { return }
    let point = convert(event.locationInWindow, from: nil)
    let index = row(at: point)
    if column(at: point) == 0 && index >= 0 {
      window?.makeFirstResponder(self)
      toggle?(index)
    } else {
      super.mouseDown(with: event)
    }
  }
  override func keyDown(with event: NSEvent) {
    guard isEnabled else { return }
    if event.keyCode == 49 && selectedRow >= 0 {
      toggle?(selectedRow)
    } else {
      super.keyDown(with: event)
    }
  }
}

final class MCPAccess: NSObject, NSTableViewDelegate, NSTableViewDataSource, NSSearchFieldDelegate {
  let root = Panel(.clear), list = AccessTable(), search = NSSearchField()
  let filter = popup(["access.all", "access.on", "access.off", "access.locked"].map { L($0) })
  private let hint = NSTextField(wrappingLabelWithString: L("access.hint"))
  private let message = label("", 11, .medium), totals = label("", 11)
  private let empty = label("", 12)
  lazy var select = NSButton(
    checkboxWithTitle: L("access.select"), target: self, action: #selector(toggleAll))
  lazy var grant = Button("", "checkmark.circle") { [weak self] in self?.confirm(true) }
  lazy var revoke = Button("", "minus.circle") { [weak self] in self?.confirm(false) }
  private lazy var scroll = scrollPane(list, horizontal: false)
  private(set) var records = [Object](), visible = [Object]()
  private(set) var busy = false, loaded = false
  private var generation = 0
  var onReady: (() -> Void)?
  var sender: (Object, @escaping (Result<Any, Error>) -> Void) -> Void = RPC.send

  override init() {
    super.init()
    search.placeholderString = L("access.find")
    search.setAccessibilityLabel(L("access.find"))
    search.delegate = self
    search.sendsSearchStringImmediately = true
    filter.target = self
    filter.action = #selector(filterChanged)
    filter.setAccessibilityLabel(L("access.filter"))
    select.allowsMixedState = true
    select.font = .systemFont(ofSize: 12)
    totals.alignment = .right
    totals.textColor = .secondaryLabelColor
    hint.textColor = .secondaryLabelColor
    hint.font = .systemFont(ofSize: 11.5)
    empty.textColor = .secondaryLabelColor
    empty.alignment = .center
    grant.style = .primary
    list.style = .fullWidth
    list.usesAlternatingRowBackgroundColors = true
    list.allowsColumnReordering = false
    list.allowsColumnResizing = false
    list.allowsEmptySelection = true
    list.allowsMultipleSelection = true
    list.columnAutoresizingStyle = .noColumnAutoresizing
    list.intercellSpacing = NSSize(width: 0, height: 1)
    list.rowHeight = 30
    list.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
    list.setAccessibilityLabel(L("settings.scope"))
    for (i, title) in ["", L("access.name"), L("access.target"), L("access.state")].enumerated() {
      let col = NSTableColumn(identifier: .init(String(i)))
      col.headerCell = ColumnTitle(textCell: title)
      col.title = title
      col.isEditable = false
      col.minWidth = 30
      list.addTableColumn(col)
    }
    list.dataSource = self
    list.delegate = self
    list.toggle = { [weak self] i in self?.toggle(i) }
    scroll.borderType = .bezelBorder
    root.add(hint, search, filter, select, totals, scroll, empty, message, grant, revoke)
    root.onResize = { [weak self] in self?.layout() }
    update()
  }

  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    guard w >= 400, h >= 270 else { return }
    hint.box(1, h - 35, w - 2, 34)
    search.box(0, h - 70, w - 168, 27)
    filter.box(w - 161, h - 71, 162, 29)
    select.box(0, h - 98, 193, 23)
    totals.box(194, h - 97, w - 196, 21)
    scroll.box(0, 43, w, h - 146)
    let available = floor(scroll.contentSize.width)
    let left = floor(available * 0.31)
    for (column, width) in zip(list.tableColumns, [34, left, available - left - 165, 130]) {
      column.width = width
    }
    empty.box(8, scroll.frame.midY - 20, w - 16, 24)
    message.box(0, 5, w - 298, 26)
    revoke.box(w - 294, 2, 142, 31)
    grant.box(w - 146, 2, 146, 31)
  }

  static func name(_ p: Object) -> String {
    p.str("id") == "demo" ? "SQLPier · " + L("profile.demo") : p.str("name")
  }
  static func target(_ p: Object) -> String {
    if p.lite { return p.str("id") == "demo" ? "SQLite · :memory:" : p.str("sqlite") }
    let host = p.str("host")
    let address = host.contains(":") ? "[\(host)]" : host
    let db = p.str("database")
    let tunnel = p.str("ssh")
    return "\(p.str("user"))@\(address):\(p.num("port"))" + (db.isEmpty ? "" : " / " + db)
      + (tunnel.isEmpty ? "" : " · SSH " + tunnel)
  }
  static func identity(_ p: Object) -> String {
    [name(p) + "  ·  " + profileLabel(p.str("environment")), target(p), "ID   " + p.str("id")]
      .joined(separator: "\n")
  }
  static func state(_ p: Object) -> String {
    if !p.flag("mcp") { return L("access.off") }
    return p.flag("locked") ? L("access.lockedOn") : L("access.readOnly")
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard visible.indices.contains(row), let column else { return nil }
    let p = visible[row]
    let key = column.identifier
    if key.rawValue == "0" {
      let check =
        list.makeView(withIdentifier: key, owner: self) as? NSButton
        ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(checked(_:)))
      check.identifier = key
      check.state = list.isRowSelected(row) ? .on : .off
      check.setAccessibilityLabel(Self.name(p))
      check.isEnabled = !busy
      return check
    }
    let cell =
      list.makeView(withIdentifier: key, owner: self) as? NSTableCellView ?? NSTableCellView()
    cell.identifier = key
    cell.box(0, 0, column.width, list.rowHeight)
    let field = cell.textField ?? label("", 12)
    if field.superview == nil {
      cell.add(field)
      cell.textField = field
      field.box(6, 5, column.width - 10, 19)
      field.autoresizingMask = [.width]
    }
    cell.toolTip = Self.identity(p)
    switch key.rawValue {
    case "1":
      field.stringValue = Self.name(p)
      field.font = .systemFont(ofSize: 12, weight: .medium)
      field.textColor = .labelColor
    case "2":
      field.stringValue = Self.target(p)
      field.lineBreakMode = .byTruncatingMiddle
      field.textColor = .secondaryLabelColor
    default:
      field.stringValue = Self.state(p)
      field.font = .systemFont(ofSize: 11.5, weight: .medium)
      field.textColor =
        !p.flag("mcp") ? Design.muted : p.flag("locked") ? .systemOrange : Design.positive
    }
    return cell
  }
  @objc private func checked(_ sender: NSButton) { toggle(list.row(for: sender)) }
  func toggle(_ row: Int) {
    guard !busy, loaded, visible.indices.contains(row) else { return }
    if list.isRowSelected(row) {
      list.deselectRow(row)
    } else {
      list.selectRowIndexes([row], byExtendingSelection: true)
    }
  }
  @objc func toggleAll() {
    guard !busy, loaded else { return }
    if list.numberOfSelectedRows == visible.count {
      list.deselectAll(nil)
    } else {
      list.selectAll(nil)
    }
    update()
  }
  func tableViewSelectionDidChange(_ notification: Notification) { update() }
  func controlTextDidChange(_ obj: Notification) { filterChanged() }
  @objc func filterChanged() {
    guard !busy else { return }
    list.deselectAll(nil)
    let term = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    visible = records.filter { p in
      let on = p.flag("mcp")
      switch filter.indexOfSelectedItem {
      case 1: if !on { return false }
      case 2: if on { return false }
      case 3: if !on || !p.flag("locked") { return false }
      default: break
      }
      return term.isEmpty || Self.identity(p).localizedCaseInsensitiveContains(term)
    }
    list.reloadData()
    list.scroll(.zero)
    update()
  }
  var selected: [Object] {
    list.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
  }

  private var feedback = "", failed = false
  private func update() {
    let active = loaded && !busy
    for control in [list, search, filter] as [NSControl] { control.isEnabled = active }
    select.isEnabled = active && !visible.isEmpty
    let rows = selected
    let on = rows.filter { $0.flag("mcp") }.count
    select.state = rows.isEmpty ? .off : rows.count == visible.count ? .on : .mixed
    list.enumerateAvailableRowViews { view, index in
      if let check = view.view(atColumn: 0) as? NSButton {
        check.state = self.list.isRowSelected(index) ? .on : .off
        check.isEnabled = active
      }
    }
    let count = records.filter { $0.flag("mcp") }.count
    let locked = records.filter { $0.flag("mcp") && $0.flag("locked") }.count
    totals.stringValue =
      loaded
      ? L(
        "access.count",
        [
          "on": String(count), "locked": String(locked),
          "all": String(records.count), "shown": String(visible.count),
        ]) : ""
    empty.isHidden = !visible.isEmpty
    empty.stringValue = loaded ? L("access.none") : L(busy ? "access.saving" : "access.wait")
    for (button, n, key) in [
      (grant, rows.count - on, "access.enable"), (revoke, on, "access.disable"),
    ] {
      button.title = L(key, ["n": String(n)])
      button.setAccessibilityLabel(button.title)
      button.isEnabled = active && n > 0
    }
    message.textColor = failed ? .systemRed : .secondaryLabelColor
    if busy {
      message.stringValue = L("access.saving")
    } else if !loaded || (rows.isEmpty && !feedback.isEmpty) {
      message.stringValue = feedback
    } else {
      message.stringValue =
        rows.isEmpty ? L("access.instructions") : L("access.selected", ["n": String(rows.count)])
    }
    message.toolTip = message.stringValue
  }

  func prepare() {
    guard !busy else { return }
    generation += 1
    loaded = false
    failed = false
    feedback = ""
    records = []
    filterChanged()
  }
  func unavailable(_ reason: String) {
    guard !busy else { return }
    prepare()
    failed = true
    feedback = reason
    update()
    empty.stringValue = L("ui.request_failed")
  }
  func load() {
    guard !busy else { return }
    prepare()
    readBack(nil)
  }
  private func readBack(_ write: (MCPChange, Result<Any, Error>)?) {
    let token = generation
    sender(["op": "list"]) { [weak self] response in
      guard let self, token == self.generation else { return }
      self.busy = false
      guard case .success(let payload) = response, let rows = payload as? [Object] else {
        if write != nil {
          self.unavailable(L("access.unknown"))
        } else if case .failure(let e) = response {
          self.unavailable(e.localizedDescription)
        } else {
          self.unavailable(L("ui.request_failed"))
        }
        return
      }
      self.records = rows
      self.loaded = true
      self.feedback = ""
      self.failed = false
      if let (change, reply) = write {
        switch reply {
        case .success(let receipt) where change.verified(receipt, rows):
          self.feedback = L(
            change.enable ? "access.enabled" : "access.disabled",
            ["n": String(change.profiles.count)])
        case .failure(let e) where (e as? PierError)?.serverReply == true:
          self.failed = true
          self.feedback = e.localizedDescription
        default:
          self.failed = true
          self.feedback = L("access.unverified")
        }
        if let app = NSApp.delegate as? App {
          app.statusMenu.refresh()
          app.windows.forEach { $0.reloadProfiles() }
        }
      }
      self.filterChanged()
      self.onReady?()
    }
  }

  func confirm(_ enable: Bool) {
    guard loaded, !busy, let change = MCPChange(selected, enable: enable) else {
      return
    }
    let token = generation
    let text = NSTextView()
    text.isEditable = false
    text.isSelectable = true
    text.isRichText = false
    text.textContainerInset = NSSize(width: 10, height: 9)
    text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    text.textContainer?.widthTracksTextView = true
    text.isVerticallyResizable = true
    let box = scrollPane(text, horizontal: false)
    box.borderType = .bezelBorder
    box.box(0, 0, 550, min(268, CGFloat(change.profiles.count) * 72 + 14))
    text.frame = box.contentView.bounds
    text.autoresizingMask = [.width]
    text.string = change.profiles.enumerated().map { i, p in
      "\(i+1).  " + Self.identity(p) + (p.flag("locked") ? "  ·  " + L("access.locked") : "")
    }.joined(separator: "\n\n")
    text.scrollRangeToVisible(NSRange(location: 0, length: 0))
    let review = FormDialog(
      L(enable ? "access.grantTitle" : "access.revokeTitle", ["n": String(change.profiles.count)]),
      L(enable ? "access.grantBody" : "access.revokeBody"),
      confirm: L(enable ? "access.confirmOn" : "access.confirmOff"), content: box, symbol: "lock.shield")
    review.panel.initialFirstResponder = review.cancel
    let answer = review.run()
    guard answer, token == generation, !busy else { return }
    busy = true
    update()
    sender(change.request) { [weak self] reply in self?.readBack((change, reply)) }
  }
}
