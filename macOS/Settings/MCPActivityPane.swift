import AppKit

/// 只保留活动页会展示的元数据。任务年龄与审计时间不是同一个字段，不能按时间配对。
struct MCPActivityRow {
  enum Status: String, CaseIterable {
    case running, success, failed, preview, committed, rolledBack = "rolled_back", rejected, unknown, accepted

    var title: String {
      switch self {
      case .running: return L("history.running")
      case .success: return L("history.success")
      case .failed: return L("history.failed")
      case .preview: return L("activity.preview")
      case .committed: return L("activity.committed")
      case .rolledBack: return L("activity.rolledBack")
      case .rejected: return L("activity.rejected")
      case .unknown: return L("history.unknown")
      case .accepted: return L("audit.accepted")
      }
    }

    var mark: String {
      switch self {
      case .running: return "…"
      case .accepted: return "→"
      case .success, .committed: return "✓"
      case .failed, .rejected: return "×"
      case .preview: return "◇"
      case .rolledBack: return "↶"
      case .unknown: return "?"
      }
    }

    var color: NSColor {
      switch self {
      case .running, .accepted: return Design.accent
      case .success, .committed: return Design.positive
      case .failed, .rejected: return .systemRed
      case .rolledBack, .unknown: return .systemOrange
      case .preview: return Design.muted
      }
    }
  }

  enum Column: String {
    case status = "transfer.status", client = "activity.client", action = "activity.action"
    case connection = "access.name", duration = "perf.duration", started = "activity.started", time = "activity.recorded"
    case source = "audit.source", affected = "audit.affected"
  }

  let client: String, connection: String, action: String, operation: String, source: String
  let status: Status
  let elapsed: Int?, age: Int?, time: Int?, affected: Int?

  init(_ row: Object, audit: Bool) {
    client = row.str("client")
    connection = row.str("connection")
    action = row.str("action")
    age = audit ? nil : row.strictInt("age")
    elapsed = row.strictInt("elapsedMs")
    time = audit ? row.strictInt("time") : nil
    affected = audit ? row.strictInt("affectedRows") : nil
    source = row.str("source")
    let transaction = audit ? action.hasPrefix("transaction_") : !row.str("transaction").isEmpty
    let name = transaction ? "transaction" : action
    let key = "activity.action." + name
    let title = L(key)
    operation = title == key ? action : title
    let ok = audit ? row.strictFlag("ok") : row.strictFlag("error").map { !$0 }
    if audit && row["status"] != nil {
      status = Status(rawValue: row.str("status")) ?? .unknown
    } else if !audit && row.strictFlag("outcomeUnknown") == true {
      status = .unknown
    } else if !audit && row.strictFlag("done") == false && ok != false {
      status = .running
    } else if transaction {
      switch audit ? String(action.dropFirst("transaction_".count)) : row.str("transaction") {
      case "committed": status = .committed
      case "rolled_back": status = .rolledBack
      case "not_started", "rejected": status = .rejected
      default: status = .unknown
      }
    } else if ok == false {
      status = .failed
    } else if ok == true && (audit || row.strictFlag("done") == true) {
      status = action.hasPrefix("preview_") ? .preview : .success
    } else {
      status = .unknown
    }
  }

  static func connectionNames(_ profiles: [Object]) -> [String: String] {
    var names = [String: String]()
    for profile in profiles where !profile.str("id").isEmpty {
      let name = MCPAccess.name(profile)
      if !name.isEmpty { names[profile.str("id")] = name }
    }
    let counts = names.values.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
    for (id, name) in names where counts[name, default: 0] > 1 {
      names[id] = "\(name) · \(id.prefix(8))"
    }
    names["quick"] = L("quick.title")
    names["workspace"] = L("activity.workspace")
    names["mcp"] = "MCP"
    return names
  }

  // 数据仅保留 30 天。跨日行显示月日及完整时分秒，悬停仍显示含年份的本地时间。
  private static let recorded: DateFormatter = {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = .autoupdatingCurrent
    format.dateFormat = "MM-dd HH:mm:ss"
    return format
  }()

