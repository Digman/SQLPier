import AppKit

/// Scope controls the browser only. A literal database name saved by an older
/// version must never be split on a semicolon at load time.
enum DatabaseScope {
  static func names(_ profile: Object) -> [String] {
    if profile.lite { return ["main"] }
    if let list = profile["databases"] as? [String], !list.isEmpty { return list }
    let first = profile.str("database")
    return first.isEmpty ? [] : [first]
  }

  static func input(_ names: [String]) -> String {
    names.map { name in
      if name.contains(";") || name.contains("`")
        || name.trimmingCharacters(in: .whitespacesAndNewlines) != name
      {
        return SQL.ident(name)
      }
      return name
    }.joined(separator: "; ")
  }

  static func parse(_ raw: String) -> [String]? {
    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
    var current = ""
    var result = [String]()
    var seen = Set<Data>()
    var quoted = false
    var ended = false
    var cursor = raw.startIndex
    func finish() {
      let token = ended ? current : current.trimmingCharacters(in: .whitespacesAndNewlines)
      if !token.isEmpty && seen.insert(Data(token.utf8)).inserted { result.append(token) }
      current = ""
      ended = false
    }
    while cursor < raw.endIndex {
      let c = raw[cursor]
      cursor = raw.index(after: cursor)
      if c == "\0" { return nil }
      if quoted {
        if c != "`" {
          current.append(c)
        } else if cursor < raw.endIndex && raw[cursor] == "`" {
          current.append(c)
          cursor = raw.index(after: cursor)
        } else {
          guard !current.isEmpty else { return nil }
          quoted = false
          ended = true
        }
      } else if c == ";" {
        finish()
      } else if ended {
        if !c.isWhitespace { return nil }
      } else if c == "`" {
        guard current.allSatisfy(\.isWhitespace) else { return nil }
        current = ""
        quoted = true
      } else {
        current.append(c)
      }
    }
    guard !quoted else { return nil }
    finish()
    return result.isEmpty ? nil : result
  }

  static func accepts(_ name: String, for profile: Object) -> Bool {
    let scope = names(profile)
    return name.isEmpty || scope.isEmpty || scope.contains { $0.utf8.elementsEqual(name.utf8) }
  }
}

/// Streams one read as soon as the first chunk is available. Releases completed
/// jobs regardless of whether the original window still exists. A pre-0.3
/// daemon may return a private lease instead. That lease is closed explicitly.
final class CatalogReader {
  typealias Delivery = (Cells, Bool, Error?) -> Void
  typealias Sender = (Object, @escaping (Result<Any, Error>) -> Void) -> Void
  private let send: Sender
  private(set) var headers: [String] = []
  private(set) var hasCellTypes = true
  private(set) var inlineLimit = Int.max
  private(set) var tableCache: TableCellCache?
  private var hasDeferred = false
  private let projection: TableFieldProjection?
  // 即使取消了数据交付，借用方仍须知道原租约已失效。
  private(set) var lostLease = false
  private let typed: Bool, lite: Bool
  private(set) var finalCount: Int?
  private let id: String, session: String
  private let borrowedLease: String?
  private var token = "", lease = "", cursor = 0, idle = 0
  private var delivery: Delivery?
  private var cancelled = false, sentStop = false, releasing = false, finished = false
  var wasCancelled: Bool { cancelled }
  private let request: Object
  var onFinish: ((Error?) -> Void)?
  private var watchdog: Timer?
  private var cleanupFailure: Error?
  private let cleanupTimeout: TimeInterval

  init(
    profile: Object, database: String, sql: String, cleanupTimeout: TimeInterval = 8,
    borrowing: (session: String, lease: String)? = nil, typed: Bool = false,
    table: TablePreviewRequest? = nil, send: @escaping Sender = RPC.catalog
  ) {
    self.projection = table?.projection
    self.cleanupTimeout = cleanupTimeout
    self.typed = typed
    lite = profile.lite
    self.send = send
    id = profile.executionID
    // A borrowed session owns the user's transaction. Release just the
    // metadata result, never close the caller's connection on any path.
    session = borrowing?.session ?? UUID().uuidString
    borrowedLease = borrowing?.lease
    var frame: Object = [
      "op": "start", "id": id, "revision": profile.num("revision"), "session": session,
      "database": database, "sql": sql, "confirmed": false, "transient": borrowing == nil,
      "lease": borrowing?.lease ?? "",
    ]
    if typed { frame["tableCells"] = true }
    if let table, table.projection != nil { frame["tableFields"] = table.fullSQL }
    request = frame
  }

