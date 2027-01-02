import AppKit

/// The service owns the full catalog. AppKit keeps a small, overlapping
/// window per group so expanding an outline never creates a row per object.
final class CatalogBrowser {
  weak var workspace: Workspace?
  let service: CatalogDirectory
  private let started = ProcessInfo.processInfo.systemUptime
  private var folders = [Node]()
  private var starts = [0, 0, 0]
  private var query = ""
  private var scope = CatalogSearchScope.combined
  private var findID = 0
  private var requestedExact: Data?
  private var probeFinished = false
  private var prefetched = false
  private var moving = false
  private var lastY: CGFloat = 0
  private(set) var applying = false
  private var first = true
  private var refreshDetails: Bool
  private(set) var retained = [Data: Node]()
  private var verified = false

  init(workspace ws: Workspace, refresh: Bool, keepingDetails: Bool = false, send: @escaping CatalogReader.Sender) {
    workspace = ws
    refreshDetails = refresh && !keepingDetails
    prefetched = keepingDetails
    service = CatalogDirectory(ws.profile, database: ws.database, refresh: refresh, send: send)
    let old = ws.selectedDB?.children ?? []
    folders = ["ui.tables", "ui.views", "catalog.unclassified"].map { key in
      let title = L(key)
      return old.first { $0.kind == "group" && $0.title == title } ?? Node(title, "group")
    }
    if keepingDetails {
      // A names-only page may temporarily classify every table as pending.
      // Keep the previous nodes out of that page until their type is verified.
      for tab in ws.tabs where SQL.sameName(tab.dbName, ws.database) {
        if let node = tab.catalogObject { retained[Data(node.title.utf8)] = node }
      }
      for node in ws.nodes.prefix(2).flatMap(\.children) where node.kind == "table" || node.kind == "view" {
        retained[Data(node.title.utf8)] = node
      }
    }
  }

  func start() {
    service.onView = { [weak self] name in
      guard let self, let ws = self.workspace, ws.directory === self else { return }
      for tab in ws.tabs {
        if SQL.sameName(tab.dbName, self.service.database), SQL.sameName(tab.tableName, name),
          !tab.isView
        {
          tab.catalogObject = Node(name, "view")
        }
        if let shape = tab.tableSnapshot?.request.shape,
          SQL.sameName(shape.database, self.service.database), SQL.sameName(shape.table, name)
        {
          self.invalidatePreview(tab)
        }
      }
    }
    service.onProgress = { [weak self] in
      guard let self, let ws = self.workspace, ws.directory === self else { return }
      ws.performFilter(retain: true)
    }
    service.onError = { [weak self] error in
      guard let self, let ws = self.workspace, ws.directory === self else { return }
      self.moving = false
      self.retained.removeAll()
      ws.catalogLoadError = error.localizedDescription
      if self.service.page == nil {
        ws.objectCount = 0
        for folder in ws.nodes.prefix(2) { folder.children = [] }
        ws.renderGroups([], databases: self.databases(ws), retain: false)
      } else if !ws.search.stringValue.isEmpty {
        ws.updateSearchSummary(L("catalog.incomplete"))
      }
      ws.updateCatalogStatus()
    }
    if let app = NSApp.delegate as? App {
      service.onClosing = { [weak app] in app?.pendingCloses += 1 }
      service.onClose = { [weak app] error in
        app?.finishedClose(error == nil ? nil : L("catalog.unconfirmed"))
      }
    }
    service.start()
  }

  func close() {
    findID += 1
    service.close()
  }

  func stop() {
    findID += 1
    moving = false
    retained.removeAll()
    service.stop()
  }

  var hasPartialList: Bool {
    guard let page = service.page else { return service.ready }
    return !page.verified || !query.isEmpty || page.groups.contains { $0.total > $0.names.count }
  }

