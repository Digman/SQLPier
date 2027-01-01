import AppKit

enum ServerReport: String, CaseIterable {
  case version = "menu.engine"
  case processes = "menu.process"
  case variables = "menu.variables"
  case status = "menu.profile"
  case grants = "menu.grants"
  case engines = "menu.engines"
  case charsets = "menu.charsets"
  case collations = "menu.collations"
  case databases = "menu.attached"
  case options = "menu.compileOptions"

  func query(lite: Bool) -> String? {
    if lite {
      switch self {
      case .version: return "SELECT sqlite_version() AS version"
      case .databases: return "PRAGMA database_list"
      case .options: return "PRAGMA compile_options"
      default: return nil
      }
    }
    switch self {
    case .version: return "SELECT VERSION() AS version, CURRENT_USER() AS account"
    case .processes: return "SHOW FULL PROCESSLIST"
    case .variables: return "SHOW GLOBAL VARIABLES"
    case .status: return "SHOW GLOBAL STATUS"
    case .grants: return "SHOW GRANTS"
    case .engines: return "SHOW ENGINES"
    case .charsets: return "SHOW CHARACTER SET"
    case .collations: return "SHOW COLLATION"
    case .databases, .options: return nil
    }
  }

  static func stopStatement(headers: [String], row: [Any]) -> String? {
    guard let i = headers.firstIndex(where: { $0.lowercased() == "id" }), row.indices.contains(i),
      let id = UInt64(cellText(row[i])), id > 0 else { return nil }
    return "KILL QUERY \(id);"
  }
}

extension Workspace {
  func maintenance(_ key: String) {
    guard let shape, !shape.lite, !shape.view, owner?.permits(key) == true,
      ["menu.analyzeTable", "menu.optimizeTable"].contains(key) else { return }
    let verb = key == "menu.analyzeTable" ? "ANALYZE" : "OPTIMIZE"
    draft(verb + " TABLE " + shape.target + ";")
  }

  func manage(_ report: ServerReport) {
    guard let owner, owner.active === self, owner.permits(report.rawValue),
      report.query(lite: profile.lite) != nil else { return }
    for panel in owner.toolsOpen where panel.source?.workspace === self {
      if let page = panel.controller as? ManagementPage {
        panel.displayTool()
        page.show(report)
        return
      }
    }
    let page = ManagementPage(self)
    page.panel = openPage(.management, title: L("manage.title"), content: page.root, retaining: page) {
      [weak page] in page?.close()
    }
    if page.panel != nil { page.show(report) }
  }
}

private final class ManagementTable: NSTableView {
  weak var page: ManagementPage?
  @objc(copy:) func copySelection(_ sender: Any?) { page?.copyRows() }
  override func menu(for event: NSEvent) -> NSMenu? {
    let i = row(at: convert(event.locationInWindow, from: nil))
    guard i >= 0, let page else { return nil }
    if !selectedRowIndexes.contains(i) { selectRowIndexes([i], byExtendingSelection: false) }
    return page.contextMenu()
  }
}

/// One on-demand report per connection. Refreshes keep the last complete grid
/// visible until all batches for the new report arrive. No polling or history.
final class ManagementPage: NSObject, NSTableViewDelegate, NSTableViewDataSource, NSSearchFieldDelegate {
  weak var workspace: Workspace?
  weak var panel: ToolPanel?
  let root = Panel(Design.canvas)
  private let strip = Panel(Design.surface), bottom = Panel(Design.surface)
  private let table = ManagementTable()
  private lazy var scroll = scrollPane(table)
  private let search = NSSearchField()
  private let switcher = popup([])
  private let status = label("", 11.5), caption = label("", 12, .medium)
  private lazy var refresh = Button(icon: "arrow.clockwise", tip: L("ui.refresh")) { [weak self] in
    self?.reload()
  }
  private lazy var cancel = Button(icon: "stop.circle", tip: L("ui.stop"), shortcut: "ui.stop") { [weak self] in self?.stop() }
  private lazy var copy = Button(L("ui.copy"), "doc.on.doc") { [weak self] in self?.copyRows() }
  private lazy var inspect = Button(L("manage.sql"), "chevron.left.forwardslash.chevron.right") {
    [weak self] in self?.openStatement()
  }
  private let spinner = NSProgressIndicator()
  private let reports: [ServerReport]
  private let id: String, revision: Int
  private var reader: CatalogReader?
  private var report: ServerReport = .version
  private var headings = [String](), records = Cells(), visible = Cells()
  private var order: Int?, ascending = true
  private var generation = 0, displayRevision = 0
  private var complete = false
  private var refreshIssue: String?
  var canStop: Bool { reader != nil }

