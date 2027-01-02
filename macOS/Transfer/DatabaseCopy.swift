import AppKit

func copyText(_ path: String) -> String {
  let key = "copy." + path
  return L(key)
}

extension Workspace {
  func openDatabaseCopy(database db: String? = nil, table: String? = nil) {
    guard let owner, owner.active === self, let current, !profile.lite,
      window?.attachedSheet == nil, owner.permits("menu.databaseCopy") else { return }
    var send: CatalogReader.Sender = RPC.catalog
    #if SQLPIER_UI_TESTS
      send = catalogSender ?? send
    #endif
    let tool = DatabaseCopy(self, database: db ?? database, table: table, send: send)
    tool.show(owner, tab: current)
  }
}

/// The source workspace owns the tool. The destination is always an explicit
/// live binding, even for a second connection to the same host.
final class DatabaseCopy: NSObject, NSSearchFieldDelegate, NSComboBoxDelegate {
  weak var source: Workspace?
  let profile: Object
  let initialDB: String
  let initialTable: String?
  var targets = [Object]()
  var mappings = [CopyMapping]()
  var shown = [CopyMapping]()
  var active: CopyMapping?
  // nil 表示没有完整目录；空数组表示已确认该库没有基表。
  private(set) var names: [String]?
  var visible = [String]()
  // 仅复用本窗口最近一份完整目录；手动刷新与复制预览仍读服务端。
  private var previousDirectory: (mapping: CopyMapping, names: [String])?
  var reader: CatalogReader?
  var catalog: CopyCatalog?
  private var resumeCatalog = false
  var job: DatabaseCopyJob?
  var reviewedTarget: Object?
  var refreshing = false
  var detailRow: Int?
  var problem = ""
  private var finishCopy: ((DatabaseCopyJob?) -> Void)?
  let send: CatalogReader.Sender