  func text(_ column: Column, names: [String: String]) -> String {
    switch column {
    case .status: return status.title
    case .client: return client.isEmpty ? "—" : client
    case .source:
      switch source {
      case "http": return "HTTP"
      case "stdio": return "stdio"
      case "cli": return "CLI"
      case "local": return L("audit.local")
      default: return "—"
      }
    case .affected: return affected.map { String($0) } ?? "—"
    case .action: return operation
    case .connection: return names[connection] ?? connection
    case .duration:
      guard let elapsed, elapsed >= 0 else { return "—" }
      return elapsed == 0 ? "< 1 ms" : QueryReport.duration(Double(elapsed) * 1000)
    case .started:
      guard let age, age >= 0 else { return "—" }
      if age == 0 { return L("activity.now") }
      if age < 60 { return L("activity.seconds", ["s": String(age)]) }
      if age < 3600 { return L("activity.minutes", ["m": String(age / 60), "s": String(age % 60)]) }
      return L("activity.hours", ["h": String(age / 3600), "m": String(age / 60 % 60)])
    case .time:
      guard let time else { return "—" }
      let date = Date(timeIntervalSince1970: Double(time))
      let stamp = Self.recorded.string(from: date)
      return Calendar.current.isDateInToday(date) ? String(stamp.suffix(8)) : stamp
    }
  }

  func number(_ column: Column) -> Int? {
    switch column {
    case .time: return time
    case .started: return age.map { -max(0, $0) }
    case .duration: return elapsed
    case .affected: return affected
    default: return nil
    }
  }
}

private final class ActivityTable: NSTableView {
  var copyRows: (() -> Void)?
  @objc(copy:) func copySelection(_ sender: Any?) { copyRows?() }
}

