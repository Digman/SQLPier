import AppKit

enum MCPLevel: String, CaseIterable {
  // 与服务端 McpScope 的权限顺序一致，菜单展示顺序单独定义。
  case off, schema, sample, read, write

  static let choices: [Self] = [.read, .write, .schema, .sample]
  var supportsOperations: Bool { self == .read || self == .write }
  var title: String {
    switch self {
    case .off: return L("access.off")
    case .schema: return L("access.schema")
    case .sample: return L("access.sample")
    case .read: return L("access.readOnly")
    case .write: return L("access.write")
    }
  }

  func status(locked: Bool, extraCount: Int) -> String {
    let access = supportsOperations && extraCount > 0 ? "\(title) +\(extraCount)" : title
    return locked && self != .off ? access + " · " + L("access.lockedOn") : access
  }

  var menuTitle: String {
    switch self {
    case .schema: return L("access.schemaMenu")
    case .sample: return L("access.sampleMenu")
    default: return title
    }
  }

  var help: String {
    switch self {
    case .schema: return L("access.schemaBody")
    case .sample: return L("access.sampleBody")
    case .read: return L("access.readHelp")
    case .write: return L("access.writeHelp")
    case .off: return L("access.revokeBody")
    }
  }

  static func current(_ p: Object) -> Self? {
    guard let scope = Self(rawValue: p.str("mcpScope")), p.strictFlag("mcp") == (scope != .off)
    else { return nil }
    return scope
  }

  static func allowsWrite(_ p: Object) -> Bool {
    p.str("id") != "demo" && p.strictFlag("readonly") == false
  }
}

/// 只提交已核对且需要改变的连接；回执和重新读取的列表都必须符合新版本。
struct MCPChange {
  let targets: [Object]
  let scope: MCPLevel
  var enable: Bool { scope != .off }
  let reducesOnly: Bool

  var reviewBody: String {
    var notes = [String]()
    if !reducesOnly { notes.append(scope == .write ? L("access.writeBody") : scope.help) }
    if enable && targets.contains(where: { $0.flag("mcp") }) {
      notes.append(L("access.interrupt"))
    }
    if targets.contains(where: { MCPOperations.current($0)?.isEmpty == false }) {
      notes.append(L("access.resetOperations"))
    }
    return notes.joined(separator: "\n")
  }

  static func hasValidRevisions(_ row: Object) -> Bool {
    ["revision", "viewRevision", "accessRevision"].allSatisfy {
      row.strictInt($0).map { (0..<Int.max).contains($0) } == true
    }
  }

  init?(_ selected: [Object], level: MCPLevel) {
    var ids = Set<String>()
    var changes = [Object]()
    let lower = MCPLevel.allCases.prefix { $0 != level }
    var reduces = level != .off
    for p in selected {
      let id = p.str("id")
      guard !id.isEmpty, ids.insert(id).inserted, let current = MCPLevel.current(p),
        Self.hasValidRevisions(p), level != .write || MCPLevel.allowsWrite(p) else { return nil }
      guard current != level else { continue }
      if lower.contains(current) { reduces = false }
      changes.append(p)
    }
    guard !changes.isEmpty else { return nil }
    targets = changes
    scope = level
    reducesOnly = reduces
  }

  var request: Object {
    let rows: [Object] = targets.map { p in
      ["id": p.str("id"), "revision": p.num("revision"), "viewRevision": p.num("viewRevision"),
       "accessRevision": p.num("accessRevision"), "expectedScope": p.str("mcpScope")]
    }
    var result: Object = ["op": "permissions", "scope": scope.rawValue, "targets": rows]
    if scope == .write { result["confirmWrite"] = true }
    return result
  }

