import AppKit

final class CopyList: NSTableView {
  var toggle: (() -> Void)?

  override func keyDown(with event: NSEvent) {
    if event.keyCode == 49, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
      !selectedRowIndexes.isEmpty, let toggle {
      toggle()
      return
    }
    super.keyDown(with: event)
  }
}

extension DatabaseCopy: NSTableViewDelegate, NSTableViewDataSource {
  func setup(_ list: NSTableView, title: String, columns: [(String, String, CGFloat)]) {
    list.style = list === results ? .plain : .fullWidth
    list.allowsColumnReordering = false
    list.allowsMultipleSelection = list === tables
    list.usesAlternatingRowBackgroundColors = true
    list.rowHeight = 28
    list.headerView = GridHeader(frame: .init(x: 0, y: 0, width: 400, height: 24))
    list.intercellSpacing = .init(width: 0, height: 1)
    list.columnAutoresizingStyle = .noColumnAutoresizing
    list.setAccessibilityLabel(title)
    for (id, heading, width) in columns {
      let c = NSTableColumn(identifier: .init(id))
      c.title = heading
      c.headerCell = ColumnTitle(textCell: heading)
      c.minWidth = min(50, width)
      c.width = width
      if list !== results { c.resizingMask = [] }
      list.addTableColumn(c)
    }
    list.dataSource = self
    list.delegate = self
  }

  func numberOfRows(in tableView: NSTableView) -> Int {
    if tableView === dbTable { return shown.count }
    if tableView === tables { return visible.count }
    return job?.items.count ?? 0
  }