  init(_ ws: Workspace) {
    workspace = ws
    id = ws.profile.str("id")
    revision = ws.profile.num("revision")
    reports = ServerReport.allCases.filter { $0.query(lite: ws.profile.lite) != nil }
    super.init()
    root.box(0, 0, 760, 476)
    strip.edges = .minYEdge
    bottom.edges = .maxYEdge
    root.add(strip, scroll, bottom)
    strip.add(switcher, caption, search, refresh, cancel, spinner)
    bottom.add(status, inspect, copy)
    switcher.addItems(withTitles: reports.map { L($0.rawValue) })
    switcher.setAccessibilityLabel(L("manage.title"))
    switcher.target = self
    switcher.action = #selector(pick)
    search.placeholderString = L("manage.find")
    search.setAccessibilityLabel(L("manage.find"))
    search.delegate = self
    search.sendsSearchStringImmediately = false
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isIndeterminate = true
    spinner.isDisplayedWhenStopped = false
    caption.stringValue = ws.profile.str("name")
    caption.toolTip = caption.stringValue
    caption.textColor = Design.muted
    table.style = .fullWidth
    table.rowHeight = 25
    table.intercellSpacing = NSSize(width: 1, height: 0)
    table.usesAlternatingRowBackgroundColors = true
    table.allowsMultipleSelection = true
    table.allowsColumnReordering = false
    table.columnAutoresizingStyle = .noColumnAutoresizing
    table.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
    table.page = self
    table.delegate = self
    table.dataSource = self
    table.target = self
    table.doubleAction = #selector(detail)
    root.onResize = { [weak self] in self?.layout() }
    layout()
  }

  private func layout() {
    let w = root.bounds.width, h = root.bounds.height
    strip.box(0, h - 45, w, 45)
    switcher.box(12, 9, 194, 27)
    caption.box(219, 13, w - 530, 19)
    search.box(w - 300, 10, 216, 25)
    spinner.box(w - 72, 14, 16, 16)
    refresh.iconBox(w - 43, 8)
    cancel.frame = refresh.frame
    scroll.box(0, 41, w, h - 86)
    bottom.box(0, 0, w, 41)
    status.box(16, 11, w - 274, 19)
    inspect.box(w - 246, 6, 140, 29)
    copy.box(w - 102, 6, 90, 29)
  }

  @objc private func pick() {
    guard reports.indices.contains(switcher.indexOfSelectedItem) else { return }
    show(reports[switcher.indexOfSelectedItem])
  }

  func show(_ value: ServerReport) {
    guard let i = reports.firstIndex(of: value) else { return }
    if value != report {
      stop()
      records = []
      visible = []
      headings = []
      order = nil
      search.stringValue = ""
      configure()
    }
    report = value
    switcher.selectItem(at: i)
    panel?.title = L(value.rawValue)
    workspace?.refreshPageStrip()
    reload()
  }

  private var current: Bool {
    guard let ws = workspace, let panel, panel.presented, let owner = panel.host,
      owner.workspaces.contains(where: { $0 === ws }),
      ws.profile.str("id") == id, ws.profile.num("revision") == revision else { return false }
    return true
  }
  private func loading(_ busy: Bool) {
    if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    cancel.isHidden = !busy
    refresh.isHidden = busy
    inspect.isEnabled = !busy
    copy.isEnabled = !busy && table.numberOfSelectedRows > 0
    workspace?.updateRun()
  }

  func stop() {
    guard let active = reader else { return }
    generation += 1
    reader = nil
    active.cancel()
    loading(false)
    refreshIssue = L("manage.stopped")
    summarize()
  }
  func close() {
    stop()
    panel?.finishTool()
  }

  func reload() {
    guard current, let ws = workspace, reader == nil, let sql = report.query(lite: ws.profile.lite)
    else { return }
    generation += 1
    let token = generation
    let task = ws.readerForCatalog(sql: sql, database: ws.database)
    reader = task
    complete = false
    refreshIssue = nil
    loading(true)
    status.stringValue = L("diff.read")
    status.toolTip = status.stringValue
    status.textColor = Design.muted
    var data = Cells(), size = 0
    task.start { [weak self, weak task] batch, finished, error in
      guard let self, let task, self.reader === task, token == self.generation else { return }
      guard self.current else { self.stop(); return }
      for row in batch {
        size += row.reduce(0) { $0 + cellText($1).utf8.count + 24 }
      }
      let large = size > 32 << 20 || data.count + batch.count > 50_000
      if !large { data += batch }
      guard finished || large || error != nil else { return }
      self.reader = nil
      self.loading(false)
      if large { task.cancel() }
      guard !large, error == nil, !task.headers.isEmpty, data.allSatisfy({ $0.count == task.headers.count })
      else {
        self.refreshIssue = error?.localizedDescription ?? L(large ? "manage.limit" : "ui.invalid_result")
        self.summarize()
        return
      }
      if self.headings != task.headers { self.order = nil }
      self.complete = true
      self.headings = task.headers
      self.records = data
      self.configure()
      self.filter()
    }
  }