  func verified(_ receipt: Any, _ fresh: [Object]) -> Bool {
    guard let changes = receipt as? [Object], changes.count == targets.count else { return false }
    let grouped = Dictionary(grouping: fresh, by: { $0.str("id") })
    return targets.enumerated().allSatisfy { i, p in
      let id = p.str("id")
      guard let rows = grouped[id], rows.count == 1, let now = rows.first,
        now.strictInt("revision") == p.num("revision"), now.strictInt("viewRevision") == p.num("viewRevision"),
        MCPOperations(value: now["mcpOperations"])?.isEmpty == true else { return false }
      return [changes[i], now].allSatisfy { row in
        row.str("id") == id && MCPLevel.current(row) == scope
          && row.strictInt("accessRevision") == p.num("accessRevision") + 1
      }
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
  let environment = NSButton()
  let allEnvironments = NSButton(checkboxWithTitle: L("access.allEnvironments"), target: nil, action: nil)
  let environmentOptions = environmentNames.map {
    NSButton(checkboxWithTitle: profileLabel($0), target: nil, action: nil)
  }
  private let environmentPicker = NSPopover()
  let level = popup(MCPLevel.choices.map(\.menuTitle))
  private var explicitChoice = false
  private var choice: MCPLevel? { level.selectedItem?.representedObject as? MCPLevel }
  let hint = NSTextField(wrappingLabelWithString: "")
  private let message = label("", 11, .medium), totals = label("", 11)
  private let empty = label("", 12)
  private static let stateFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
  private let stateWidth: CGFloat = {
    let field = NSTextField(labelWithString: "")
    field.font = MCPAccess.stateFont
    return MCPLevel.choices.reduce(CGFloat.zero) { width, level in
      field.stringValue = level.status(locked: true, extraCount: 3)
      return max(width, ceil(field.intrinsicContentSize.width) + 14)
    }
  }()
  lazy var select = NSButton(
    checkboxWithTitle: L("access.select"), target: self, action: #selector(toggleAll))
  lazy var operations = Button(L("access.operations"), "lock.shield") { [weak self] in self?.editOperations() }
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
    environment.bezelStyle = .rounded
    environment.font = filter.font
    environment.title = allEnvironments.title
    environment.alignment = .left
    environment.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
    environment.imagePosition = .imageTrailing
    environment.setAccessibilityLabel(L("access.environmentFilter"))
    environment.target = self
    environment.action = #selector(showEnvironments)
    allEnvironments.state = .on
    for button in [allEnvironments] + environmentOptions {
      button.target = self
      button.action = #selector(environmentChanged(_:))
    }
    level.setAccessibilityLabel(L("access.state"))
    level.autoenablesItems = false
    for (item, scope) in zip(level.itemArray, MCPLevel.choices) {
      item.representedObject = scope
      item.toolTip = scope.help
    }
    level.menu?.insertItem(.separator(), at: 2)
    level.target = self
    level.action = #selector(chooseLevel)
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
    for (i, title) in ["", L("access.name"), L("access.target"), L("access.state"), L("access.shareColumn"), L("access.writeColumn")].enumerated() {
      let col = NSTableColumn(identifier: .init(String(i)))
      col.headerCell = ColumnTitle(textCell: title)
      if i == 4 || i == 5 { col.headerCell.alignment = .center }
      col.title = title
      col.isEditable = false
      col.minWidth = 30
      list.addTableColumn(col)
    }
    list.dataSource = self
    list.delegate = self
    list.toggle = { [weak self] i in self?.toggle(i) }
    scroll.borderType = .bezelBorder
    operations.setAccessibilityLabel(L("access.operations"))
    operations.toolTip = L("access.operationsTip")
    root.add(hint, search, environment, filter, select, totals, scroll, empty, message, level, grant, revoke, operations)
    root.onResize = { [weak self] in self?.layout() }
    update()
  }

  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    guard w >= 400, h >= 270 else { return }
    hint.box(1, h - 42, w - 2, 34)
    let statusWidth = ceil(filter.intrinsicContentSize.width) + 8
    filter.box(w - statusWidth + 1, h - 71, statusWidth, 29)
    environment.box(filter.frame.minX - 182, h - 71, 176, 29)
    search.box(0, h - 70, environment.frame.minX - 7, 27)
    select.box(0, h - 98, 193, 23)
    totals.box(194, h - 97, w - 196, 21)
    scroll.box(0, 64, w, h - 167)
    let available = floor(scroll.contentSize.width)
    let left = floor(available * 0.22)
    let switchWidth: CGFloat = 94
    let targetWidth = available - 34 - left - stateWidth - 2 * switchWidth
    for (column, width) in zip(list.tableColumns, [34, left, targetWidth, stateWidth, switchWidth, switchWidth]) {
      column.width = width
    }
    empty.box(8, scroll.frame.midY - 20, w - 16, 24)
    operations.box(w - 150, 35, 150, 28)
    message.box(1, 37, w - 158, 23)
    message.lineBreakMode = .byTruncatingTail
    revoke.box(0, 2, 180, 31)
    level.box(w - 366, 2, 202, 30)
    grant.box(w - 158, 2, 158, 31)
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
    [name(p) + " · " + profileLabel(p.str("environment")), target(p), "ID   " + p.str("id")]
      .joined(separator: "\n")
  }
  static func state(_ p: Object, extraCount: Int) -> String {
    MCPLevel.current(p)?.status(locked: p.flag("locked"), extraCount: extraCount) ?? L("access.invalid")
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
    if key.rawValue == "4" || key.rawValue == "5" {
      let write = key.rawValue == "5"
      let allowed = !write || MCPLevel.allowsWrite(p)
      let control = cell.subviews.first as? NSSwitch ?? NSSwitch()
      if control.superview == nil { cell.addSubview(control) }
      control.target = self
      control.action = #selector(accessChanged(_:))
      control.identifier = key
      control.controlSize = .small
      control.box(floor((column.width - 34) / 2), 4, 34, 22)
      control.setAccessibilityLabel(Self.name(p) + " · " + L(write ? "access.writeColumn" : "access.shareColumn"))
      control.state = (write ? MCPLevel.current(p) == .write : p.flag("mcp")) ? .on : .off
      control.isEnabled = loaded && !busy && allowed
      if !write { control.toolTip = L("access.hint") }
      else if !allowed { control.toolTip = L("access.readOnlyProfile") }
      else { control.toolTip = L(control.state == .on ? "access.removeWrite" : "access.allowWrite") }
      return cell
    }
    cell.box(0, 0, column.width, list.rowHeight)
    let field = cell.textField ?? label("", 12)
    if field.superview == nil {
      cell.add(field)
      cell.textField = field
      field.box(6, 5, column.width - 10, 19)
      field.autoresizingMask = [.width]
    }
    cell.toolTip = Self.identity(p)
    let extra = MCPOperations.current(p)
    let labels = extra?.labels ?? []
    if !labels.isEmpty {
      cell.toolTip = ([cell.toolTip ?? ""] + labels).joined(separator: "\n")
    }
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
      field.stringValue = Self.state(p, extraCount: labels.count)
      field.setAccessibilityHelp(labels.isEmpty ? nil : labels.joined(separator: "\n"))
      field.font = Self.stateFont
      field.textColor =
        !p.flag("mcp") ? Design.muted : (MCPLevel.current(p) == .write || extra?.killQuery == true) ? .systemRed
        : p.flag("locked") ? .systemOrange : Design.positive
    }
    return cell
  }
  @objc private func checked(_ sender: NSButton) { toggle(list.row(for: sender)) }
  @objc private func accessChanged(_ sender: NSSwitch) {
    let row = list.row(for: sender)
    guard visible.indices.contains(row), let old = MCPLevel.current(visible[row]) else { return }
    let write = sender.identifier?.rawValue == "5"
    let enabled = write ? old == .write : old != .off
    // 保持最后核对过的状态；取消弹窗或回读失败不能显示已授权。
    sender.state = enabled ? .on : .off
    let target: MCPLevel = write ? (enabled ? .read : .write) : (enabled ? .off : .read)
    guard loaded, !busy, let change = MCPChange([visible[row]], level: target) else { return }
    review(change, token: generation)
  }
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
  func tableViewSelectionDidChange(_ notification: Notification) {
    let rows = selected
    if rows.count < 2 {
      explicitChoice = false
      let current = rows.first.flatMap(MCPLevel.current)
      level.selectItem(withTitle: (current == .off ? MCPLevel.read : current ?? .read).menuTitle)
    } else if !explicitChoice || (choice == .write && !rows.contains(where: MCPLevel.allowsWrite)) {
      // The first row's existing grant is not a choice for the whole batch.
      explicitChoice = false
      level.selectItem(withTitle: MCPLevel.read.menuTitle)
    }
    update()
  }
  @objc private func chooseLevel() {
    explicitChoice = true
    update()
  }
  @objc private func showEnvironments() {
    if environmentPicker.isShown {
      environmentPicker.performClose(nil)
      return
    }
    if environmentPicker.contentViewController == nil {
      let stack = NSStackView(views: [allEnvironments] + environmentOptions)
      stack.orientation = .vertical
      stack.alignment = .leading
      stack.spacing = 8
      stack.edgeInsets = .init(top: 12, left: 14, bottom: 12, right: 14)
      let width = stack.arrangedSubviews.map { $0.intrinsicContentSize.width }.max() ?? 0
      stack.setFrameSize(.init(width: ceil(width) + stack.edgeInsets.left + stack.edgeInsets.right,
                               height: stack.fittingSize.height))
      let controller = NSViewController()
      controller.view = stack
      environmentPicker.contentViewController = controller
      environmentPicker.behavior = .transient
    }
    environmentPicker.show(relativeTo: environment.bounds, of: environment, preferredEdge: .minY)
  }