  let panel = TransferPanel(contentRect: NSRect(x: 0, y: 0, width: 940, height: 600),
    styleMask: [.titled, .resizable, .miniaturizable], backing: .buffered, defer: false)
  let root = Panel(Design.canvas), header = Panel(Design.surface), footer = Panel(Design.chrome)
  let selection = Panel(Design.canvas), review = Panel(Design.canvas)
  let originLabel = label(L("copy.source"), 11, .medium)
  let targetLabel = label(L("copy.target"), 11, .medium)
  let origin = label("", 13, .semibold)
  let destinationName = label("", 13, .semibold)
  let direction = NSImageView()
  let sharedLabel = label(L("copy.sharedConnection"), InterfaceType.caption, .medium)
  let sharedName = label("", InterfaceType.body, .medium)
  let destination = popup([])
  lazy var reload = Button("", "arrow.clockwise", tip: L("copy.refresh")) { [weak self] in
    guard let self else { return }
    refreshTargets()
    if reader == nil && mappings.isEmpty { loadDatabases() }
  }
  let dbSearch = NSSearchField(), tableSearch = NSSearchField()
  let dbTable = CopyList(), tables = CopyList(), results = NSTableView()
  var previousResultWidth: CGFloat = 0
  var showingCounts = false
  lazy var dbBox = scrollPane(dbTable, horizontal: false)
  lazy var tableBox = scrollPane(tables, horizontal: false)
  lazy var resultBox = scrollPane(results)
  let mappingLabel = label(L("copy.destination"), 12, .medium)
  let database = NSComboBox()
  let modeLabel = label(L("copy.mode"), 11, .medium)
  let existingLabel = label(L("copy.existing"), 11, .medium)
  let conflictLabel = label(L("copy.conflict"), 11, .medium)
  let mode = popup(CopyMode.allCases.map { copyText("mode." + $0.rawValue) })
  let existing = popup(CopyExisting.allCases.map { copyText("existing." + $0.rawValue) })
  let conflict = popup(CopyConflict.allCases.map { copyText("conflict." + $0.rawValue) })
  let create = NSButton(checkboxWithTitle: L("copy.createDatabase"), target: nil, action: nil)
  let note = label("", 11)
  let tableHint = label("", 12)
  let dbHint = label("", 12)
  lazy var actions = ["copy.all", "copy.none", "copy.invert"].enumerated().map { index, title in
    Button(L(title)) { [weak self] in self?.bulk(index) }
  }
  lazy var allDatabases = Button(L("copy.all")) { [weak self] in self?.checkDatabases(true) }
  lazy var noDatabases = Button(L("copy.none")) { [weak self] in self?.checkDatabases(false) }
  lazy var retry = Button("", "arrow.clockwise", tip: L("copy.refreshTables")) { [weak self] in self?.loadTables() }
  let sql = SQLPreview()
  let reviewLabel = label("", 12, .medium)
  let planActions = label("", InterfaceType.body, .medium)
  let previewGrip = PreviewGrip()
  var previewHeight: CGFloat?
  let detailTitle = label("", InterfaceType.body, .semibold)
  let detailPath = label("")
  let reportText = NSTextField(wrappingLabelWithString: "")
  let emptyIcon = NSImageView()
  let emptyMessage = NSTextField(wrappingLabelWithString: "")
  lazy var sqlBox = scrollPane(sql, horizontal: false)
  let summary = label("", 13, .semibold), detail = label("", 11)
  let progress = NSProgressIndicator()
  lazy var primary = Button(L("copy.preview")) { [weak self] in self?.submit() }
  lazy var back = NSButton(title: L("copy.back"), target: self, action: #selector(edit))
  lazy var cancel = NSButton(title: L("ui.close"), target: self, action: #selector(close))

  init(_ ws: Workspace, database: String, table: String?, send: @escaping CatalogReader.Sender = RPC.catalog) {
    source = ws
    profile = ws.profile
    initialDB = database
    initialTable = table
    self.send = send
    super.init()
    configure()
  }

  func show(_ owner: MainWindow, tab: QueryPane) {
    panel.present(in: owner, for: tab, retaining: self, cancel: { [weak self] in self?.close() },
      finished: { [weak self] _ in self?.release() })
    refreshTargets()
    loadDatabases()
  }

  private func release() {
    reader?.cancel()
    catalog?.close()
    job?.close()
    finishCopy?(nil)
    finishCopy = nil
  }

  var options: CopyOptions {
    CopyOptions(mode: CopyMode.allCases[max(0, mode.indexOfSelectedItem)],
      existing: CopyExisting.allCases[max(0, existing.indexOfSelectedItem)],
      conflict: CopyConflict.allCases[max(0, conflict.indexOfSelectedItem)],
      create: create.state == .on)
  }

  var target: Object? {
    let i = destination.indexOfSelectedItem
    return targets.indices.contains(i) ? targets[i] : nil
  }

  var workspaces: [Workspace] {
    let windows = (NSApp.delegate as? App)?.windows ?? []
    let candidates = windows.flatMap(\.workspaces)
    if let owner = source?.owner, !windows.contains(where: { $0 === owner }) {
      return candidates + owner.workspaces
    }
    return candidates
  }

  func caption(_ p: Object, listing: Bool = false) -> String {
    func address(_ item: Object) -> String {
      "\(item.str("name"))   ·   \(item.str("user"))@\(item.str("host")):\(item.num("port"))"
    }
    let name = address(p)
    let ambiguous = ([profile] + targets).contains {
      $0.executionID != p.executionID && address($0) == name
    }
    guard listing || ambiguous else { return name }
    let number = targets.firstIndex { $0.executionID == p.executionID }.map { "\($0 + 1).  " } ?? ""
    guard ambiguous else { return number + name }
    let ssh = p.str("ssh")
    let route = [profileLabel(p.str("environment")), ssh.isEmpty ? "" : "SSH " + ssh, name]
    return number + route.filter { !$0.isEmpty }.joined(separator: " · ")
  }

  func refreshTargets() {
    let prior = target?.executionID
    var ids = Set<String>()
    targets = workspaces.map(\.profile).filter {
      !$0.lite && !$0.flag("readonly") && ids.insert($0.executionID).inserted
    }
    destination.removeAllItems()
    for p in targets {
      destination.menu?.addItem(withTitle: caption(p, listing: true), action: nil, keyEquivalent: "")
    }
    let index = targets.firstIndex { $0.executionID == prior }
      ?? targets.firstIndex { $0.executionID != profile.executionID } ?? 0
    if targets.isEmpty { destination.addItem(withTitle: L("copy.openTarget")) }
    destination.selectItem(at: index)
    selectTarget()
  }

  @objc func selectTarget() {
    destination.toolTip = target.map { caption($0) }
    let value = database.stringValue
    database.removeAllItems()
    if let target, let ws = workspaces.first(where: { $0.profile.executionID == target.executionID }) {
      database.addItems(withObjectValues: ws.databaseNames.isEmpty ? DatabaseScope.names(target) : ws.databaseNames)
    }
    database.stringValue = value
    changed()
  }

  func loadDatabases() {
    guard let ws = source else { return }
    let scope = DatabaseScope.names(profile)
    if !scope.isEmpty || ws.databaseNamesComplete {
      install(scope.isEmpty ? ws.databaseNames : scope)
      return
    }
    let current = CatalogReader(profile: profile, database: "", sql: "SHOW DATABASES", send: send)
    reader = current
    var list = [String]()
    current.start { [weak self, weak current] rows, done, error in
      guard let self, let current, reader === current else { return }
      list.append(contentsOf: rows.compactMap { $0.first as? String })
      guard done || error != nil else { return }
      reader = nil
      if let error { problem = error.localizedDescription; update(); return }
      guard current.finalCount == list.count else { problem = L("schema.incomplete"); update(); return }
      install(list)
    }
    update()
  }

  func install(_ list: [String]) {
    let system = ["information_schema", "performance_schema", "sys", "mysql"]
    mappings = list.filter { !system.contains($0.lowercased()) }.map(CopyMapping.init)
    let selected = mappings.first { SQL.sameName($0.source, initialDB) }
    if let table = initialTable { selected?.set(table, true) } else { selected?.selectAll(true) }
    filterDatabases(preferred: selected)
  }

  func loadTables(switchingFrom previous: CopyMapping? = nil) {
    let cached = previousDirectory.flatMap { $0.mapping === active ? $0.names : nil }
    if let previous, let names {
      previousDirectory = (previous, names)
    } else if cached != nil {
      previousDirectory = nil
    }
    catalog?.close()
    catalog = nil
    problem = ""
    names = cached
    guard cached == nil, let mapping = active else { filterTables(); return }
    let next = CopyCatalog(source: profile, database: mapping.source, send: send)
    catalog = next
    next.completion = { [weak self, weak next] result in
      guard let self, let next, catalog === next, active === mapping else { return }
      catalog = nil
      switch result {
      case .success(let list):
        names = list
        if mapping.reconcile(list) { problem = L("copy.changed") }
      case .failure(let error):
        problem = error.localizedDescription
      }
      filterTables(refreshDatabases: true)
    }
    filterTables()
    next.start()
  }

  private func bound(_ target: Object) -> Bool {
    guard let ws = source, ws.profile.executionID == profile.executionID,
      ws.profile.num("revision") == profile.num("revision"),
      panel.source?.workspace === ws, panel.host === ws.owner else { return false }
    return workspaces.contains {
      $0.profile.executionID == target.executionID && $0.profile.num("revision") == target.num("revision")
        && !$0.profile.flag("readonly")
    }
  }

  @objc func submit() {
    guard primary.isEnabled, panel.presented else { return }
    if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() { return }
    guard panel.makeFirstResponder(nil) else { return }
    if let job {
      if job.phase == .cleanupPending { job.retryCleanup(); return }
      if job.phase == .missing { job.checkReceipt(); return }
      guard job.canStart, let reviewedTarget, bound(reviewedTarget) else {
        problem = L("copy.changed"); update(); return
      }
      let destructive = job.status.flag("destructive")
      if destructive {
        let names = job.items.filter { $0.str("action") == "rebuild" }
          .map { SQL.qualified($0.str("to"), $0.str("table")) }
        guard CompactAlert(L("copy.confirmDrop"), caption(reviewedTarget) + "\n" + names.joined(separator: "\n"),
          confirm: L("copy.rebuildNow"), destructive: true).run() else { return }
      }
      guard self.job === job, job.canStart, bound(reviewedTarget), panel.presented else {
        problem = L("copy.changed"); update(); return
      }
      let tables = Set(job.items.compactMap { item -> Data? in
        guard ["create", "rebuild"].contains(item.str("action")) else { return nil }
        return Data(SQL.qualified(item.str("to"), item.str("table")).utf8)
      })
      let release = tables.isEmpty ? nil : SchemaStore.shared.beginCopy(to: reviewedTarget, tables: tables)
      finishCopy = { receipt in
        release?(receipt != nil && receipt?.phase != .unknown)
        guard let receipt else { return }
        Self.publish(receipt.items, to: reviewedTarget)
      }
      job.start(rebuild: destructive)
      return
    }
    guard let target, bound(target) else { problem = L("copy.changed"); update(); return }
    do {
      if let active { active.target = database.stringValue }
      let spec = try options.spec(source: profile, target: target, mappings: mappings)
      if let catalog {
        resumeCatalog = true
        self.catalog = nil
        catalog.close()
      }
      problem = ""
      reviewedTarget = target
      let task = DatabaseCopyJob(send: send)
      job = task
      task.onChange = { [weak self] in self?.taskChanged() }
      task.preview(spec)
    } catch { problem = error.localizedDescription; update() }
  }

  @objc func edit() {
    guard let job, !job.busy, !job.needsReview else { return }
    job.close()
    self.job = nil
    reviewedTarget = nil
    problem = ""
    clearDetail()
    previewHeight = nil
    results.reloadData()
    if resumeCatalog { resumeCatalog = false; loadTables() }
    update()
    panel.makeFirstResponder(tableSearch)
  }

  @objc func close() {
    if let job, job.busy { job.stop(); return }
    if let job, job.phase == .cleanupPending {
      guard alert(L("copy.phase.cleanupPending"), job.error, confirm: L("ui.close")) else { return }
    } else if job?.phase == .missing || job?.phase == .unknown {
      guard alert(L("copy.unknown"), L("copy.checkTarget"), confirm: L("ui.close")) else { return }
    }
    panel.finishTool()
  }

  func taskChanged() {
    guard let job else { return }
    if !job.busy || job.status.isEmpty { updatePlan(job) }
    if job.busy || job.items.isEmpty { clearDetail() }
    update()
    results.reloadData()
    if !job.busy, job.phase == .failed, job.items.indices.contains(job.status.num("current")) {
      let index = job.status.num("current")
      results.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
      results.scrollRowToVisible(index)
    }
    if !job.busy, !job.items.isEmpty, results.selectedRow < 0 {
      results.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    }
    if !job.busy { showDetail() }
    if !job.busy, job.phase != .missing, let finish = finishCopy {
      finishCopy = nil
      finish(job)
    }
  }

  /// A cancelled copy can have committed some batches. Only the per-table
  /// reports establish which tables, row counts or database names changed.
  static func publish(_ items: [Object], to target: Object) {
    let workspaces = SchemaStore.shared.matching(target)
    guard !workspaces.isEmpty else { return }
    var changes = [(write: GridWrite, replacing: Bool, dropped: Bool)]()
    var databases = Set<Data>(), createdDatabase = false
    for item in items {
      guard let report = item["report"] as? Object else { continue }
      let shape = TableShape(database: item.str("to"), table: item.str("table"), lite: false, view: false)
      let dropped = report.flag("dropped"), ddl = report.flag("created") || dropped
      if report.flag("databaseCreated") { createdDatabase = true }
      if ddl { databases.insert(Data(shape.database.utf8)) }
      let count = report.num("inserted") > 0
      guard ddl || count || report.num("updated") > 0 else { continue }
      changes.append((GridWrite(shape: shape, changesCount: count || ddl), ddl, dropped))
    }
    for ws in workspaces {
      var catalog = [Data: Node]()
      if changes.count > 1 {
        for node in ws.nodes.first?.children ?? [] { catalog[Data(node.title.utf8)] = node }
      }
      for change in changes {
        if change.dropped, SQL.sameName(ws.database, change.write.shape.database) {
          ws.columnOptions.invalidate(change.write.shape.table)
        }
        ws.tableWritten(change.write, replacing: change.replacing, catalog: changes.count > 1 ? catalog : nil)
      }
      if createdDatabase { ws.databaseCreatedDuringCopy() }
      if databases.contains(Data(ws.database.utf8)) { ws.reloadTableDirectory() }
    }
  }
}