final class MCPActivityList: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
  typealias Row = MCPActivityRow
  let root = Panel(.clear), search = NSSearchField(), message = label(L("ui.loading_2"))
  let filter: NSPopUpButton
  let paging: MCPAudit?
  private let statuses: [Row.Status]
  let table: NSTableView = ActivityTable()
  private lazy var scroll = scrollPane(table, horizontal: false)
  private let title: NSTextField
  private let copy = Button(icon: "doc.on.doc", tip: L("ui.copy")) {}
  private let audit: Bool
  private let columns: [Row.Column]
  private var rows = [Row](), visible = [Row](), names = [String: String]()
  private var order: Row.Column?, ascending = true
  private var emptyText = L("ui.loading_2")
  private var received = Date()

  init(audit: Bool, paged: Bool = false) {
    self.audit = audit
    paging = paged ? MCPAudit() : nil
    statuses = Row.Status.allCases.filter {
      (!audit || $0 != .running) && ((audit && paged) || $0 != .accepted)
    }
    filter = popup([L("history.allStates")] + statuses.map(\.title))
    if paged {
      columns = [.time, .status, .action, .connection, .source, .client, .duration, .affected]
    } else {
      columns = audit ? [.time, .status, .action, .connection] : [.status, .client, .action, .connection, .duration, .started]
    }
    title = label(L(audit ? "settings.audit" : "settings.tasks"), InterfaceType.body, .semibold)
    super.init()
    table.style = .plain
    table.usesAlternatingRowBackgroundColors = true
    table.allowsColumnReordering = false
    table.allowsColumnResizing = false
    table.allowsMultipleSelection = true
    table.columnAutoresizingStyle = .noColumnAutoresizing
    table.intercellSpacing = NSSize(width: 0, height: 1)
    table.rowHeight = 25
    table.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
    table.setAccessibilityLabel(title.stringValue)
    for field in columns {
      let column = NSTableColumn(identifier: .init(field.rawValue))
      column.headerCell = ColumnTitle(textCell: L(field.rawValue))
      column.title = L(field.rawValue)
      column.minWidth = 40
      column.isEditable = false
      if field == .duration { column.headerToolTip = L(audit ? "audit.durationHelp" : "activity.durationHelp") }
      if field == .affected { column.headerToolTip = L("audit.affectedHelp") }
      table.addTableColumn(column)
    }
    table.dataSource = self
    table.delegate = self
    scroll.borderType = .bezelBorder
    search.placeholderString = L(paged ? "audit.search" : audit ? "activity.auditSearch" : "activity.search")
    if let paging {
      title.toolTip = L("audit.help")
      paging.attach(to: root)
    }
    search.setAccessibilityLabel(title.stringValue + " · " + (search.placeholderString ?? ""))
    search.delegate = self
    filter.setAccessibilityLabel(title.stringValue + " · " + L("transfer.status"))
    filter.target = self
    filter.action = #selector(filterChanged)
    copy.setAccessibilityLabel(L("ui.copy") + " · " + title.stringValue)
    copy.isEnabled = false
    copy.block = { [weak self] in
      if let value = self?.selectionText() { clipboard(value) }
    }
    (table as? ActivityTable)?.copyRows = copy.block
    message.alignment = .center
    message.textColor = Design.muted
    root.add(title, search, filter, copy, scroll, message)
    root.onResize = { [weak self] in self?.layout() }
  }

  private func layout() {
    let w = root.bounds.width, h = root.bounds.height
    guard w > 400, h > 60 else { return }
    title.box(0, h - 31, 114, 23)
    copy.box(w - 28, h - 33, 28, 28)
    let width = ceil(filter.intrinsicContentSize.width) + 6
    filter.box(copy.frame.minX - width - 5, h - 34, width, 29)
    search.box(120, h - 33, filter.frame.minX - 128, 27)
    paging?.layout(w)
    let bottom: CGFloat = paging == nil ? 3 : 33
    scroll.box(0, bottom, w, h - 39 - bottom)
    message.box(8, scroll.frame.midY - 22, w - 16, 20)
    let available = floor(scroll.contentSize.width)
    let widths: [CGFloat]
    if paging != nil {
      let compact = available < 760
      table.tableColumns[5].isHidden = compact
      let client: CGFloat = compact ? 0 : 84
      let flexible = available - (110 + 102 + 64 + client + 76 + 58)
      let action = max(116, floor(flexible / 2))
      widths = [110, 102, action, flexible - action, 64, 84, 76, 58]
    } else {
      let rest = available - (audit ? 284 : 394)
      let action = floor(rest * (audit ? 0.48 : 0.49))
      widths = audit ? [166, 118, action, rest - action] : [106, 84, action, rest - action, 94, 110]
    }
    for (column, width) in zip(table.tableColumns, widths) { column.width = width }
  }

  func setNames(_ names: [String: String]) {
    guard self.names != names else { return }
    self.names = names
    paging?.setNames(names)
    reload()
  }

  private var term = ""
  private var selectedStatus: Row.Status? {
    let index = filter.indexOfSelectedItem - 1
    return statuses.indices.contains(index) ? statuses[index] : nil
  }

  func auditRequest() -> Object {
    paging?.request(search: term, status: selectedStatus, names: names) ?? ["op": "audit"]
  }

  func showLoading() {
    rows.removeAll()
    emptyText = L("ui.loading_2")
    message.textColor = Design.muted
    reload()
  }

  func receive(_ result: Result<Any, Error>) {
    do {
      let data: [Object]
      if let paging {
        guard let page = try paging.finish(result) else { return }
        data = page
      } else {
        guard let items = try result.get() as? [Object] else { throw PierError(L("ui.invalid_result")) }
        data = items
      }
      rows = data.map { Row($0, audit: audit) }
      received = Date()
      let filtered = paging != nil && (!term.isEmpty || selectedStatus != nil
        || paging?.connection.selectedItem?.representedObject != nil || paging?.period.indexOfSelectedItem != 0)
      emptyText = L(filtered ? "field.noMatch" : audit ? "settings.noAudit" : "settings.noTasks")
      message.textColor = Design.muted
    } catch {
      rows = []
      emptyText = error.localizedDescription
      message.textColor = .systemRed
    }
    reload()
  }

  func controlTextDidChange(_ notification: Notification) {
    guard (search.currentEditor() as? NSTextView)?.hasMarkedText() != true,
      !SQL.sameName(term, search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
    filterChanged()
  }
  @objc func filterChanged() {
    term = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    if let paging { paging.reset() } else { reload() }
  }

  private func reload() {
    let term = self.term, selectedStatus = self.selectedStatus
    visible = paging != nil ? rows : rows.filter { row in
      if let selectedStatus, row.status != selectedStatus { return false }
      return term.isEmpty || [row.action, row.operation, row.connection, row.client, names[row.connection] ?? ""]
        .contains { $0.localizedCaseInsensitiveContains(term) }
    }
    if let order {
      visible.sort { a, b in
        let x = a.number(order), y = b.number(order)
        if let x, let y { return ascending ? x < y : x > y }
        if x != nil || y != nil { return x != nil }
        let comparison = a.text(order, names: names).localizedStandardCompare(b.text(order, names: names))
        return comparison == (ascending ? .orderedAscending : .orderedDescending)
      }
    }
    table.deselectAll(nil)
    table.reloadData()
    layout()
    copy.isEnabled = false
    message.isHidden = !visible.isEmpty
    message.stringValue = rows.isEmpty ? emptyText : L("field.noMatch")
    message.toolTip = message.stringValue
  }

  func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
  func tableViewSelectionDidChange(_ notification: Notification) {
    copy.isEnabled = table.numberOfSelectedRows > 0
  }
  func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
    guard let field = Row.Column(rawValue: tableColumn.identifier.rawValue) else { return }
    ascending = order == field ? !ascending : field != .time && field != .started
    order = field
    for column in table.tableColumns {
      (column.headerCell as? ColumnTitle)?.sortMark = column === tableColumn ? (ascending ? "↑" : "↓") : nil
    }
    table.headerView?.needsDisplay = true
    reload()
  }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row index: Int) -> NSView? {
    guard visible.indices.contains(index), let column, let field = Row.Column(rawValue: column.identifier.rawValue)
    else { return nil }
    let row = visible[index]
    let cell = table.makeView(withIdentifier: column.identifier, owner: self) as? NSTableCellView ?? NSTableCellView()
    cell.identifier = column.identifier
    cell.box(0, 0, column.width, table.rowHeight)
    let value = cell.textField ?? label("")
    if cell.textField == nil {
      cell.add(value)
      cell.textField = value
      value.box(6, 3, column.width - 12, 19)
      value.autoresizingMask = [.width]
    }
    let text = row.text(field, names: names)
    value.stringValue = field == .status ? row.status.mark + " " + text : text
    value.textColor = field == .status ? row.status.color : field == .client ? Design.muted : .labelColor
    value.alignment = field == .duration || field == .affected ? .right : .left
    value.font = field == .client ? .monospacedSystemFont(ofSize: InterfaceType.caption, weight: .regular)
      : field == .duration || field == .time ? .monospacedDigitSystemFont(ofSize: InterfaceType.body, weight: .regular)
      : InterfaceType.actionFont
    switch field {
    case .connection: cell.toolTip = text == row.connection ? text : text + "\n" + row.connection
    case .action: cell.toolTip = text == row.action ? text : text + "\n" + row.action
    case .started, .time:
      let instant = row.time.map { Date(timeIntervalSince1970: Double($0)) }
        ?? row.age.map { received.addingTimeInterval(-Double($0)) }
      cell.toolTip = instant?.formatted(date: .abbreviated, time: .standard) ?? text
    case .duration: cell.toolTip = text + "\n" + L(audit ? "audit.durationHelp" : "activity.durationHelp")
    case .source: cell.toolTip = row.client.isEmpty ? text : text + " · " + row.client
    case .affected: cell.toolTip = text + "\n" + L("audit.affectedHelp")
    default: cell.toolTip = text
    }
    return cell
  }

  func selectionText() -> String? {
    let selected = table.selectedRowIndexes.filter(visible.indices.contains)
    guard !selected.isEmpty else { return nil }
    let values = selected.map { index in
      columns.map { FieldValue.text(visible[index].text($0, names: names)) }
    }
    return GridTransfer(names: columns.map { L($0.rawValue) }, rows: values).tsv(headers: true)
  }
}