  func start(_ deliver: @escaping Delivery) {
    delivery = deliver
    if borrowedLease?.isEmpty == true {
      complete([], PierError(L("row.stale")))
      return
    }
    send(request) { result in
      do {
        guard let job = try result.get() as? Object, !job.str("job").isEmpty else {
          throw PierError(L("ui.invalid_result"))
        }
        self.token = job.str("job")
        self.lease = job.str("lease")
        if let expected = self.borrowedLease, expected != self.lease {
          self.lostLease = true
          self.cleanupFailure = PierError(L("row.stale"))
          self.stopIfNeeded()
        }
        if self.cancelled {
          // A late start can reveal a lease after the UI deadline. The original
          // observers have been detached; bound this cleanup independently.
          if self.finished { self.finished = false }
          self.stopIfNeeded()
        }
        self.read()
      } catch {
        self.lostLease = self.borrowedLease != nil && (error as? PierError)?.invalidLease == true
        // 取消期间丢失 start 回执，无法用任务号确认借用会话已经空闲。
        if self.cancelled && (error as? PierError)?.serverReply != true {
          self.finish([], error: error, cleanup: PierError(L("catalog.unconfirmed")))
        } else {
          self.complete([], error)
        }
      }
    }
  }

  func cancel() {
    cancelled = true
    delivery = nil
    stopIfNeeded()
  }

  private func boundCleanup() {
    guard watchdog == nil else { return }
    watchdog = schedule(cleanupTimeout) {
      let timeout = PierError(L("catalog.unconfirmed"))
      self.finish([], error: timeout, cleanup: timeout)
    }
  }

  private func stopIfNeeded() {
    guard !finished, !releasing else { return }
    boundCleanup()
    guard !sentStop, !token.isEmpty else { return }
    sentStop = true
    send(["op": "cancel", "job": token]) { _ in }
  }

  private func finish(_ rows: Cells, error: Error?, cleanup: Error?) {
    guard !finished else { return }
    finished = true
    watchdog?.invalidate()
    watchdog = nil
    let observer = onFinish
    let callback = delivery
    onFinish = nil
    delivery = nil
    observer?(cleanup)
    if !cancelled { callback?(rows, true, error ?? cleanup) }
  }

  private var endRequest: Object {
    (borrowedLease != nil || lease.isEmpty)
      ? ["op": "release", "job": token]
      : ["op": "close", "id": id, "session": session, "lease": lease]
  }

  private func complete(_ rows: Cells, _ error: Error?) {
    guard !finished, !releasing else { return }
    guard !token.isEmpty else {
      finish(rows, error: error, cleanup: nil)
      return
    }
    releasing = true
    // 终态交付时快照可接管结果；普通页和失败路径仍先等待原清理回执。
    if hasDeferred, !cancelled, error == nil, cleanupFailure == nil {
      tableCache = TableCellCache(job: token, send: send)
      finish(rows, error: nil, cleanup: nil)
      tableCache = nil
      return
    }
    boundCleanup()
    send(endRequest) { result in
      switch result {
      case .success: self.finish(rows, error: error, cleanup: nil)
      case .failure(let failure): self.finish(rows, error: error, cleanup: failure)
      }
    }
  }

  @discardableResult private func schedule(_ delay: TimeInterval, _ action: @escaping () -> Void)
    -> Timer
  {
    let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { _ in
      action()
    }
    RunLoop.main.add(timer, forMode: .common)
    RunLoop.main.add(timer, forMode: .modalPanel)
    return timer
  }

  private func read() {
    guard !finished else { return }
    let page = cursor
    let size = page == 0 || sentStop ? 1 : 12
    var frame: Object = ["op": "page", "job": token, "page": page]
    if page == 0 && !sentStop {
      frame["waitMs"] = 350
      frame["observed"] = 0
    }
    // The batched catalog window has no per-cell type tags. Read editable
    // pages individually so BLOBs and SQLite numbers retain their identity.
    // 只有带类型的单页携带会话失效标志，借用读取也必须检查终态。
    if typed || borrowedLease != nil { frame["typed"] = true } else { frame["take"] = size }
    send(frame) { result in
      guard !self.finished else {
        // A delayed page can prove the job has ended after cancellation timed out.
        if !self.releasing, let response = try? result.get() as? Object, response.flag("done") {
          self.releasing = true
          self.send(self.endRequest) { _ in }
        }
        return
      }
      do {
        guard let response = try result.get() as? Object, response["done"] is Bool else {
          throw PierError(L("ui.invalid_result"))
        }
        let done = response.flag("done")
        if done && self.borrowedLease != nil && response.flag("sessionLost") {
          self.lostLease = true
          self.complete([], PierError(L("perf.transaction")))
          return
        }
        if self.sentStop {
          if done {
            self.complete([], self.cleanupFailure)
          } else {
            self.schedule(0.2) { self.read() }
          }
          return
        }
        if self.headers.isEmpty, !response.columns.isEmpty {
          self.headers = self.projection?.names ?? response.columns
        }
        var rows = response.rows
        if self.typed, !response.columns.isEmpty, response["inlineLimit"] != nil || self.inlineLimit != .max {
          guard let limit = response.strictInt("inlineLimit"), (1...(128 << 10)).contains(limit),
            self.inlineLimit == .max || self.inlineLimit == limit
          else { throw PierError(L("ui.invalid_result")) }
          self.inlineLimit = limit
        }
        if self.typed, !rows.isEmpty || response["deferredCells"] != nil {
          let decoded = TypedRows(response, lite: self.lite)
          guard decoded.validWidth else { throw PierError(L("ui.invalid_result")) }
          if !decoded.reliable { self.hasCellTypes = false }
          if response["deferredCells"] != nil || self.projection != nil {
            guard self.inlineLimit != .max, response.strictInt("page") == page,
              page < response.num("pages"), self.borrowedLease != nil || self.lease.isEmpty
            else { throw PierError(L("ui.invalid_result")) }
          }
          rows = response["deferredCells"] == nil ? decoded.rows : decoded.rows(fromPage: page)
          if let projection = self.projection, response.columns.count != projection.names.count {
            rows = try projection.decode(rows, headers: response.columns, page: page)
          } else if !self.headers.elementsEqual(response.columns, by: SQL.sameName) {
            throw PierError(L("ui.invalid_result"))
          }
          if rows.containsDeferred { self.hasDeferred = true }
        }
        let total = response.num("pages")
        let next = (response["nextPage"] as? Int) ?? (page < total ? page + 1 : page)
        guard next >= page && (page >= total || (next > page && next <= total)) else {
          throw PierError(L("ui.invalid_result"))
        }
        self.cursor = next
        if done && (self.cancelled || next >= total) {
          self.finalCount = response["count"] as? Int
          let message = response.str("error")
          let error =
            !message.isEmpty
            ? PierError(displayError(message))
            : response.flag("truncated") ? PierError(L("catalog.partial")) : nil
          self.complete(rows, error)
          return
        }
        if next > page { self.delivery?(rows, false, nil) }
        self.idle = next > page ? 0 : min(self.idle + 1, 10)
        let delay = next < total ? 0 : 0.035 * Double(1 + self.idle)
        self.schedule(delay) { self.read() }
      } catch let error as PierError where error.serviceOffline {
        // There is no job left to cancel. A transport timeout is ambiguous
        // and still takes the bounded cleanup path below.
        self.finish([], error: error, cleanup: error)
      } catch {
        // Poll the same job for shutdown. Never submit the SQL a second time.
        if self.cleanupFailure == nil { self.cleanupFailure = error }
        self.stopIfNeeded()
        self.schedule(0.2) { self.read() }
      }
    }
  }
}