  /// Search the in-memory catalog window, without resolving a typed name on the server.
  func suggest(_ text: String, valid: @escaping () -> Bool, apply: @escaping ([Node], [Node]) -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      guard let self, valid() else { return }
      service.suggestions(text) { tables, views in
        if valid() { apply(tables, views) }
      }
    }
  }

  private func databases(_ ws: Workspace) -> [Node] {
    if ws.catalogQueryTooLong { return [] }
    if ws.search.stringValue.isEmpty { return ws.databaseNodes }
    guard ws.searchScope != .objects else { return [] }
    return CatalogPolicy.matches(ws.databaseNodes, query: ws.search.stringValue)
  }

  private func selectedObject(_ ws: Workspace) -> String {
    var item = ws.tree.item(atRow: ws.tree.selectedRow) as? Node
    while let parent = item, !["table", "view", "pending"].contains(parent.kind) {
      item = ws.tree.parent(forItem: parent) as? Node
    }
    return item?.title ?? ""
  }

  /// Capture an actual visible object, not just a row number. Newly inserted
  /// names and reclassification can both move its absolute row.
  func viewport(_ ws: Workspace) -> (Node, CGFloat)? {
    let range = ws.tree.rows(in: ws.tree.visibleRect)
    guard range.length > 0, range.location != NSNotFound else { return nil }
    for row in range.location..<NSMaxRange(range) {
      if let node = ws.tree.item(atRow: row) as? Node,
        ["table", "view", "pending"].contains(node.kind)
      {
        return (node, ws.tree.rect(ofRow: row).minY - ws.tree.visibleRect.minY)
      }
    }
    return nil
  }

  func read(retain: Bool) {
    guard let ws = workspace, !ws.composingSearch else { return }
    let text = ws.search.stringValue
    let changed = !SQL.sameName(text, query) || scope != ws.searchScope
    if changed {
      findID += 1
      service.discardSuggestions()
      requestedExact = nil
      probeFinished = false
      query = text
      scope = ws.searchScope
      starts = [0, 0, 0]
      moving = false
    }
    let keep = retain && (!changed || (first && ws.objectCount > 0))
    let onlyDatabases = (scope == .databases && !text.isEmpty) || ws.catalogQueryTooLong
    if !service.ready {
      if !text.isEmpty { ws.renderGroups([], databases: databases(ws), retain: keep) }
      return
    }
    if changed || service.page == nil {
      scheduleExact(immediate: ws.pendingSearchActivation == true)
    }
    let target = text.isEmpty ? ws.revealTable : nil
    let selected = target ?? (keep ? selectedObject(ws) : "")
    let before = target ?? (keep && !moving ? viewport(ws)?.0.title ?? selected : "")
    service.read(
      query: onlyDatabases ? "" : text, starts: starts, anchor: before, selected: selected
    ) {
      [weak self] page in
      guard let self, let ws = self.workspace, ws.directory === self,
        !ws.composingSearch, SQL.sameName(ws.search.stringValue, text), self.scope == ws.searchScope
      else { return }
      // A names-only page would replace an expanded table by a temporary
      // node, losing selection. Keep the previous window for this local
      // refresh only. New searches and explicit navigation still take effect.
      if self.first, keep, !self.retained.isEmpty, !self.moving, ws.pendingSearchActivation == nil,
        !page.verified, !page.finished, page.error == nil, !self.service.stopped {
        ws.updateCatalogStatus()
        return
      }
      self.starts = page.groups.map(\.start)
      if self.first && (page.count > 0 || page.namesReady) {
        self.first = false
        ws.firstBatchMS = Int((ProcessInfo.processInfo.systemUptime - self.started) * 1000)
      }
      if let error = page.error, !self.service.stopped { ws.catalogLoadError = error }
      if page.count > 0 || page.finished || page.namesReady || !keep || ws.objectCount == 0 {
        ws.objectCount = page.count
        ws.renderedCount = page.count
        let newlyVerified = page.verified && !self.verified
        if newlyVerified {
          self.verified = true
          for tab in ws.tabs where SQL.sameName(tab.dbName, self.service.database) { tab.catalogObject = nil }
        }
        self.applying = true
        ws.renderGroups([], databases: self.databases(ws), retain: keep, indexed: page)
        self.lastY = ws.tree.visibleRect.minY
        self.applying = false
        if newlyVerified {
          let previous = self.retained
          self.retained.removeAll()
          for tab in ws.tabs {
            self.bind(tab, previous: previous[Data(tab.tableName.utf8)])
            self.verifyPreview(tab)
          }
        } else if page.finished || page.namesReady {
          self.bindCurrentTab()
        }
      }
      self.moving = false
      ws.updateCatalogStatus()
      if page.finished && !page.verified { self.retained.removeAll() }
      if page.namesReady, page.finished, !self.prefetched, page.error == nil,
        !self.service.stopped
      {
        self.prefetched = true
        ws.prefetchSmallCatalog()
      }
    }
  }

  private func invalidatePreview(_ tab: QueryPane, missing: Bool = false) {
    guard let snapshot = tab.tableSnapshot, !snapshot.request.shape.view,
      snapshot.catalogState != .changed
    else { return }
    tab.tableSnapshot?.catalogState = .changed
    if tab.gridEditing.browsing {
      tab.gridEditing.note(L(missing ? "catalog.missing" : "catalog.objectChanged"), problem: true)
    }
  }

  /// A regular query tab can hold an independent table-data draft. Verify
  /// its original object once against the finished index, even offscreen.
  private func verifyPreview(_ tab: QueryPane) {
    guard let snapshot = tab.tableSnapshot, snapshot.catalogState != .changed,
      !snapshot.request.shape.view, SQL.sameName(snapshot.request.shape.database, service.database)
    else { return }
    let request = snapshot.request
    if service.knownKind(request.shape.table) == "table", snapshot.catalogState == .current { return }
    tab.tableSnapshot?.catalogState = .checking
    tab.gridEditing.update()
    service.lookup(request.shape.table) { [weak self, weak tab] result in
      guard let self, self.workspace?.directory === self, let tab,
        tab.tableSnapshot?.request == request, tab.tableSnapshot?.catalogState == .checking
      else { return }
      switch result {
      case .success("table"):
        tab.tableSnapshot?.catalogState = .current
        tab.refreshTableKeys()
        tab.gridEditing.update()
      case .success(let kind):
        self.invalidatePreview(tab, missing: kind == nil)
      case .failure:
        tab.gridEditing.note(L("catalog.incomplete"), problem: true)
      }
    }
  }

  /// An input pause can mean a complete pasted name. Only one equality probe
  /// per search term is allowed while the initial scan is still incomplete.
  var awaitingExact: Bool {
    guard let ws = workspace, ws.loadMode == "Auto", ws.searchScope != .databases,
      service.busy, service.page?.namesReady != true, service.page?.cached != true,
      CatalogDirectory.validName(ws.search.stringValue)
    else { return false }
    return !SQL.sameName(query, ws.search.stringValue) || !probeFinished
  }

  func scheduleExact(immediate: Bool = false) {
    guard let ws = workspace, !ws.composingSearch, ws.loadMode == "Auto", scope != .databases,
      service.ready, service.busy, !service.stopped, service.page?.namesReady != true,
      service.page?.cached != true, CatalogDirectory.validName(query),
      immediate || query.unicodeScalars.count >= 3,
      requestedExact != Data(query.utf8)
    else { return }
    findID += 1
    let id = findID
    let name = query
    DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0 : 0.32)) { [weak self] in
      guard let self, let ws = self.workspace, id == self.findID, ws.directory === self,
        SQL.sameName(ws.search.stringValue, name), ws.searchScope == self.scope,
        ws.loadMode == "Auto", self.service.busy, self.service.page?.namesReady != true,
        self.service.page?.cached != true,
        !ws.composingSearch
      else { return }
      self.requestedExact = Data(name.utf8)
      self.service.lookup(name, automatic: true) { [weak self] result in
        guard let self, let ws = self.workspace, id == self.findID, ws.directory === self,
          SQL.sameName(ws.search.stringValue, name), ws.searchScope == self.scope,
          !ws.composingSearch, !self.service.stopped, self.service.page?.namesReady != true
        else { return }
        self.probeFinished = true
        if case .success(.some) = result {
          ws.performFilter(retain: true)
        } else if ws.pendingSearchActivation == true {
          ws.performFilter(retain: true)
        }
      }
    }
  }

  func resolve(_ node: Node, automatic: Bool = false, _ action: @escaping () -> Void) {
    guard let ws = workspace, ws.directory === self, node.kind == "pending" else { return }
    service.lookup(node.title, automatic: automatic) { [weak self, weak node] result in
      guard let self, let ws = self.workspace, ws.directory === self, let node,
        ws.tree.row(forItem: node) >= 0
      else { return }
      do {
        guard let kind = try result.get() else { throw PierError(L("catalog.missing")) }
        if node.kind == "pending" {
          node.kind = kind
          ws.tree.reloadItem(node, reloadChildren: false)
          ws.owner?.nativeBar.validateVisibleItems()
        }
        guard node.kind == kind else { return }
        action()
      } catch {
        ws.updateCatalogStatus(error.localizedDescription, failure: true)
      }
    }
  }

  /// A pinned tab can be outside all three windows. Hold the same verified
  /// node for count requests and inspectors until the directory changes.
  func bindCurrentTab() {
    if let tab = workspace?.current { bind(tab) }
  }

  private func bind(_ tab: QueryPane, previous: Node? = nil) {
    guard let ws = workspace, ws.directory === self,
      SQL.sameName(tab.dbName, service.database), !tab.tableName.isEmpty,
      service.ready, !service.stopped
    else { return }
    let table = tab.tableName
    if let visible = ws.nodes.prefix(2).lazy.flatMap(\.children).first(where: {
      SQL.sameName($0.title, table) && ["table", "view"].contains($0.kind)
    }) {
      tab.catalogObject = visible
      return
    }
    guard tab.catalogObject == nil, service.page?.namesReady == true else { return }
    // Off-screen tabs may wait for catalogExact after the visible window
    // is verified. Keep the node reachable by count and DDL notifications.
    let key = Data(table.utf8)
    if let previous { retained[key] = previous }
    service.lookup(table) { [weak self, weak tab] result in
      guard let self, let ws = self.workspace, ws.directory === self else { return }
      if previous != nil { self.retained[key] = nil }
      guard let tab,
        SQL.sameName(tab.dbName, self.service.database), SQL.sameName(tab.tableName, table),
        tab.catalogObject == nil, let kind = try? result.get()
      else { return }
      tab.catalogObject = previous?.kind == kind ? previous : Node(table, kind)
      if ws.current === tab {
        ws.updateRun()
        tab.reconcilePreview()
      }
    }
  }
}