final class MCPActivityPane: NSObject, NSSplitViewDelegate {
  typealias Sender = (Object, @escaping (Result<Any, Error>) -> Void) -> Void
  let tasks = MCPActivityList(audit: false), audit: MCPActivityList
  let split = NSSplitView()
  let automatic = NSButton(checkboxWithTitle: L("activity.auto"), target: nil, action: nil)
  private let send: Sender
  private let ready: (Bool) -> Void
  private var timer: Timer?
  private var pending = 0
  private var auditPending = false, auditChanged = false
  private var preparingRefresh = false
  private var idle: Bool { pending == 0 && !auditPending }

  init(in content: Panel, paged: Bool, send: @escaping Sender, ready: @escaping (Bool) -> Void) {
    self.send = send
    self.ready = ready
    audit = MCPActivityList(audit: true, paged: paged)
    super.init()
    audit.paging?.requestPage = { [weak self] in
      self?.audit.showLoading()
      self?.loadAudit(automatic: false)
    }
    automatic.state = .on
    automatic.font = InterfaceType.actionFont
    automatic.toolTip = L("activity.autoHelp")
    automatic.sizeToFit()
    let width = content.bounds.width, height = content.bounds.height - 27
    automatic.box(width - automatic.frame.width, height + 2, automatic.frame.width, 22)
    automatic.autoresizingMask = [.minXMargin, .minYMargin]
    split.isVertical = false
    split.dividerStyle = .thin
    split.box(0, 0, width, height)
    split.autoresizingMask = [.width, .height]
    let half = floor((height - split.dividerThickness) / 2)
    tasks.root.box(0, 0, width, half)
    audit.root.box(0, half + split.dividerThickness, width, height - half - split.dividerThickness)
    split.addArrangedSubview(tasks.root)
    split.addArrangedSubview(audit.root)
    split.delegate = self
    content.add(automatic, split)
    split.adjustSubviews()
    timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
      self?.refreshIfVisible()
    }
    timer?.tolerance = 0.5
  }

  deinit { timer?.invalidate() }

  // 切页后 AppKit 可能仍持有旧视图；让在途回调立即失效。
  func invalidate() {
    timer?.invalidate()
    timer = nil
    split.removeFromSuperview()
    automatic.removeFromSuperview()
  }

  // Fold timer ticks and filter edits into the manual refresh while waiting
  // for the service and the connection names used to search the first page.
  func prepareRefresh() { preparingRefresh = true }

  func setAvailable(_ available: Bool) {
    split.isHidden = !available
    automatic.isHidden = !available
    preparingRefresh = !available
  }

  func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                 ofSubviewAt dividerIndex: Int) -> CGFloat { 112 }
  func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                 ofSubviewAt dividerIndex: Int) -> CGFloat { splitView.bounds.height - (audit.paging == nil ? 112 : 142) }

  private var paused: Bool {
    automatic.state != .on || tasks.table.numberOfSelectedRows > 0 || audit.table.numberOfSelectedRows > 0
  }

  func refreshIfVisible() {
    guard let window = split.window, window.isVisible, window.occlusionState.contains(.visible),
      !split.isHiddenOrHasHiddenAncestor else { return }
    refresh(automatic: true)
  }

  // 输入变化时只保留最后一次筛选，不让旧查询覆盖新页，也不并发堆积读取请求。
  private func loadAudit(automatic: Bool) {
    guard timer != nil, !preparingRefresh else { return }
    if auditPending {
      auditChanged = true
      return
    }
    auditPending = true
    ready(false)
    send(audit.auditRequest()) { [weak self] result in
      guard let self, timer != nil else { return }
      auditPending = false
      if auditChanged {
        auditChanged = false
        loadAudit(automatic: false)
        return
      }
      if automatic && paused { audit.paging?.discard() } else { audit.receive(result) }
      if idle { ready(true) }
    }
  }

  func refresh(automatic: Bool = false) {
    guard timer != nil, idle, !preparingRefresh, !automatic || !paused else { return }
    ready(false)
    let requests = automatic ? ["activity"] : ["list", "activity"]
    pending = requests.count
    preparingRefresh = !automatic && audit.paging != nil
    if !preparingRefresh && audit.paging?.isFirst != false { loadAudit(automatic: automatic) }
    for op in requests {
      send(["op": op]) { [weak self] result in
        guard let self, timer != nil else { return }
        defer {
          pending -= 1
          if idle { ready(true) }
        }
        if automatic && paused { return }
        if op == "list" {
          if let profiles = try? result.get() as? [Object] {
            let names = MCPActivityRow.connectionNames(profiles)
            tasks.setNames(names)
            audit.setNames(names)
          }
          preparingRefresh = false
          audit.paging?.reset()
        } else {
          tasks.receive(result)
        }
      }
    }
  }
}