/// 表名由目录提供。列候选只存一份，保留已读列的表归属，不把旧列名复制到每个编辑器。
struct CatalogColumns {
  private var tables = [(name: Data, columns: [String])]()
  private var merged: [String]?
  var prefetched = [String]() { didSet { merged = nil } }

  var names: [String] {
    mutating get {
      if let merged { return merged }
      var seen = Set<Data>()
      var result = prefetched.filter { seen.insert(Data($0.utf8)).inserted }
      for table in tables {
        for name in table.columns where seen.insert(Data(name.utf8)).inserted { result.append(name) }
      }
      merged = result
      return result
    }
  }

  mutating func replace(_ columns: [String], for table: String) {
    let key = Data(table.utf8)
    if let i = tables.firstIndex(where: { $0.name == key }) {
      guard !tables[i].columns.elementsEqual(columns, by: SQL.sameName) else { return }
      remove(at: i)
    }
    tables.append((key, columns))
    merged = nil
  }

  mutating func rename(_ table: String, to name: String) {
    let key = Data(table.utf8), target = Data(name.utf8)
    if let i = tables.firstIndex(where: { $0.name == target }) { remove(at: i) }
    if let i = tables.firstIndex(where: { $0.name == key }) { tables[i].name = target }
  }

  mutating func invalidate(_ table: String) {
    // 小库预取只返回 DISTINCT 列名。没有该表的旧定义时无法判断归属，
    // 仅舍弃这批通用候选，保留其他已读表的列，且不重新扫描全库。
    let key = Data(table.utf8)
    guard let index = tables.firstIndex(where: { $0.name == key }) else { prefetched = []; return }
    remove(at: index)
  }

  private mutating func remove(at index: Int) {
    let old = tables.remove(at: index)
    merged = nil
    guard !prefetched.isEmpty else { return }
    let names = Set(old.columns.map { Data($0.utf8) })
    prefetched.removeAll { names.contains(Data($0.utf8)) }
  }
}

enum CatalogPolicy {
  static func mode(_ stored: String) -> String { stored == "Manual" ? "Manual" : "Auto" }
  static func modeName(_ mode: String) -> String {
    mode == "Manual" ? L("catalog.Manual") : L("catalog.Auto")
  }
  static let batch = 250
  static let autoColumnLimit = 64
  static func objects(lite: Bool) -> String {
    if lite {
      return
        "SELECT name, type FROM sqlite_schema WHERE type IN ('table','view') AND name NOT GLOB 'sqlite_*' ORDER BY name"
    }
    // Select only the two identity columns. No row counts, table status,
    // cross-schema column scan, client-side OFFSET or server-side sorting.
    return
      "SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()"
  }
  static func prefetch(_ mode: String, lite: Bool, count: Int) -> Bool {
    mode == "Auto" && !lite && count > 0 && count <= autoColumnLimit
  }
  static func matches(_ nodes: [Node], query: String) -> [Node] {
    if query.isEmpty { return nodes }
    let needle = query.lowercased()
    return nodes.filter { $0.searchTitle.contains(needle) }
  }
}

extension Workspace {
  func sharesColumnOptions(with tab: QueryPane) -> Bool {
    SQL.sameName(tab.dbName, database) && sampleCatalogSession == (tab.sampleChanged ? tab.session : nil)
  }

