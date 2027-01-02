import AppKit

enum TableCountMode: String, CaseIterable {
  case smart, exact, manual

  static let smallTableBytes: UInt64 = 5 * 1024 * 1024
  var title: String {
    switch self {
    case .smart: return L("counts.smart")
    case .exact: return L("counts.always")
    case .manual: return L("counts.manual")
    }
  }

  /// 视图没有可靠的扫描成本，SQLite 也没有低成本的逐表大小估算。
  func automaticRead(for shape: TableShape, current: TableCount?) -> TableCount.Read? {
    guard !shape.view, let current else { return nil }
    switch (self, current) {
    case (.exact, .minimum), (.exact, .estimate): return .exact
    case (.smart, .minimum) where !shape.lite: return .statistics
    default: return nil
    }
  }
}

enum TableCount: Equatable {
  enum Read { case statistics, exact }
  case exact(UInt64)
  case estimate(UInt64)
  case minimum(UInt64)

  var value: UInt64 {
    switch self {
    case .exact(let n), .estimate(let n), .minimum(let n): return n
    }
  }
  var title: String {
    let key: String
    switch self {
    case .exact: key = "counts.total"
    case .estimate: key = "counts.approx"
    case .minimum: key = "counts.lower"
    }
    return L(key, ["n": value.formatted()])
  }
  var countHint: String {
    switch self {
    case .exact: return L("counts.refreshHelp")
    case .estimate: return L("counts.exactHelp")
    case .minimum: return L("counts.help")
    }
  }
  var compact: String {
    switch self {
    case .exact: return value.formatted()
    case .estimate: return "≈" + value.formatted()
    case .minimum: return "≥" + value.formatted()
    }
  }

  static func observed(_ page: TablePreview) -> TableCount? {
    // A keyset cursor carries a logical display offset. Concurrent deletes
    // before that boundary invalidate both the lower bound and the last total.
    guard page.request.offset >= 0, page.request.navigation?.predicate == nil else { return nil }
    let reached = UInt64(page.request.offset) + UInt64(page.rows.count)
    if page.more { return .minimum(reached + 1) }
    // An empty page beyond the first can simply be past the end after a delete.
    if page.rows.isEmpty && page.request.offset != 0 { return nil }
    return .exact(reached)
  }

  private static func unsigned(_ cell: Any) -> UInt64? {
    guard let text = cell as? String, !text.isEmpty,
      text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return UInt64(text)
  }

  static func scalar(_ rows: Cells, reported: Int?) throws -> UInt64 {
    guard reported == 1, rows.count == 1, rows[0].count == 1, let n = unsigned(rows[0][0])
    else { throw PierError(L("counts.invalid")) }
    return n
  }

  static func statistics(_ rows: Cells, reported: Int?) -> (estimate: TableCount?, small: Bool) {
    guard reported == 1, rows.count == 1, rows[0].count == 2 else { return (nil, false) }
    let bytes = unsigned(rows[0][1])
    return (unsigned(rows[0][0]).map(Self.estimate), bytes.map { $0 < TableCountMode.smallTableBytes } ?? false)
  }

  func replacing(_ previous: TableCount?) -> TableCount {
    switch self {
    case .minimum(let seen):
      if let previous, previous.value >= seen { return previous }
    case .estimate(let value):
      if let previous {
        if case .exact = previous { return previous }
        if case .minimum(let seen) = previous, value < seen { return previous }
      }
    case .exact: break
    }
    return self
  }

  /// A count runs separately from the editor. An estimate is fetched only for
  /// the selected base table, never as part of server-wide object discovery.
  static func query(_ shape: TableShape, exact: Bool) -> String? {
    if exact { return "SELECT COUNT(*) FROM " + shape.target }
    guard !shape.lite, !shape.view else { return nil }
    return "SELECT TABLE_ROWS, DATA_LENGTH FROM information_schema.TABLES WHERE TABLE_SCHEMA = "
      + SQL.literal(shape.database, lite: false) + " AND TABLE_NAME = "
      + SQL.literal(shape.table, lite: false) + " AND TABLE_TYPE = 'BASE TABLE'"
  }
}

/// Allocated only for tables that have actually been viewed or counted.
final class TableMeasurement {
  let count: TableCount
  let time = Date()
  init(_ count: TableCount) { self.count = count }