  private func configure() {
    table.deselectAll(nil)
    for column in table.tableColumns { table.removeTableColumn(column) }
    for (i, name) in headings.enumerated() {
      let col = NSTableColumn(identifier: .init(String(i)))
      col.headerCell = ColumnTitle(textCell: name)
      col.title = name
      col.minWidth = 64
      let longest = records.prefix(60).map { cellText($0[i]).count }.max() ?? 0
      let cap: CGFloat = headings.count <= 2 ? 640 : 420
      col.width = min(cap, max(96, CGFloat(max(longest, name.count)) * 7.4 + 28))
      table.addTableColumn(col)
    }
    table.reloadData()
  }
  func controlTextDidChange(_ notification: Notification) {
    guard (search.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
    filter()
  }
  private func filter() {
    displayRevision += 1
    table.deselectAll(nil)
    visible = ColumnFilter.page(records, search: search.stringValue, condition: nil, order: order,
      ascending: ascending)
    table.reloadData()
    for (i, column) in table.tableColumns.enumerated() {
      column.title = headings[i] + (i == order ? (ascending ? " ↑" : " ↓") : "")
    }
    if !canStop { summarize() }
  }
  private func summarize() {
    var counts = ["shown": String(visible.count), "total": String(records.count)]
    if let refreshIssue {
      counts["issue"] = refreshIssue
      status.textColor = .systemRed
      status.stringValue = headings.isEmpty ? refreshIssue : L("manage.previous", counts)
    } else {
      status.textColor = Design.muted
      status.stringValue = L("diff.count", counts)
    }
    status.toolTip = status.stringValue
  }

  func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
  func tableViewSelectionDidChange(_ notification: Notification) {
    copy.isEnabled = table.numberOfSelectedRows > 0 && !canStop
  }
  func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
    guard let i = Int(tableColumn.identifier.rawValue) else { return }
    ascending = order != i || !ascending
    order = i
    filter()
  }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard let id = tableColumn?.identifier, let i = Int(id.rawValue),
      visible.indices.contains(row), visible[row].indices.contains(i) else { return nil }
    let cell = table.makeView(withIdentifier: id, owner: self) as? ComparisonCell ?? ComparisonCell(id)
    cell.set(cellText(visible[row][i]))
    return cell
  }

  func copyRows() {
    guard !canStop, table.numberOfSelectedRows > 0 else { return }
    let rows = table.selectedRowIndexes.filter(visible.indices.contains).map { visible[$0].map(FieldValue.init) }
    clipboard(GridTransfer(names: headings, rows: rows).tsv(headers: true))
  }
  @objc private func detail() {
    let index = table.selectedRow
    guard visible.indices.contains(index) else { return }
    showText(L(report.rawValue), zip(headings, visible[index]).map { $0 + "\n" + cellText($1) }.joined(separator: "\n\n"))
  }
  private func openStatement() {
    guard current, let ws = workspace, let sql = report.query(lite: ws.profile.lite) else { return }
    if ws.owner?.peer === ws { ws.owner?.selectFocus(ws) }
    else if ws.owner?.active !== ws { ws.owner?.activate(ws) }
    ws.newTab(sql: sql + ";", title: L(report.rawValue))
  }

  func contextMenu() -> NSMenu {
    let menu = NSMenu()
    menu.entry("ui.copy", "doc.on.doc", !canStop) { [weak self] in self?.copyRows() }
    menu.entry("manage.details", "list.bullet.rectangle") { [weak self] in self?.detail() }
    if complete, report == .processes, table.numberOfSelectedRows == 1, visible.indices.contains(table.selectedRow),
      let sql = ServerReport.stopStatement(headers: headings, row: visible[table.selectedRow]),
      workspace?.profile.flag("readonly") == false {
      menu.divide()
      menu.entry("manage.stop", "stop.circle", !canStop) { [weak self] in
        guard let self, let ws = self.workspace, self.current, self.complete,
          self.table.numberOfSelectedRows == 1, self.visible.indices.contains(self.table.selectedRow),
          ServerReport.stopStatement(headers: self.headings, row: self.visible[self.table.selectedRow]) == sql,
          !ws.profile.flag("readonly") else { return }
        if ws.owner?.peer === ws { ws.owner?.selectFocus(ws) }
        else if ws.owner?.active !== ws { ws.owner?.activate(ws) }
        ws.newTab(sql: "-- " + L("manage.checkProcess") + "\n" + sql, title: L("menu.process"), draft: true)
      }
    }
    let token = generation, revision = displayRevision, selected = table.selectedRowIndexes
    menu.requireTarget { [weak self] in
      self?.generation == token && self?.current == true && self?.displayRevision == revision
        && self?.table.selectedRowIndexes == selected
    }
    return menu
  }
}