  func showCatalogOptions() {
    let menu = NSMenu()
    let heading = NSMenuItem(title: L("catalog.session"), action: nil, keyEquivalent: "")
    heading.isEnabled = false
    menu.addItem(heading)
    for mode in loadingModes {
      let item = CommandItem(CatalogPolicy.modeName(mode)) { [weak self] in
        self?.useCatalogMode(mode)
      }
      item.state = mode == loadMode ? .on : .off
      menu.addItem(item)
    }
    menu.addItem(.separator())
    menu.entry("menu.refresh") { [weak self] in self?.refresh() }
    if catalogBusy {
      menu.addItem(CommandItem(L("catalog.stop")) { [weak self] in self?.cancelLoading() })
    }
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -3), in: metadataOptions)
  }

  func useCatalogMode(_ stored: String) {
    let mode = CatalogPolicy.mode(stored)
    guard loadMode != mode else { return }
    loadMode = mode
    counts.cancelIfStale()
    if mode == "Manual" {
      if catalogBusy { cancelLoading() }
      updateCatalogStatus(L("ui.press_f5_to_load_objects"))
    } else if !catalogBusy {
      startBrowser()
    } else {
      updateCatalogStatus()
    }
  }

  func stopBrowser() {
    // 关闭或切库只让本窗口的订阅失效，不能取消同一运行连接上另一窗口的合并读取。
    refreshID += 1
    previewReads.discardWaiting()
    for tab in tabs {
      tab.discardInfo()
      tab.catalogObject = nil
      // Keep the draft bound to its original object until saved or reverted.
      if tab.gridEditing.browsing && tab.gridEditing.pending { continue }
      tab.tableSnapshot = nil
      if tab.previewTarget != nil {
        tab.requestNumber += 1
        tab.previewTarget = nil
      }
    }
    filterID += 1
    releaseCatalogReaders()
    catalogLoadError = nil
    updateCatalogSpinner()
  }

  private func releaseCatalogReaders() {
    counts.cancel()
    catalogReader?.cancel()
    catalogReader = nil
    directory?.close()
    directory = nil
    databaseReader?.cancel()
    databaseReader = nil
  }

  /// A refused quit must preserve the selected table, grid drafts and loaded
  /// preview. Only release the readers whose jobs can prevent shutdown.
  func pauseBrowserForQuit() -> () -> Void {
    let generation = refreshID
    let databases = databaseReader != nil
    let tables = !catalogInterrupted && (directory != nil || catalogReader != nil)
    releaseCatalogReaders()
    updateCatalogSpinner()
    return { [weak self] in
      guard let self, self.refreshID == generation else { return }
      if databases { self.loadDatabaseNames() }
      if tables { self.loadTables() }
      self.updateCatalogStatus()
    }
  }

  func cancelLoading() {
    if let directory {
      directory.stop()
      databaseReader?.cancel()
      databaseReader = nil
    } else {
      stopBrowser()
    }
    catalogInterrupted = true
    performFilter(retain: true)
    current?.reconcilePreview()
    updateCatalogStatus(
      objectCount == 0 ? L("ui.stopped") : L("catalog.cancelled", ["count": String(objectCount)]))
  }

  @objc func changeDB() {
    let db = databases.titleOfSelectedItem ?? ""
    guard !db.isEmpty, !db.utf8.elementsEqual(database.utf8),
      databaseNames.contains(where: { $0.utf8.elementsEqual(db.utf8) }),
      DatabaseScope.accepts(db, for: profile)
    else { return }
    if !search.stringValue.isEmpty {
      search.stringValue = ""
      searchScope = .combined
      configureSearch()
    }
    database = db
    newTab(sql: "")
    startBrowser()
  }

  func refresh() {
    SchemaStore.shared.verifiedByUser(self)
    startBrowser(force: true)
  }

  func startBrowser(force: Bool = false, selecting name: String? = nil) {
    let retaining = force && directory != nil && SQL.sameName(selectedDB?.title, database)
    if force { SchemaStore.shared.invalidate(in: self, tab: current) }
    stopBrowser()
    sampleCatalogSession = current?.sampleChanged == true ? current?.session : nil
    revealTable = name
    catalogInterrupted = false
    if !retaining {
      nodes = []
      visible = []
      databaseNodes = []
      server = nil
      selectedDB = nil
      objectCount = 0
      tree.reloadData()
    }
    renderedCount = 0
    firstBatchMS = 0
    columnOptions = CatalogColumns()
    for tab in tabs where SQL.sameName(tab.dbName, database) { tab.editor.options = [] }
    resetSearchLimits()
    if !retaining { updateSearchSummary() }
    let scoped = DatabaseScope.names(profile)
    let manual = !force && loadMode == "Manual"
    if retaining {
      loadTables(force: true)
    } else if !scoped.isEmpty {
      installDatabases(scoped)
    } else if !databaseNames.isEmpty {
      installDatabases(databaseNames)
    } else if !database.isEmpty {
      installDatabases([database])
    }
    if manual {
      updateCatalogStatus(L("ui.press_f5_to_load_objects"))
      return
    }
    if scoped.isEmpty && (force || !databaseNamesComplete) { loadDatabaseNames(force: force) }
    if !database.isEmpty && nodes.isEmpty { loadTables(force: force) }
    updateCatalogStatus()
  }

  private func loadDatabaseNames(force: Bool = false) {
    let generation = refreshID
    databaseNamesComplete = false
    let reader = readerForCatalog(sql: "SHOW DATABASES", database: "")
    databaseReader = reader
    var names = [String]()
    reader.start { [weak self] rows, done, error in
      guard let self, self.refreshID == generation else { return }
      let first = names.isEmpty
      names.append(contentsOf: rows.compactMap { $0.first as? String })
      if done {
        self.databaseReader = nil
        self.databaseNamesComplete = error == nil && !names.isEmpty
      }
      if (first || done) && !names.isEmpty {
        self.installDatabases(names)
        if done && !self.workPages.isEmpty { self.refreshPageStrip() }
        if first && self.catalogReader == nil && self.nodes.isEmpty {
          self.loadTables(force: force)
        }
      }
      if let error { self.catalogLoadError = error.localizedDescription }
      self.updateCatalogStatus()
    }
  }

  func databaseCreatedDuringCopy() {
    if databaseReader == nil, DatabaseScope.names(profile).isEmpty, !catalogInterrupted {
      loadDatabaseNames(force: true)
    }
  }

  func readerForCatalog(sql: String, database: String) -> CatalogReader {
    #if SQLPIER_UI_TESTS
      if let catalogSender {
        return CatalogReader(profile: profile, database: database, sql: sql, send: catalogSender)
      }
    #endif
    let reader = CatalogReader(profile: profile, database: database, sql: sql)
    if let app = NSApp.delegate as? App {
      app.pendingCloses += 1
      reader.onFinish = { [weak app] error in
        app?.finishedClose(error?.localizedDescription)
      }
    }
    return reader
  }

  /// A fixed single database is already named in the picker. During a search
  /// retain database nodes so database matches are independently actionable.
  var directObjectGroups: Bool {
    search.stringValue.isEmpty && DatabaseScope.names(profile).count == 1
  }

  func installDatabases(_ names: [String]) {
    guard !names.isEmpty else { return }
    if database.isEmpty {
      let system = Set(["information_schema", "mysql", "performance_schema", "sys"])
      let suggested = names.first { !system.contains($0) } ?? names[0]
      for tab in tabs
      where tab.canAdoptDatabase {
        tab.dbName = suggested
      }
      database = current?.dbName ?? suggested
    }
    databaseNames = names
    let available =
      !database.isEmpty && !names.contains(where: { $0.utf8.elementsEqual(database.utf8) })
      ? [database] + names : names
    // Build the menu directly. addItems(withTitles:) checks each title against
    // the entire menu, which is expensive on servers with many databases.
    let list = NSMenu()
    if database.isEmpty {
      list.addItem(withTitle: L("ui.select_database"), action: nil, keyEquivalent: "").isEnabled =
        false
    }
    for name in available {
      list.addItem(withTitle: name, action: nil, keyEquivalent: "")
    }
    databases.menu = list
    if database.isEmpty { databases.selectItem(at: 0) } else { selectDatabaseItem(database) }
    let target =
      profile.lite
      ? "SQLite · " + profile.str("name")
      : profile.str("user") + "@" + profile.str("host")
    let root = server ?? Node(target, "server")
    let showServer = server == nil || tree.isItemExpanded(root)
    root.loaded = true
    let active = selectedDB ?? Node(database, "database")
    let showDatabase = active.children.isEmpty || tree.isItemExpanded(active)
    active.loaded = true
    selectedDB = active
    databaseNodes = available.map { name in
      if name.utf8.elementsEqual(database.utf8) { return active }
      let db = Node(name, "database")
      db.loaded = true
      return db
    }
    server = root
    if !search.stringValue.isEmpty {
      performFilter()
      return
    }
    root.children = databaseNodes
    visible = directObjectGroups ? active.children : [root]
    updateSearchSummary()
    let selection = tree.item(atRow: tree.selectedRow) as? Node
    tree.reloadData()
    if showServer && !directObjectGroups {
      tree.expandItem(root)
      if showDatabase && !active.children.isEmpty { tree.expandItem(active) }
    }
    if let selection, tree.row(forItem: selection) >= 0 {
      tree.selectRowIndexes([tree.row(forItem: selection)], byExtendingSelection: false)
    } else if tree.row(forItem: active) >= 0 {
      tree.scrollRowToVisible(tree.row(forItem: active))
    }
  }

  /// A table name changed inside an existing database. Keep the database
  /// list, other tabs, count requests, search scope and expanded nodes.
  func reloadTableDirectory(selecting name: String? = nil) {
    guard !catalogInterrupted, name != nil || loadMode != "Manual" || directory != nil || !nodes.isEmpty else { return }
    if server == nil { installDatabases(databaseNames.isEmpty ? [database] : databaseNames) }
    directory?.close()
    directory = nil
    catalogReader?.cancel()
    catalogReader = nil
    catalogLoadError = nil
    revealTable = search.stringValue.isEmpty ? name : nil
    loadTables(force: true, keepingDetails: true)
  }

  func loadTables(force: Bool = false, keepingDetails: Bool = false) {
    guard !database.isEmpty, catalogReader == nil, directory == nil else { return }
    guard DatabaseScope.accepts(database, for: profile) else { return }
    let tables = Node(L("ui.tables"), "group")
    let views = Node(L("ui.views"), "group")
    let extras =
      profile.lite
      ? ["ui.triggers"] : ["classic.methods", "classic.functions", "ui.triggers", "classic.events"]
    if nodes.isEmpty {
      nodes =
        [tables, views]
        + extras.map { key in
          let n = Node(L(key), "category")
          n.detail = key
          return n
        }
    }
    if !profile.lite {
      #if SQLPIER_UI_TESTS
        if catalogSender != nil && directorySender == nil {
          loadTableRows(keepingDetails: keepingDetails)
          return
        }
        let send = directorySender ?? RPC.catalog
      #else
        let send = RPC.catalog
      #endif
      let browser = CatalogBrowser(workspace: self, refresh: force, keepingDetails: keepingDetails, send: send)
      directory = browser
      browser.start()
      return
    }
    loadTableRows(keepingDetails: keepingDetails)
  }

  func loadTableRows(keepingDetails: Bool = false) {
    tableListID &+= 1
    let list = tableListID
    let g = refreshID
    let db = database
    // During a membership update keep the displayed nodes reachable by
    // concurrent count and schema invalidations until the whole list arrives.
    let tables = keepingDetails ? Node(nodes[0].title, "group") : nodes[0]
    let views = keepingDetails ? Node(nodes[1].title, "group") : nodes[1]
    var previous = [Data: Node]()
    if keepingDetails {
      for group in nodes.prefix(2) {
        for node in group.children { previous[Data(node.title.utf8)] = node }
      }
    } else {
      tables.children = []
      views.children = []
      objectCount = 0
    }
    let sql = CatalogPolicy.objects(lite: profile.lite)
    let start = ProcessInfo.processInfo.systemUptime
    let receive: CatalogReader.Delivery = { [weak self] rows, done, error in
      guard let self, self.refreshID == g, self.tableListID == list, SQL.sameName(self.database, db) else { return }
      for row in rows {
        guard let name = row.first as? String else { continue }
        let isView = row.count > 1 && cellText(row[1]).lowercased().contains("view")
        let kind = isView ? "view" : "table"
        let old = keepingDetails ? previous[Data(name.utf8)] : nil
        let node = old.flatMap { $0.kind == kind ? $0 : nil } ?? Node(name, kind)
        (isView ? views : tables).children.append(node)
      }
      if keepingDetails && !done { return }
      if keepingDetails, let error {
        self.catalogReader = nil
        self.catalogLoadError = error.localizedDescription
        self.revealTable = nil
        self.updateCatalogStatus()
        return
      }
      self.objectCount = tables.children.count + views.children.count
      let first = self.renderedCount == 0
      if done {
        self.catalogReader = nil
        for group in [tables, views] {
          if !self.profile.lite {
            group.children.sort {
              $0.searchTitle == $1.searchTitle
                ? $0.title < $1.title : $0.searchTitle < $1.searchTitle
            }
          }
        }
        if keepingDetails {
          self.nodes[0].children = tables.children
          self.nodes[1].children = views.children
        }
      }
      if first || done
        || (self.renderedCount <= CatalogPolicy.batch && self.objectCount > CatalogPolicy.batch)
        || Date().timeIntervalSince(self.lastTreeUpdate) > 0.24
      {
        self.renderedCount = self.objectCount
        self.lastTreeUpdate = Date()
        self.performFilter(retain: keepingDetails || !first)
        if first {
          self.firstBatchMS = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        if first || done {
          let options = tables.children.map(\.title) + views.children.map(\.title)
          for tab in self.tabs where SQL.sameName(tab.dbName, db) { tab.editor.options = options }
        }
      }
      if let error { self.catalogLoadError = error.localizedDescription }
      self.updateCatalogStatus()
      if done && error == nil && !keepingDetails { self.prefetchSmallCatalog() }
    }
    if current?.sampleChanged == true {
      readSchema(sql) { response in
        do { receive((try response.get() as? Object)?.rows ?? [], true, nil) }
        catch { receive([], true, error) }
      }
    } else {
      let reader = readerForCatalog(sql: sql, database: db)
      catalogReader = reader
      reader.start(receive)
    }
  }

  private func updateCatalogSpinner() {
    let hidden = !catalogBusy
    guard catalogSpinner.isHidden != hidden else { return }
    catalogSpinner.isHidden = hidden
    if hidden {
      catalogSpinner.stopAnimation(nil)
    } else {
      catalogSpinner.startAnimation(nil)
    }
    needsLayout = true
  }

  func updateCatalogStatus(_ message: String? = nil, failure: Bool = false) {
    updateCatalogSpinner()
    let mode = profileLabel(loadMode)
    metadataOptions.showTip(L("catalog.options") + " · " + CatalogPolicy.modeName(loadMode))
    let hintText: String
    var detail: String?
    // The database list and the table list may finish in either order.
    if !failure && directory == nil && !DatabaseScope.accepts(database, for: profile) {
      hintText = L("catalog.outsideScope")
    } else if let message = message ?? catalogLoadError {
      hintText = message
    } else if catalogInterrupted {
      hintText = L("catalog.cancelled", ["count": String(objectCount)])
    } else if let page = directory?.service.page, page.cached {
      hintText = L("catalog.cached", ["n": String(objectCount)])
    } else if let page = directory?.service.page, page.namesReady && !page.finished {
      hintText = L("catalog.typing", ["n": String(objectCount)])
    } else if directory?.service.busy == true && objectCount > 0 {
      hintText = L("catalog.loading", ["count": String(objectCount)])
    } else if catalogBusy && objectCount == 0 {
      hintText = L("ui.loading_2") + " · " + mode
    } else if database.isEmpty {
      hintText = L("ui.choose_a_database")
    } else {
      hintText = "\(objectCount) " + L("ui.objects") + " · " + mode
      if catalogBusy {
        detail = L("catalog.loading", ["count": String(objectCount)]) + " · " + mode
      }
    }
    hint.stringValue = hintText
    hint.textColor =
      failure || (message == nil && catalogLoadError != nil) ? .systemRed : Design.muted
    hint.toolTip =
      (detail ?? hintText)
      + (objectCount > 0 ? "\n" + L("catalog.first", ["ms": String(firstBatchMS)]) : "")
    loadAction.symbol = catalogBusy ? "stop.circle" : "arrow.clockwise"
    let description = L(catalogBusy ? "catalog.stop" : "menu.refresh")
    Shortcuts.shared.hints.watch(loadAction, title: description, ids: catalogBusy ? [] : ["ui.refresh"])
    loadAction.setAccessibilityLabel(description)
    loadAction.needsDisplay = true
  }
}