  var detail: String {
    var parts = [count.title]
    switch count {
    case .estimate: parts.append(L("counts.estimated"))
    case .minimum: parts.append(L("counts.lookahead"))
    case .exact: break
    }
    parts.append(L("counts.time", ["time": time.formatted(date: .abbreviated, time: .standard)]))
    return parts.joined(separator: "\n")
  }
}

final class TableCounter {
  private final class Request {
    let node: Node
    weak var tab: QueryPane?
    let shape: TableShape
    let generation, revision: Int
    let exact, browser: Bool
    let automatic: TableCountMode?
    let snapshot: UUID?
    let lease: String?
    let isolated: Bool
    let sql: String
    // A manual count can span page changes. Only observations made after
    // it started constrain its result, as earlier rows may have been deleted.
    var newerMinimum: UInt64 = 0

    init?(_ ws: Workspace, exact: Bool, browser: Bool, automatic: TableCountMode?) {
      guard let node = browser ? ws.browserNode : ws.tableNode,
        let shape = browser ? ws.browserShape : ws.shape, let tab = ws.current,
        !tab.closedSession, let sql = TableCount.query(shape, exact: exact)
      else { return nil }
      self.node = node
      self.tab = tab
      self.shape = shape
      self.sql = sql
      self.exact = exact
      self.browser = browser
      self.automatic = automatic
      snapshot = tab.automaticCountID
      isolated = tab.isolatesCount
      lease = isolated && !tab.lease.isEmpty ? tab.lease : nil
      generation = ws.refreshID
      revision = ws.profile.num("revision")
    }

    func matches(_ ws: Workspace) -> Bool {
      guard let owner = ws.owner, owner.active === ws || owner.peer === ws,
        let tab, ws.current === tab, !tab.closedSession, !tab.sessionLost,
        (browser ? ws.browserNode : ws.tableNode) === node,
        revision == ws.profile.num("revision"), generation == ws.refreshID,
        isolated == tab.isolatesCount, lease == nil || lease == tab.lease,
        SQL.sameName(browser ? ws.browserShape?.database : ws.database, shape.database)
      else { return false }
      guard let automatic else { return true }
      return automatic == Preferences.countMode && !isolated && ws.loadMode == "Auto"
        && tab.mode == "classic.table_data" && snapshot != nil && tab.automaticCountID == snapshot
    }
  }

  private weak var workspace: Workspace?
  private var wanted: Request?
  private var scheduled: (snapshot: UUID, timer: Timer)? {
    willSet { scheduled?.timer.invalidate() }
  }
  private var reader: CatalogReader?
  private weak var failedNode: Node?
  private var failure: String?
  init(_ ws: Workspace) { workspace = ws }

  func measurement(_ node: Node) -> TableMeasurement? {
    guard let ws = workspace, let tab = ws.current, tab.isolatesCount else { return node.measurement }
    guard let saved = tab.localMeasurement, saved.node === node, saved.refresh == ws.refreshID,
      saved.generation == tab.generation else { return nil }
    return saved.value
  }
  private func set(_ count: TableMeasurement?, on node: Node) {
    guard let ws = workspace, let tab = ws.current, tab.isolatesCount else {
      node.measurement = count
      return
    }
    tab.localMeasurement = count.map { (node, ws.refreshID, tab.generation, $0) }
  }
  func counting(_ node: Node) -> Bool { wanted?.node === node && wanted?.exact == true }
  func toolbarTitle(_ node: Node, loading: Bool) -> String {
    switch measurement(node)?.count {
    case .exact(let n), .estimate(let n): return n.formatted()
    // A page with more rows gives a lower bound, not a total.
    case .minimum, nil:
      // Keep the loading title through the debounce, only on the page that requested it.
      let pending = scheduled.map { $0.snapshot == workspace?.current?.automaticCountID } ?? false
      return loading || pending || wanted?.node === node ? "…" : "—"
    }
  }
  func summary(_ node: Node, besideMatches: Bool = false) -> String {
    guard let count = measurement(node)?.count else {
      if counting(node) { return L("counts.busy") }
      return L(failedNode === node ? "counts.failed" : "counts.now")
    }
    return besideMatches ? L("tableFilter.whole", ["n": count.compact]) : count.title
  }
  func actionHint(_ node: Node) -> String {
    if counting(node) { return L("counts.cancelHelp") }
    if failedNode === node { return L("counts.retry") }
    return measurement(node)?.count.countHint ?? L("counts.help")
  }