  @objc private func environmentChanged(_ sender: NSButton) {
    if sender === allEnvironments {
      for option in environmentOptions { option.state = .off }
    }
    filterChanged()
  }

  private var appliedSearch = ""
  func controlTextDidChange(_ obj: Notification) {
    guard (search.currentEditor() as? NSTextView)?.hasMarkedText() != true,
      !SQL.sameName(appliedSearch, search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
    filterChanged()
  }
  @objc func filterChanged() {
    guard !busy else { return }
    list.deselectAll(nil)
    explicitChoice = false
    level.selectItem(at: 0)
    let environments = zip(environmentNames, environmentOptions).compactMap { name, option in
      option.state == .on ? name : nil
    }
    allEnvironments.state = environments.isEmpty ? .on : .off
    let title = environments.isEmpty ? allEnvironments.title : environments.map(profileLabel).joined(separator: " · ")
    environment.title = title
    if environments.count > 1 && environment.intrinsicContentSize.width > environment.frame.width {
      environment.title = L("access.environmentCount", ["n": String(environments.count)])
    }
    environment.toolTip = L("access.environmentFilter") + "\n" + title
    environment.setAccessibilityValue(title)
    let term = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    appliedSearch = term
    visible = records.filter { p in
      guard environments.isEmpty || environments.contains(p.str("environment")) else { return false }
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
    let shared = visible.lazy.filter { $0.flag("mcp") }
    totals.stringValue = loaded ? L("access.count", [
      "on": String(shared.count), "locked": String(shared.filter { $0.flag("locked") }.count),
      "all": String(records.count), "shown": String(visible.count),
    ]) : ""
    update()
  }
  var selected: [Object] {
    list.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
  }

  private var feedback = "", failed = false
  private func update() {
    let active = loaded && !busy
    for control in [list, search, environment, filter] as [NSControl] { control.isEnabled = active }
    if !active && environmentPicker.isShown { environmentPicker.performClose(nil) }
    select.isEnabled = active && !visible.isEmpty
    let rows = selected
    let extra = rows.count == 1 ? MCPOperations.current(rows[0]) : nil
    operations.isEnabled = active && extra != nil
    operations.selected = extra?.isEmpty == false
    if let extra, !extra.isEmpty {
      operations.toolTip = extra.labels.joined(separator: "\n")
    } else if rows.count == 1, MCPLevel.current(rows[0])?.supportsOperations == true, rows[0]["mcpOperations"] == nil {
      operations.toolTip = L("access.operationsUnavailable")
    } else {
      operations.toolTip = L("access.operationsTip")
    }
    operations.setAccessibilityHelp(operations.toolTip)
    level.isEnabled = active && !rows.isEmpty
    guard let target = choice else { return }
    var on = 0, writable = 0, changes = 0
    for row in rows {
      if row.flag("mcp") { on += 1 }
      if MCPLevel.allowsWrite(row) { writable += 1 }
      else if target == .write { continue }
      if MCPLevel.current(row) != target { changes += 1 }
    }
    level.item(withTitle: MCPLevel.write.menuTitle)?.isEnabled = writable > 0
    hint.stringValue = level.isEnabled ? target.help : L("access.hint")
    level.setAccessibilityHelp(target.help)
    select.state = rows.isEmpty ? .off : rows.count == visible.count ? .on : .mixed
    list.enumerateAvailableRowViews { view, index in
      if self.visible.indices.contains(index) {
        for col in [4, 5] {
          let control = (view.view(atColumn: col) as? NSView)?.subviews.first as? NSSwitch
          control?.isEnabled = active && (col == 4 || MCPLevel.allowsWrite(self.visible[index]))
        }
      }
      if let check = view.view(atColumn: 0) as? NSButton {
        check.state = self.list.isRowSelected(index) ? .on : .off
        check.isEnabled = active
      }
    }
    empty.isHidden = !visible.isEmpty
    empty.stringValue = loaded ? L("access.none") : L(busy ? "access.saving" : "access.wait")
    grant.title = L("access.enable", ["n": String(changes)])
    revoke.title = L("access.disable", ["n": String(on)])
    for button in [grant, revoke] { button.setAccessibilityLabel(button.title) }
    grant.isEnabled = active && changes > 0
    revoke.isEnabled = active && on > 0
    message.textColor = failed ? .systemRed : .secondaryLabelColor
    if busy {
      message.stringValue = L("access.saving")
    } else if !loaded || (rows.isEmpty && !feedback.isEmpty) {
      message.stringValue = feedback
    } else if !rows.isEmpty && writable == 0 {
      message.stringValue = L("access.readOnlyProfile")
    } else if target == .write && writable < rows.count {
      message.stringValue = L("access.skipWrite", [
        "count": String(writable), "skipped": String(rows.count - writable),
      ])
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
  private struct Pending {
    let reply: Result<Any, Error>
    let success: String
    let verified: (Any, [Object]) -> Bool
  }

  private func editOperations() {
    let rows = selected, token = generation
    guard operations.isEnabled, rows.count == 1, let old = MCPOperations.current(rows[0]),
      let next = MCPOperationDialog(rows[0], current: old).run(), token == generation, !busy,
      let request = next.request(rows[0]) else { return }
    submit(request, success: L("access.operationsSaved")) {
      next.verified(rows[0], $0, $1)
    }
  }

  enum HTTPChange {
    case confirmed(MCPHTTP)
    case keychainFailure
    case readback(Object?)
  }

  /// 开关只提交一次。回执不确定时交回完整状态，后台可能已被替换，不能只更新 HTTP 端点。
  func configureHTTP(_ endpoint: MCPHTTP, completion: @escaping (HTTPChange) -> Void) {
    guard !busy else { return }
    busy = true
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let request = Result { endpoint.change(token: endpoint.enabled ? nil : try MCPHTTP.keychain(create: true)) }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        guard let change = try? request.get() else {
          self.busy = false
          completion(.keychainFailure)
          return
        }
        self.sender(change) { [weak self] reply in
          guard let self else { return }
          if let live = MCPHTTP((try? reply.get()) as? Object),
            live.enabled != endpoint.enabled, live.running == live.enabled, live.revision != endpoint.revision
          {
            self.busy = false
            completion(.confirmed(live))
            return
          }
          self.sender(["op": "status"]) { [weak self] response in
            self?.busy = false
            completion(.readback((try? response.get()) as? Object))
          }
        }
      }
    }
  }

  private func submit(_ request: Object, success: String, verified: @escaping (Any, [Object]) -> Bool) {
    busy = true
    update()
    sender(request) { [weak self] reply in
      self?.readBack(Pending(reply: reply, success: success, verified: verified))
    }
  }

  private func readBack(_ write: Pending?) {
    let token = generation
    sender(["op": "list"]) { [weak self] response in
      guard let self, token == self.generation else { return }
      self.busy = false
      defer { self.onReady?() }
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
      if let write {
        switch write.reply {
        case .success(let receipt) where write.verified(receipt, rows):
          self.feedback = write.success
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
    }
  }

  func confirm(_ enable: Bool) {
    guard loaded, !busy, let target = enable ? choice : .off else { return }
    let rows = target == .write ? selected.filter(MCPLevel.allowsWrite) : selected
    guard let change = MCPChange(rows, level: target) else { return }
    review(change, token: generation)
  }

  private func review(_ change: MCPChange, token: Int) {
    let enable = change.enable
    let warning = change.scope == .write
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
    box.box(0, 0, 550, min(268, CGFloat(change.targets.count) * 94 + 44))
    text.frame = box.contentView.bounds
    text.autoresizingMask = [.width]
    text.string = change.targets.enumerated().map { i, p in
      let current = Self.state(p, extraCount: MCPOperations.current(p)?.labels.count ?? 0)
      return "\(i+1).  " + Self.identity(p) + "\n" + current + " → " + change.scope.title
    }.joined(separator: "\n\n")
    text.scrollRangeToVisible(NSRange(location: 0, length: 0))
    let title = change.reducesOnly ? "access.reduceTitle" : enable ? "access.grantTitle" : "access.revokeTitle"
    let action = change.reducesOnly ? "access.confirmReduce" : enable ? "access.confirmOn" : "access.confirmOff"
    let review = FormDialog(
      warning ? L("access.writeTitle") : L(title, ["n": String(change.targets.count)]),
      change.reviewBody, confirm: warning ? L("access.confirmWrite") : L(action),
      content: box, symbol: warning ? "exclamationmark.triangle.fill" : "lock.shield")
    if warning {
      review.apply.markDestructive()
      review.panel.defaultButtonCell = review.cancel.cell as? NSButtonCell
    }
    review.panel.initialFirstResponder = review.cancel
    let answer = review.run()
    guard answer, token == generation, !busy else { return }
    let success = L(enable ? "access.enabled" : "access.disabled", ["n": String(change.targets.count)])
    submit(change.request, success: success, verified: change.verified)
  }
}