  func tableView(_ list: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: list, owner: self)
  }

  func tableView(_ list: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let id = column?.identifier else { return nil }
    let key = id.rawValue
    func text(_ value: String, tone: NSColor = Design.text, icon: String? = nil) -> NSView {
      let cell = list.makeView(withIdentifier: id, owner: self) as? ComparisonCell ?? ComparisonCell(id)
      cell.set(value, color: tone, icon: icon)
      cell.textField?.alignment = column?.headerCell.alignment == .center ? .center : .left
      return cell
    }
    if list === results {
      guard let job, job.items.indices.contains(row) else { return nil }
      let item = job.items[row], report = item["report"] as? Object ?? [:]
      let action = item.str("action")
      switch key {
      case "from", "to":
        let name = item.str(key), table = item.str("table")
        if list.tableColumns[1].isHidden {
          let cell = text(table)
          cell.toolTip = SQL.qualified(item.str("from"), table) + "  →  " + SQL.qualified(item.str("to"), table)
          return cell
        }
        let title = [name, table].contains { $0.contains(".") || $0.contains("`") }
          ? SQL.qualified(name, table) : "\(name).\(table)"
        return text(title)
      case "action":
        let create = item.flag("createDatabase") ? L("copy.plusDatabase") + " " : ""
        let label = create + copyText("action." + action)
        let compact = showingCounts && !list.tableColumns[1].isHidden
        let symbol: String, tone: NSColor
        switch action {
        case "rebuild": (symbol, tone) = ("exclamationmark.triangle", .systemRed)
        case "merge": (symbol, tone) = ("arrow.triangle.merge", Design.text)
        case "skip": (symbol, tone) = ("forward.end", Design.muted)
        default: (symbol, tone) = ("plus.circle", Design.accent)
        }
        return text(label, tone: tone, icon: compact ? nil : symbol)
      case "conflict":
        return action == "merge" ? text(copyText("conflict." + item.str(key))) : text("—", tone: Design.muted)
      case "state":
        if report.flag("unknown") { return text(L("copy.phase.unknown"), tone: .systemRed) }
        if report.flag("failed") { return text(L("copy.phase.failed"), tone: .systemRed) }
        if action == "skip" {
          return text(L(report.flag("done") ? "copy.skipped" : "copy.noAction"), tone: Design.muted)
        }
        if report.flag("done") {
          return text(L(report.flag("verified") ? "copy.verified" : "copy.phase.finished"), tone: Design.positive)
        }
        if job.busy && row == job.status.num("current") { return text(copyText("stage." + job.status.str("stage"))) }
        return text(L("copy.pending"), tone: Design.muted)
      default:
        return text(job.requestID.isEmpty || action == "skip" || options.mode == .schema ? "—" : String(report.num(key)))
      }
    }

    let isDB = list === dbTable
    guard isDB ? shown.indices.contains(row) : visible.indices.contains(row),
      let mapping = isDB ? shown[row] : active else { return nil }
    let name = isDB ? mapping.source : visible[row]
    switch key {
    case "check":
      let check = list.makeView(withIdentifier: id, owner: self) as? NSButton
        ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(checked(_:)))
      check.identifier = id
      check.allowsMixedState = isDB
      check.state = isDB ? (mapping.partial ? .mixed : mapping.included ? .on : .off)
        : mapping.contains(name) ? .on : .off
      check.setAccessibilityLabel(name)
      return check
    case "to": return text(mapping.target, tone: Design.muted)
    case "policy":
      let button = list.makeView(withIdentifier: id, owner: self) as? NSPopUpButton
        ?? popup([L("copy.follow")] + CopyConflict.allCases.map { copyText("conflict." + $0.rawValue) })
      button.identifier = id
      button.target = self
      button.action = #selector(policyChanged(_:))
      button.setAccessibilityLabel(name + " · " + L("copy.conflict"))
      button.selectItem(at: mapping.policy(name).flatMap { CopyConflict.allCases.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
      button.controlSize = .small
      return button
    default: return text(name)
    }
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    guard !refreshing, let list = notification.object as? NSTableView else { return }
    if list === results { showDetail() }
    if list === dbTable && shown.indices.contains(list.selectedRow) { activate(shown[list.selectedRow]) }
  }

  func clearDetail() {
    detailRow = nil
    reportText.stringValue = ""
    detailPath.stringValue = ""
    sql.showSQL("", lite: false)
    sqlBox.isHidden = true
  }

  func showDetail() {
    let row = results.selectedRow
    guard let job, !job.busy, job.phase != .missing, detailRow != row else { return }
    clearDetail()
    guard job.items.indices.contains(row) else { layout(); return }
    detailRow = row
    let item = job.items[row], report = item["report"] as? Object ?? [:]
    let action = item.str("action")
    let from = SQL.qualified(item.str("from"), item.str("table"))
    let to = SQL.qualified(item.str("to"), item.str("table"))
    let hasSQL = action == "create" || action == "rebuild"
    detailTitle.stringValue = L(hasSQL ? "index.preview" : "copy.details")
    detailPath.stringValue = "\(from)  →  \(to)"
    detailPath.toolTip = detailPath.stringValue
    var lines = [String]()
    if action == "merge" { lines.append(copyText("note." + item.str("conflict"))) }
    if action == "skip" { lines.append(L("copy.skipNote")) }
    if !job.requestID.isEmpty {
      if action != "skip" && options.mode != .schema {
        lines.append(["inserted", "updated", "skipped", "unchanged"].map {
          "\(copyText($0)) \(report.num($0))"
        }.joined(separator: "   ·   "))
      }
      let keys = ["databaseCreated", "dropped", "created", "verified"].filter { report.flag($0) }
      var events = keys.map { copyText($0) }
      if item.num("constraints") > 0 {
        events.append(L("copy.constraints", ["done": String(report.num("constraints")),
          "total": String(item.num("constraints"))]))
      }
      if !events.isEmpty { lines.append(events.joined(separator: "   ·   ")) }
    }
    reportText.stringValue = lines.joined(separator: "\n")
    reportText.toolTip = reportText.stringValue
    sqlBox.isHidden = !hasSQL
    layout()
    results.scrollRowToVisible(row)
    guard hasSQL else { return }
    job.detail(row) { [weak self, weak job] ddl in
      guard let self, let job, self.job === job, detailRow == row else { return }
      sql.showSQL(ddl, lite: false, originalDDL: true)
    }
  }

  func filterDatabases(preferred: CopyMapping? = nil) {
    let prior = preferred ?? active
    let term = dbSearch.stringValue
    shown = mappings.filter { term.isEmpty || $0.source.localizedCaseInsensitiveContains(term) }
    refreshing = true
    dbTable.reloadData()
    let index = shown.firstIndex { $0 === prior } ?? 0
    if !shown.isEmpty {
      dbTable.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
      dbTable.scrollRowToVisible(index)
    }
    refreshing = false
    activate(shown.isEmpty ? nil : shown[index])
  }

  func activate(_ mapping: CopyMapping?) {
    guard active !== mapping else { update(); return }
    let previous = active
    active = mapping
    database.stringValue = mapping?.target ?? ""
    loadTables(switchingFrom: previous)
  }

  func filterTables(refreshDatabases: Bool = false) {
    let query = tableSearch.stringValue
    let names = self.names ?? []
    tables.deselectAll(nil)
    visible = query.isEmpty ? names : names.filter { $0.localizedCaseInsensitiveContains(query) }
    if refreshDatabases { refreshChecks(); return }
    tables.reloadData()
    update()
  }

  func refreshChecks() {
    refreshing = true
    dbTable.reloadData()
    tables.reloadData()
    refreshing = false
    update()
  }

  func checkDatabases(_ enabled: Bool) {
    for mapping in shown { mapping.selectAll(enabled) }
    refreshChecks()
  }

  func bulk(_ choice: Int) {
    guard let active, !visible.isEmpty else { return }
    if tableSearch.stringValue.isEmpty {
      if choice == 2 { active.invert() } else { active.selectAll(choice == 0) }
    } else {
      for name in visible { active.set(name, choice == 2 ? !active.contains(name) : choice == 0) }
    }
    refreshChecks()
  }

  @objc private func checked(_ button: NSButton) {
    if button.isDescendant(of: dbTable) { toggleDatabase(dbTable.row(for: button)) }
    else { toggleTables(tables.row(for: button)) }
  }

  func toggleDatabase(_ row: Int) {
    guard shown.indices.contains(row) else { return }
    let mapping = shown[row]
    mapping.selectAll(!mapping.included || mapping.partial)
    dbTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    refreshChecks()
  }

  private func applyRows(_ row: Int, _ block: (CopyMapping, String) -> Void) {
    guard let active, visible.indices.contains(row) else { return }
    let rows = tables.selectedRowIndexes.contains(row) ? tables.selectedRowIndexes : IndexSet(integer: row)
    for index in rows where visible.indices.contains(index) { block(active, visible[index]) }
    refreshChecks()
  }

  func toggleTables(_ row: Int) {
    guard let active, visible.indices.contains(row) else { return }
    let next = !active.contains(visible[row])
    applyRows(row) { $0.set($1, next) }
  }

  @objc private func policyChanged(_ button: NSPopUpButton) {
    let index = button.indexOfSelectedItem - 1
    let policy = CopyConflict.allCases.indices.contains(index) ? CopyConflict.allCases[index] : nil
    applyRows(tables.row(for: button)) { $0.setPolicy(policy, for: $1) }
  }

  func controlTextDidChange(_ notification: Notification) {
    guard let input = notification.object as? NSControl,
      (input.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
    if input === dbSearch { filterDatabases() }
    if input === tableSearch { filterTables() }
    if input === database { assign(database.stringValue) }
  }

  func comboBoxSelectionDidChange(_ notification: Notification) {
    guard let value = database.objectValueOfSelectedItem as? String else { return }
    assign(value)
  }

  private func assign(_ name: String) {
    guard let active else { return }
    active.target = name
    problem = ""
    dbTable.reloadData()
    update()
  }
}