  func tooltip(_ node: Node, tree: Bool = false) -> String {
    let busy = counting(node)
    let status = busy ? L("counts.busy") : failedNode === node ? L("counts.error") : nil
    let hint = tree
      ? L("counts.treeHelp", ["action": L(busy ? "counts.cancel" : "ctx.count")])
      : actionHint(node)
    return [measurement(node)?.detail, status, hint, failedNode === node ? failure : nil]
      .compactMap { $0 }.joined(separator: "\n")
  }

  func label(_ node: Node, in cell: SchemaCell) {
    cell.detail.stringValue = measurement(node)?.count.compact
      ?? (counting(node) ? "…" : failedNode === node ? L("counts.failed") : "")
    if cell.detail.stringValue.isEmpty {
      cell.toolTip = node.title
      cell.detail.toolTip = nil
    } else {
      cell.toolTip = node.title + "\n" + tooltip(node, tree: true)
      cell.detail.toolTip = cell.toolTip
    }
    cell.needsLayout = true
  }

  private func refresh(_ node: Node) {
    guard let ws = workspace else { return }
    let row = ws.tree.row(forItem: node)
    if row >= 0,
      let cell = ws.tree.view(atColumn: 0, row: row, makeIfNecessary: false) as? SchemaCell
    {
      label(node, in: cell)
    }
    if ws.browserNode === node, let tab = ws.current {
      if tab.mode == "classic.table_data" { tab.tableBar.updateCount() }
      ws.updateRun()
    }
  }

  private func clearFailure(_ node: Node) {
    guard failedNode === node else { return }
    failedNode = nil
    failure = nil
  }

  /// The writer can have moved to the background before its receipt arrives.
  func resetPage(_ node: Node, source: QueryPane? = nil) {
    guard let ws = workspace, let source = source ?? ws.current else { return }
    let isolated = source.isolatesCount
    if isolated {
      if source.localMeasurement?.node === node { source.localMeasurement = nil }
    } else {
      node.measurement = nil
    }
    if let wanted, wanted.node === node, wanted.isolated == isolated,
      !isolated || wanted.tab === source { cancel() }
    guard let tab = ws.current, tab.isolatesCount == isolated,
      !isolated || tab === source else { return }
    if ws.browserNode === node { scheduled = nil }
    clearFailure(node)
    refresh(node)
  }

  func observe(_ page: TablePreview, afterUpdate: Bool = false) {
    if !afterUpdate || !page.more || scheduled?.snapshot != workspace?.current?.automaticCountID {
      scheduled = nil
    }
    cancelIfStale()
    guard page.request.filter.isEmpty, let ws = workspace, let node = ws.browserNode,
      let shape = ws.browserShape,
      page.request.sameObject(shape, revision: ws.profile.num("revision"), refresh: ws.refreshID)
    else { return }
    if page.request.navigation?.predicate != nil { refresh(node); return }
    if let actual = TableCount.observed(page) {
      if let request = wanted, request.node === node {
        if case .exact = actual { cancel() }
        else { request.newerMinimum = max(request.newerMinimum, actual.value) }
      }
      let previous = measurement(node)?.count
      let result = actual.replacing(previous)
      // A same-page UPDATE is not a count refresh. Keep the measurement,
      // including its timestamp, unless the new page proves it changed.
      if afterUpdate && result == previous && failedNode !== node { return }
      if case .exact = actual { clearFailure(node) }
      if result == actual { set(TableMeasurement(result), on: node) }
    } else if page.request.offset > 0 {
      // An empty later page rules out any older observation beyond its offset.
      if wanted?.node === node { cancel() }
      if let old = measurement(node), old.count.value > UInt64(page.request.offset) {
        set(nil, on: node)
      }
    }
    defer { refresh(node) }
    let mode = Preferences.countMode
    guard !afterUpdate, page.request.offset == 0, page.more, ws.current?.isolatesCount == false,
      ws.loadMode == "Auto", wanted == nil,
      ws.current?.tableSnapshot?.snapshotID == page.snapshotID, let snapshot = ws.current?.automaticCountID,
      let read = mode.automaticRead(for: shape, current: node.measurement?.count)
    else { return }
    let generation = ws.refreshID
    let revision = page.request.revision
    let timer = Timer.scheduledTimer(withTimeInterval: 0.32, repeats: false) { [weak self, weak ws, weak node] _ in
      guard let self else { return }
      self.scheduled = nil
      guard let ws, let node, ws.browserNode === node, self.wanted == nil else { return }
      defer { if self.wanted == nil { self.refresh(node) } }
      guard
        ws.refreshID == generation, ws.profile.num("revision") == revision,
        ws.current?.automaticCountID == snapshot,
        mode.automaticRead(for: shape, current: node.measurement?.count) == read
      else { return }
      self.start(exact: read == .exact, browser: true, automatic: mode)
    }
    scheduled = (snapshot, timer)
  }