extension CatalogBrowser {
  func makeGroups(_ page: CatalogPage, selected: Node?) -> ([Node], Int) {
    guard let ws = workspace else { return ([], 0) }
    let searching = !query.isEmpty
    var old = [Data: Node]()
    for tab in ws.tabs {
      if let node = tab.catalogObject { old[Data(node.title.utf8)] = node }
    }
    for folder in folders {
      for node in folder.children where node.kind != "edge" {
        old[Data(node.title.utf8)] = node
      }
    }
    if refreshDetails {
      refreshDetails = false
      for node in old.values { node.resetDetails(in: ws.tree) }
      for category in ws.nodes.dropFirst(2) { category.resetDetails(in: ws.tree) }
    }
    func item(_ name: String, kind: String) -> Node {
      let key = Data(name.utf8)
      let resolved = page.verified ? kind : service.knownKind(name) ?? "pending"
      if let previous = retained[key] {
        if previous.kind == resolved { return previous }
        if resolved == "pending" {
          let pending = Node(name, resolved)
          pending.catalogHint = previous.kind
          return pending
        }
      }
      let node = old[key] ?? Node(name, resolved)
      if node.kind != resolved {
        node.resetDetails(in: ws.tree)
        node.kind = resolved
      }
      node.catalogHint = kind
      return node
    }
    var groups = [Node]()
    var count = 0
    var available = [Node]()
    let exact = searching && !page.namesReady && !page.cached ? service.knownKind(query) : nil
    for (i, window) in page.groups.enumerated() {
      let group = folders[i]
      let kind = CatalogPage.kinds[i]
      var names = window.names
      var total = window.total
      if i == 2, exact != nil, window.start == 0 {
        if let index = names.firstIndex(where: { SQL.sameName($0, query) }) {
          names.remove(at: index)
        } else {
          total += 1
        }
        names.insert(query, at: 0)
      }
      count += total
      var children = names.map { item($0, kind: kind) }
      if let pin = window.pin, let selected, SQL.sameName(pin.name, selected.title),
        !children.contains(where: { $0 === selected })
      {
        let retained = item(pin.name, kind: kind)
        if pin.row < window.start {
          children.insert(retained, at: 0)
        } else {
          children.append(retained)
        }
      }
      available += children
      if window.start > 0 {
        children.insert(edge(i, -1, window.start), at: 0)
      }
      let end = window.start + window.names.count
      if end < window.total { children.append(edge(i, 1, window.total - end)) }
      group.children = children
      group.pageStart = window.start
      group.loaded = true
      group.total = total
      let regular = !searching && i < 2 && page.groups[2].total == 0
      if total > 0 || regular { groups.append(group) }
    }
    // These are suggestions for auxiliary pickers. Their typed input is also
    // resolved separately, so objects outside the window remain accessible.
    ws.nodes[0].children = available.filter { !$0.listedAsView }
    ws.nodes[1].children = available.filter { $0.listedAsView }
    if searching && (scope == .databases || ws.catalogQueryTooLong) { return ([], 0) }
    return (groups, count)
  }

