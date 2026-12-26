import AppKit

enum TableCount: Equatable {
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

  static func scalar(_ rows: Cells, reported: Int?) throws -> UInt64 {
    guard reported == 1, rows.count == 1, rows[0].count == 1,
      let text = rows[0][0] as? String, !text.isEmpty,
      text.utf8.allSatisfy({ (48...57).contains($0) }), let n = UInt64(text)
    else { throw PierError(L("counts.invalid")) }
    return n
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
    return "SELECT TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA = "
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
    let lease: String?
    let isolated: Bool
    let sql: String

    init?(_ ws: Workspace, exact: Bool, browser: Bool) {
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
      isolated = tab.isolatesCount
      lease = isolated && !tab.lease.isEmpty ? tab.lease : nil
      generation = ws.refreshID
      revision = ws.profile.num("revision")
    }

    func matches(_ ws: Workspace) -> Bool {
      guard let owner = ws.owner, owner.active === ws || owner.peer === ws,
        let tab, ws.current === tab, !tab.closedSession, (browser ? ws.browserNode : ws.tableNode) === node,
        revision == ws.profile.num("revision"), generation == ws.refreshID,
        isolated == tab.isolatesCount, lease == nil || lease == tab.lease,
        SQL.sameName(browser ? ws.browserShape?.database : ws.database, shape.database)
      else { return false }
      return exact || (tab.mode == "classic.table_data" && ws.loadMode == "Auto")
    }
  }

  private weak var workspace: Workspace?
  private var wanted: Request?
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
  func summary(_ node: Node, besideMatches: Bool = false) -> String {
    if counting(node) { return L("counts.busy") }
    if failedNode === node { return L("counts.failed") }
    guard let count = measurement(node)?.count else { return L("counts.now") }
    return besideMatches ? L("tableFilter.whole", ["n": count.compact]) : count.title
  }
  func tooltip(_ node: Node) -> String {
    if counting(node) { return L("counts.cancel") }
    if failedNode === node { return failure ?? L("counts.retry") }
    return [measurement(node)?.detail, L("counts.help")].compactMap { $0 }.joined(separator: "\n")
  }

  func label(_ node: Node, in cell: SchemaCell) {
    if counting(node) {
      cell.detail.stringValue = "…"
    } else if failedNode === node {
      cell.detail.stringValue = L("counts.failed")
    } else {
      cell.detail.stringValue = measurement(node)?.count.compact ?? ""
    }
    if cell.detail.stringValue.isEmpty {
      cell.toolTip = node.title
      cell.detail.toolTip = nil
    } else {
      cell.toolTip = node.title + "\n" + tooltip(node)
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

  func resetPage(_ node: Node) {
    if wanted?.node === node { cancel() }
    if failedNode === node {
      failedNode = nil
      failure = nil
    }
    set(nil, on: node)
    refresh(node)
  }

  func observe(_ page: TablePreview) {
    guard page.request.filter.isEmpty, let ws = workspace, let node = ws.browserNode,
      let shape = ws.browserShape,
      page.request.sameObject(shape, revision: ws.profile.num("revision"), refresh: ws.refreshID)
    else { return }
    if page.request.navigation?.predicate != nil { refresh(node); return }
    if let actual = TableCount.observed(page) {
      let result = actual.replacing(measurement(node)?.count)
      if result == actual { set(TableMeasurement(result), on: node) }
    } else if page.request.offset > 0 {
      // An empty later page rules out any older observation beyond its offset.
      if wanted?.node === node && wanted?.exact == false { cancel() }
      if let old = measurement(node), old.count.value > UInt64(page.request.offset) {
        set(nil, on: node)
      }
    }
    refresh(node)
    guard ws.current?.isolatesCount == false, ws.loadMode == "Auto", !shape.lite, !shape.view, page.more,
      !counting(node), case .minimum = node.measurement?.count
    else { return }
    let generation = ws.refreshID
    let sequence = ws.current?.requestNumber
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self, weak ws, weak node] in
      guard let self, let ws, let node, ws.refreshID == generation, ws.browserNode === node,
        ws.current?.requestNumber == sequence, ws.current?.isolatesCount == false, ws.loadMode == "Auto", self.wanted == nil,
        case .minimum = node.measurement?.count
      else { return }
      self.start(exact: false, browser: true)
    }
  }

  func exact(browser: Bool = false) { start(exact: true, browser: browser) }

  func cancelIfStale() {
    guard let wanted, let ws = workspace, !wanted.matches(ws) else { return }
    cancel()
  }

  func cancel() {
    let old = wanted
    wanted = nil
    reader?.cancel()
    if let old { refresh(old.node) }
  }

  private func start(exact: Bool, browser: Bool) {
    guard let ws = workspace, let request = Request(ws, exact: exact, browser: browser), request.matches(ws) else {
      return
    }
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
        let result = try TableCount.scalar(values, reported: reported)
        let measured: TableCount = request.exact ? .exact(result) : .estimate(result)
        let chosen = measured.replacing(self.measurement(request.node)?.count)
        if chosen == measured { self.set(TableMeasurement(chosen), on: request.node) }
      } catch {
        if request.exact {
          self.failedNode = request.node
          self.failure = L("counts.retry") + "\n" + error.localizedDescription
        }
      }
    }
  }
}