  func exact(browser: Bool = false) { start(exact: true, browser: browser) }

  func cancelIfStale() {
    guard let wanted, let ws = workspace, !wanted.matches(ws) else { return }
    cancel()
  }

  func cancel() {
    let pending = scheduled != nil
    scheduled = nil
    let old = wanted
    wanted = nil
    reader?.cancel()
    if let old { refresh(old.node) }
    else if pending { workspace?.current?.tableBar.updateCount() }
  }

  private func start(exact: Bool, browser: Bool, automatic: TableCountMode? = nil) {
    guard let ws = workspace,
      let request = Request(ws, exact: exact, browser: browser, automatic: automatic), request.matches(ws)
    else {
      return
    }
    scheduled = nil
    if wanted?.node === request.node && wanted?.exact == exact { return }
    let old = wanted?.node
    let error = failedNode
    failedNode = nil
    failure = nil
    wanted = request
    if let old { refresh(old) }
    if let error { refresh(error) }
    refresh(request.node)
    if let reader { reader.cancel() } else { run(request) }
  }

  /// Cancellation disables delivery but does not release the running helper
  /// until it has acknowledged cleanup. Coalesce switches during that interval.
  private func run(_ request: Request) {
    guard let ws = workspace, request.matches(ws) else {
      if wanted === request { cancel() }
      return
    }
    let worker: CatalogReader
    if let lease = request.lease {
      guard let tab = request.tab, tab.canReadSample, tab.sampleReads.isEmpty,
        SQL.sameName(tab.dbName, request.shape.database) else {
        wanted = nil
        failedNode = request.node
        failure = L("tableChange.busy")
        refresh(request.node)
        return
      }
      worker = CatalogReader(profile: tab.profile, database: request.shape.database, sql: request.sql,
        borrowing: (tab.session, lease))
      tab.gridEditing.borrowed = worker
      ws.updateRun()
    } else {
      worker = ws.readerForCatalog(sql: request.sql, database: request.shape.database)
    }
    reader = worker
    let closed = worker.onFinish
    var reported: Int?
    worker.onFinish = { [weak self, weak worker] error in
      defer { closed?(error) }
      if let tab = request.tab, let worker, tab.gridEditing.borrowed === worker {
        if worker.lostLease { tab.markDisconnected() }
        tab.gridEditing.borrowed = nil
        tab.workspace?.updateRun()
        DispatchQueue.main.async { [weak tab] in tab?.reconcilePreview() }
      }
      guard let self, self.reader === worker else { return }
      reported = worker?.finalCount
      self.reader = nil
      if let next = self.wanted, next !== request { self.run(next) }
    }
    var values = Cells()
    worker.start { [weak self, weak ws] rows, done, error in
      guard let self, let ws, self.wanted === request else { return }
      values.append(contentsOf: rows.prefix(max(0, 2 - values.count)))
      guard done else { return }
      self.wanted = nil
      defer { self.refresh(request.node) }
      guard request.matches(ws) else { return }
      do {
        if let error { throw error }
        if request.exact {
          let result = try TableCount.scalar(values, reported: reported)
          guard result >= request.newerMinimum else { return }
          self.set(TableMeasurement(.exact(result)), on: request.node)
        } else {
          let stats = TableCount.statistics(values, reported: reported)
          let current = self.measurement(request.node)?.count
          if case .exact = current { return }
          if let estimate = stats.estimate, estimate.replacing(current) == estimate {
            self.set(TableMeasurement(estimate), on: request.node)
          }
          if stats.small { self.start(exact: true, browser: true, automatic: .smart) }
        }
      } catch {
        if request.exact {
          self.failedNode = request.node
          self.failure = error.localizedDescription
        }
      }
    }
  }
}