  private func edge(_ group: Int, _ direction: Int, _ count: Int) -> Node {
    let node = Node(
      L(direction > 0 ? "catalog.below" : "catalog.above", ["n": String(count)]), "edge")
    node.detail = String(group)
    node.pageStart = direction
    node.loaded = true
    return node
  }

  func move(_ node: Node) {
    guard let ws = workspace, !moving, !applying,
      let i = Int(node.detail), starts.indices.contains(i), let direction = node.pageStart,
      let window = service.page?.groups[i]
    else { return }
    let next = min(
      max(0, window.total - CatalogPolicy.batch),
      max(0, window.start + direction * (CatalogPolicy.batch / 2)))
    guard next != window.start else { return }
    starts[i] = next
    moving = true
    ws.performFilter(retain: true)
  }

  func scrolled() {
    guard let ws = workspace, !moving, !applying, service.ready, !ws.tree.isHidden else { return }
    let rect = ws.tree.visibleRect
    let direction = rect.minY > lastY ? 1 : -1
    guard abs(rect.minY - lastY) >= 1 else { return }
    lastY = rect.minY
    let near = rect.insetBy(dx: 0, dy: -ws.tree.rowHeight * 20)
    for group in folders where ws.tree.isItemExpanded(group) {
      guard let node = direction == 1 ? group.children.last : group.children.first,
        node.kind == "edge", node.pageStart == direction
      else { continue }
      let row = ws.tree.row(forItem: node)
      if row >= 0 && near.intersects(ws.tree.rect(ofRow: row)) {
        move(node)
        break
      }
    }
  }
}