extension Workspace {
  var composingSearch: Bool { (search.currentEditor() as? NSTextView)?.hasMarkedText() == true }

  func controlTextDidChange(_ n: Notification) {
    filterID += 1
    guard !composingSearch else { return }
    let ticket = filterID
    resetSearchLimits()
    let delay = directory == nil ? 0.18 : 0.045
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, self.filterID == ticket, !self.composingSearch else { return }
      self.performFilter()
    }
  }

  func moreObjects(_ row: Node) {
    if row.detail == "databases" {
      databaseLimit += CatalogPolicy.batch
      performFilter(retain: true)
      return
    }
    guard let idx = Int(row.detail), displayLimits.indices.contains(idx) else { return }
    displayLimits[idx] += CatalogPolicy.batch
    performFilter(retain: true)
  }

  /// Search the full list of received names off the main thread. Child arrays
  /// are immutable snapshots while the next batch is appended by the UI.
  func performFilter(retain: Bool = false) {
    guard !composingSearch else { return }
    let query = search.stringValue
    searchReady = false
    guard server != nil else {
      updateSearchSummary(query.isEmpty ? "" : emptyCatalogMessage)
      return
    }
    if let directory {
      directory.read(retain: retain)
      return
    }
    let databaseList = databaseNodes
    let scope = searchScope
    filterID += 1
    let ticket = filterID
    let sources = nodes.prefix(2).map(\.children)
    if query.isEmpty {
      renderGroups(sources, databases: databaseList, retain: retain)
    } else {
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let hits = CatalogHits(databases: databaseList, groups: sources, query: query, scope: scope)
        DispatchQueue.main.async {
          guard let self, self.filterID == ticket, !self.composingSearch, SQL.sameName(self.search.stringValue, query) else { return }
          self.renderGroups(
            hits.objectCount > 0 ? hits.groups : [], databases: hits.databases, retain: retain)
        }
      }
    }
  }

  func renderGroups(
    _ matches: [[Node]], databases: [Node], retain: Bool, indexed: CatalogPage? = nil
  ) {
    guard let db = selectedDB, let root = server else { return }
    let previous = retain ? tree.item(atRow: tree.selectedRow) as? Node : nil
    let offset = treeBox.contentView.bounds.origin
    let viewport = retain ? directory?.viewport(self) : nil
    let old = db.children
    let showServer = tree.isItemExpanded(root)
    let showDatabase = old.isEmpty || tree.isItemExpanded(db)
    let collapsed = old.filter { !tree.isItemExpanded($0) && !$0.children.isEmpty }
    let expanded =
      indexed == nil || !retain
      ? []
      : old.flatMap {
        $0.kind == "category" ? [$0] : $0.children
      }.filter { tree.isItemExpanded($0) }
    var groups = [Node]()
    var count = matches.reduce(0) { $0 + $1.count }
    if let indexed, let directory {
      (groups, count) = directory.makeGroups(indexed, selected: previous)
    }
    for (idx, result) in matches.enumerated() {
      let page = retain && old.indices.contains(idx) ? old[idx] : Node(nodes[idx].title, "group")
      page.loaded = true
      page.total = result.count
      if let previous, let position = result.firstIndex(where: { $0 === previous }) {
        displayLimits[idx] = max(displayLimits[idx], position + 1)
      }
      if idx == 0, let name = revealTable,
        let position = result.firstIndex(where: { SQL.sameName($0.title, name) }) {
        displayLimits[idx] = max(displayLimits[idx], position + 1)
      }
      page.children = Array(result.prefix(displayLimits[idx]))
      if result.count > page.children.count {
        let more = Node(
          L(
            "catalog.more",
            ["count": String(min(CatalogPolicy.batch, result.count - page.children.count))]), "more"
        )
        more.detail = String(idx)
        more.loaded = true
        page.children.append(more)
      }
      groups.append(page)
    }
    let searching = !search.stringValue.isEmpty
    if !searching {
      groups += nodes.dropFirst(2)
      root.children = databases
      updateSearchSummary()
    } else {
      root.children = Array(databases.prefix(databaseLimit))
      if databases.count > databaseLimit {
        let more = Node(
          L(
            "browser.more", ["n": String(min(CatalogPolicy.batch, databases.count - databaseLimit))]
          ), "more")
        more.detail = "databases"
        more.loaded = true
        root.children.append(more)
      }
      if count > 0 && !root.children.contains(where: { $0 === db }) { root.children.append(db) }
      if root.children.isEmpty {
        let noMatch = Node(emptyCatalogMessage, "noMatch")
        noMatch.loaded = true
        root.children = [noMatch]
      }
      let summary: String
      switch searchScope {
      case .combined:
        summary = L(
          "browser.hits", ["db": String(databases.count), "n": String(count)])
      case .databases:
        summary = L("browser.dbHits", ["n": String(databases.count)])
      case .objects:
        summary = L("browser.objectHits", ["db": database, "n": String(count)])
      }
      if catalogQueryTooLong {
        updateSearchSummary(L("catalog.longQuery"))
      } else if indexed?.cached == true && searchScope != .databases {
        updateSearchSummary(L("catalog.searchCache", ["hits": String(count)]))
      } else if catalogIncomplete && count > 0 && objectCount == 0 {
        updateSearchSummary(L("catalog.exactHit"))
      } else if catalogIncomplete && catalogBusy && searchScope != .databases {
        updateSearchSummary(
          L("catalog.searching", ["n": String(objectCount), "hits": String(count)]))
      } else if catalogIncomplete && !catalogBusy {
        updateSearchSummary(emptyCatalogMessage)
      } else {
        updateSearchSummary(summary)
      }
    }
    db.children = groups
    let direct = directObjectGroups
    visible = direct ? groups : [root]
    tree.reloadData()
    if !direct && (showServer || (searching && !retain)) {
      tree.expandItem(root)
      if tree.row(forItem: db) >= 0 && (showDatabase || (searching && !retain)) {
        tree.expandItem(db)
      }
    }
    if direct || tree.isItemExpanded(db) {
      for group in groups where group.kind == "group" {
        if !retain || !collapsed.contains(where: { $0 === group }) {
          tree.expandItem(group)
        }
      }
    }
    for item in expanded where tree.row(forItem: item) >= 0 {
      if tree.isItemExpanded(item) { requestChildren(item) } else { tree.expandItem(item) }
    }
    if let previous, tree.row(forItem: previous) >= 0 {
      tree.selectRowIndexes([tree.row(forItem: previous)], byExtendingSelection: false)
    }
    if retain {
      var restored = offset
      if let (item, delta) = viewport, tree.row(forItem: item) >= 0 {
        restored.y = tree.rect(ofRow: tree.row(forItem: item)).minY - delta
      }
      treeBox.contentView.scroll(to: restored)
      treeBox.reflectScrolledClipView(treeBox.contentView)
    } else if (searching || direct) && tree.numberOfRows > 0 {
      tree.scrollRowToVisible(0)
    } else if tree.row(forItem: db) >= 0 {
      tree.scrollRowToVisible(tree.row(forItem: db))
    }
    searchReady = !catalogIncomplete || count > 0 || !databases.isEmpty || !searching
    if !searchReady { return }
    if let open = pendingSearchActivation {
      if open && directory?.awaitingExact == true { return }
      pendingSearchActivation = nil
      if canFinishSearch {
        selectFirstMatch(activate: open)
        return
      }
    }
    if searching { revealTable = nil }
    if let name = revealTable, indexed?.verified != false,
      let group = groups.first, let node = group.children.first(where: {
        $0.kind == "table" && SQL.sameName($0.title, name)
      })
    {
      if !direct { tree.expandItem(root); tree.expandItem(db) }
      tree.expandItem(group)
      let row = tree.row(forItem: node)
      if row >= 0 {
        revealTable = nil
        firstTree = false
        tree.selectRowIndexes([row], byExtendingSelection: false)
        tree.scrollRowToVisible(row)
        current?.reconcilePreview()
        return
      }
    }
    if indexed?.finished == true || (indexed == nil && catalogReader == nil) { revealTable = nil }
    if firstTree, !groups.isEmpty, profile.str("id") == "demo",
      let node = groups[0].children.first(where: { $0.title == "orders" })
    {
      firstTree = false
      tree.expandItem(node)
      let index = tree.row(forItem: node)
      if index >= 0 { tree.selectRowIndexes([index], byExtendingSelection: false) }
    }
  }
}