extension Workspace {
  var catalogQueryTooLong: Bool { directory != nil && search.stringValue.utf8.count > 4096 }

  var hasCatalogObjects: Bool {
    (directory?.service.page?.count ?? 0) > 0 || nodes.prefix(2).contains { !$0.children.isEmpty }
  }

  @objc func browserScrolled() { directory?.scrolled() }

  func prefetchSmallCatalog() {
    guard CatalogPolicy.prefetch(loadMode, lite: profile.lite, count: objectCount) else { return }
    #if SQLPIER_UI_TESTS
      if catalogSender != nil || directorySender != nil { return }
    #endif
    let literal = SQL.literal(database, lite: false)
    let revision = schemaRevision
    metadata(
      "SELECT DISTINCT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = \(literal) LIMIT 5000"
    ) { [weak self] cols in
      guard let self, self.loadMode == "Auto", self.schemaRevision == revision else { return }
      self.columnOptions.prefetched = cols.compactMap { $0.first as? String }
    }
  }

  var catalogIncomplete: Bool {
    if searchScope == .databases {
      return databaseReader != nil
        || (!databaseNamesComplete && DatabaseScope.names(profile).isEmpty)
    }
    if searchScope == .combined && databaseReader != nil { return true }
    if catalogInterrupted || catalogLoadError != nil { return true }
    if let directory { return directory.service.page?.namesReady != true }
    return catalogReader != nil || (loadMode == "Manual" && nodes.isEmpty)
  }

  var emptyCatalogMessage: String {
    if catalogQueryTooLong { return L("catalog.shorterQuery") }
    if !catalogIncomplete { return L("browser.noMatch") }
    if catalogInterrupted || catalogLoadError != nil { return L("catalog.incomplete") }
    if loadMode == "Manual" && !catalogBusy { return L("ui.press_f5_to_load_objects") }
    return L("browser.pending")
  }
}
