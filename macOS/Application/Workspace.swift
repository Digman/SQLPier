import AppKit

final class Node: NSObject {
  let title: String, searchTitle: String
  var kind: String
  var total: Int?, loading = false
  var pageStart: Int?
  var catalogHint: String?
  var listedAsView: Bool { kind == "view" || (kind == "pending" && catalogHint == "view") }
  var copyableName: String? {
    switch kind {
    case "database", "table", "view", "pending", "column", "asset": return title.isEmpty ? nil : title
    default: return nil
    }
  }
  var expandFields = true, expandIndexes = false
  var detailVersion = 0
  var columnRows: Cells?
  var measurement: TableMeasurement?
  var children = [Node](), loaded = false, detail = "", primary = false
  init(_ s: String, _ k: String) {
    title = s
    kind = k
    searchTitle = s.lowercased()
  }

  func resetDetails(in tree: NSOutlineView, reuseGroups: Bool = false) {
    if let fields = children.first(where: { $0.kind == "fields" }) {
      expandFields = tree.isItemExpanded(fields)
      expandIndexes = children.contains { $0.kind == "indexes" && tree.isItemExpanded($0) }
    }
    detailVersion += 1
    loaded = false
    loading = false
    if reuseGroups {
      // An index change can also alter SHOW COLUMNS.Key. Keep the visible
      // subtrees and their selection until the new metadata arrives.
      if let indexes = children.first(where: { $0.kind == "indexes" }) {
        let wasEmpty = indexes.loaded && indexes.children.isEmpty
        indexes.detailVersion += 1
        indexes.loaded = false
        indexes.loading = false
        if wasEmpty { tree.reloadItem(indexes) }
      }
    } else {
      measurement = nil
      children = []
    }
  }
}
final class DatabasePicker: NSPopUpButton {
  weak var workspace: Workspace?
  func describe(_ database: String) {
    let caption = database.isEmpty ? L("ui.select_database") : L("browser.current", ["db": database])
    if toolTip != caption {
      toolTip = caption
      setAccessibilityHelp(caption)
    }
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let workspace, let db = workspace.selectedDB, !db.title.isEmpty else { return nil }
    return workspace.objectMenu(db, picker: true)
  }
}

final class Workspace: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate,
  NSSearchFieldDelegate, NSSplitViewDelegate
{
  private(set) var profile: Object
  // Shared by duplicate windows and detached pages, never by a saved profile or a query record.
  var connectionOwner: WorkspaceConnection? {
    didSet {
      if connectionOwner?.superseded == true { configurationUpdated = true; updateConnectionLabel() }
      if connectionOwner == nil && oldValue != nil { SchemaStore.shared.detach(self) }
    }
  }
  private(set) var configurationUpdated = false
  weak var owner: MainWindow?
  weak var connectionButton: Button?
  var tableWrite: SchemaExecution?
  var revealTable: String?
  // The array may already have changed by the time select() runs on close.
  // A modified example belongs to one tab's in-memory session.
  var sampleCatalogSession: String?
  var database: String, seq = 0
  var workPages = [WorkPage]()
  weak var selectedPage: WorkPage?
  var recentPages = [MainWindow.SavedTab]()
  let split = NSSplitView(), side = Panel(Design.surface), right = Panel(Design.tabBand)
  let databases = DatabasePicker(), search = NSSearchField(), tree = BrowserTree(), strip = Strip()
  var server: Node?, selectedDB: Node?
  var databaseNodes = [Node](), databaseLimit = CatalogPolicy.batch
  var searchScope = CatalogSearchScope.combined, searchReady = false
  var pendingSearchActivation: Bool?
  var nodes = [Node](), visible = [Node](), refreshID = 0, filterID = 0
  lazy var treeBox = scrollPane(tree)
  let catalogSpinner = NSProgressIndicator()
  let hint = label("", 11), info = label("", 11, .medium)
  let sourceLabel = label("", 11, .medium)
  var inspector: Structure?, copyID = 0
  var firstTree = true
  var loadMode: String
  let previewReads = PreviewReadQueue()
  var infoNeedsVerification = false
  var schemaRevision = 0
  lazy var counts = TableCounter(self)
  var catalogReader: CatalogReader?
  var tableListID = 0
  var directory: CatalogBrowser?
  var catalogInterrupted = false
  var catalogLoadError: String?
  var databaseNames = [String](), databaseNamesComplete = false
  var databaseReader: CatalogReader?, firstBatchMS = 0
  var displayLimits = [CatalogPolicy.batch, CatalogPolicy.batch]
  var objectCount = 0, renderedCount = 0
  var columnOptions = CatalogColumns()
  var lastTreeUpdate = Date.distantPast
  var catalogBusy: Bool {
    databaseReader != nil || catalogReader != nil || directory?.service.busy == true
  }
  lazy var createTableButton = ToolButton(sidebar: "ui.create_table") { [weak self] in
    guard let self, let owner = self.owner else { return }
    owner.selectFocus(self)
    guard owner.active === self, owner.permits("ui.create_table") else { return }
    self.designTable()
  }
  func updateCreateTable() {
    let enabled = !database.isEmpty && !profile.flag("readonly") && tableWrite == nil
      && current.map { !$0.closedSession && !$0.sessionLost && !$0.running && !$0.pendingStart
        && !$0.missingReceipt && $0.rowCheck == nil } == true
    createTableButton.isEnabled = enabled
    let title = database.isEmpty ? L("ui.choose_a_database") : profile.flag("readonly")
      ? L("ui.read_only_profile") : enabled ? L("design.createHere", ["database": database]) : L("design.unavailable")
    Shortcuts.shared.hints.watch(createTableButton, title: title, ids: enabled ? ["ui.create_table"] : [])
  }
  lazy var metadataOptions = ToolButton(sidebar: "catalog.options") { [weak self] in
    self?.showCatalogOptions()
  }
  lazy var loadAction = Button(icon: "arrow.clockwise", tip: L("ui.refresh")) { [weak self] in
    guard let self else { return }
    if self.catalogBusy { self.cancelLoading() } else { self.refresh() }
  }
  #if SQLPIER_UI_TESTS
    var schemaSender: StartDelivery.Sender?
    var catalogSender: CatalogReader.Sender?
    var directorySender: CatalogReader.Sender?
  #endif
  lazy var addTab = Button("", "plus", tip: L("ui.new_query"), shortcut: "ui.new_query") { [weak self] in self?.newTab() }
  init(_ p: Object, owner: MainWindow, restore: Bool = false) {
    profile = p
    database = p.lite ? "main" : p.str("database")
    loadMode = CatalogPolicy.mode(p.str("mode"))
    self.owner = owner
    super.init(frame: NSRect(x: 0, y: 0, width: 1100, height: 670))
    split.frame = bounds
    split.isVertical = true
    split.dividerStyle = .thin
    let inset = Design.size("sidebar", "width", 246)
    side.box(0, 0, inset, 670)
    right.box(inset + 1, 0, 1099 - inset, 670)
    split.addArrangedSubview(side)
    split.addArrangedSubview(right)
    split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
    split.delegate = self
    add(split)
    databases.target = self
    databases.workspace = self
    databases.action = #selector(changeDB)
    databases.isBordered = true
    databases.controlSize = .small
    databases.font = .systemFont(ofSize: InterfaceType.body, weight: .medium)
    databases.cell?.lineBreakMode = .byTruncatingMiddle
    databases.addItem(withTitle: database.isEmpty ? L("ui.select_database") : database)
    databases.setAccessibilityLabel(L("ui.database"))
    databases.setAccessibilityIdentifier("ui.database")
    databases.describe(database)
    search.delegate = self
    configureSearch()
    tree.headerView = nil
    tree.style = .inset
    tree.rowSizeStyle = .custom
    tree.rowHeight = Preferences.treeHeight
    tree.indentationPerLevel = 13
    tree.indentationMarkerFollowsCell = true
    tree.backgroundColor = .clear
    tree.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    let col = NSTableColumn(identifier: .init("Object"))
    col.width = 200
    tree.addTableColumn(col)
    tree.outlineTableColumn = col
    tree.delegate = self
    tree.dataSource = self
    tree.target = self
    tree.doubleAction = #selector(activateObjectRow)
    tree.setAccessibilityLabel(L("ui.database_objects"))
    treeBox.drawsBackground = false
    treeBox.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(browserScrolled), name: NSView.boundsDidChangeNotification,
      object: treeBox.contentView)
    catalogSpinner.style = .spinning
    catalogSpinner.controlSize = .small
    catalogSpinner.isIndeterminate = true
    catalogSpinner.isDisplayedWhenStopped = false
    catalogSpinner.isHidden = true
    catalogSpinner.sizeToFit()
    catalogSpinner.setAccessibilityLabel(L("ui.loading_2"))
    hint.textColor = Design.muted
    sourceLabel.textColor = Design.muted
    info.alignment = .right
    tree.intercellSpacing = NSSize(width: 0, height: 1)
    search.focusRingType = .exterior
    search.bezelStyle = .roundedBezel
    info.lineBreakMode = .byTruncatingTail
    updateConnectionLabel()
    side.add(sourceLabel, search, treeBox, catalogSpinner, hint, createTableButton, metadataOptions, loadAction)
    right.add(strip, info)
    strip.closeTab = { [weak self] button in
      guard let page = (button as? WorkPageButton)?.page else { return }
      self?.closePage(page)
    }
    tree.browser = self
    tree.target = self
    tree.action = #selector(focusTree)
    updateSearchSummary()
    right.onResize = { [weak self] in self?.layoutPanels() }
    side.onResize = { [weak self] in self?.layoutPanels() }
    SchemaStore.shared.attach(self)
    if restore { return }
    let demo = p.str("id") == "demo"
    newTab(
      sql: demo
        ? "SELECT\n    id, customer, region,\n    amount, status, details\nFROM orders\nORDER BY id DESC\nLIMIT 100;"
        : "")
    startBrowser()
    if demo, let current { current.runSQL(current.editor.string) }
  }
  required init?(coder: NSCoder) { fatalError() }
  func splitView(
    _ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
    ofSubviewAt dividerIndex: Int
  ) -> CGFloat { sidebarMinimum }
  func splitView(
    _ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
    ofSubviewAt dividerIndex: Int
  ) -> CGFloat { max(sidebarMinimum, bounds.width - 440) }
  var sidebarMinimum: CGFloat { Design.size("sidebar", "min", 186) }
  override func layout() {
    super.layout()
    if split.frame != bounds {
      split.frame = bounds
      split.adjustSubviews()
    }
    layoutPanels()
  }
  var connectionTitle: String {
    let name = profile.str("name")
    if configurationUpdated { return L("profiles.updated") + " · " + name }
    return profile.isQuick ? L("quick.badge") + " · " + name : name
  }
  var connectionDetail: String {
    if profile.lite {
      return profile.str("id") == "demo" ? L("ui.sqlite_in_memory_demo")
        : "SQLite · " + URL(fileURLWithPath: profile.str("sqlite")).lastPathComponent
    }
    return "MySQL · " + profile.str("host") + ":" + String(profile.num("port"))
  }

  func updateConnectionLabel() {
    let production = profile.str("environment") == "Production"
    let splitName = owner?.peer == nil ? "" : connectionTitle
    info.stringValue = [production ? L("profile.production") : "", splitName]
      .filter { !$0.isEmpty }.joined(separator: " · ")
    info.textColor = production ? Design.environmentColor("Production") : Design.muted
    info.toolTip = info.stringValue.isEmpty ? nil : info.stringValue
    info.setAccessibilityLabel(info.stringValue)
  }

  func layoutPanels() {
    let w = side.bounds.width
    let h = side.bounds.height
    let r = right.bounds
    let pad = DialogActions.gap, edge = ToolbarGeometry.button
    let header = pad * 2 + edge + (sourceLabel.isHidden ? 0 : 20)
    metadataOptions.iconBox(w - pad - edge, h - pad - edge)
    createTableButton.iconBox(metadataOptions.frame.minX - edge - DialogActions.iconGap, metadataOptions.frame.minY)
    search.box(pad, metadataOptions.frame.minY, createTableButton.frame.minX - pad - DialogActions.iconGap, edge)
    sourceLabel.box(pad, h - header + 4, w - 2 * pad, 18)
    loadAction.iconBox(w - pad - edge, 0)
    let spinnerY = (loadAction.frame.midY - catalogSpinner.frame.height / 2).rounded()
    catalogSpinner.setFrameOrigin(NSPoint(x: pad, y: spinnerY))
    let hintX = catalogSpinner.isHidden ? pad : catalogSpinner.frame.maxX + 6
    let hintHeight = ceil(hint.intrinsicContentSize.height)
    hint.box(hintX, (edge - hintHeight) / 2, loadAction.frame.minX - 2 - hintX, hintHeight)
    treeBox.box(0, edge, w, h - header - edge)
    let height = strip.itemHeight
    let space = min(max(30, ceil(info.intrinsicContentSize.width) + 4), 176, floor(r.width * 0.36))
    info.isHidden = info.stringValue.isEmpty || space < 30
    let suffix: CGFloat = info.isHidden ? 0 : space + 26
    info.box(r.width - space - 13, r.height - height + floor((height - 18) / 2), space, 18)
    strip.box(0, r.height - height, r.width - suffix, height)
    selectedPage?.content.box(0, 0, r.width, r.height - height)
    if let owner, owner.active === self, !side.isHidden, w > 0 {
      owner.fitDatabasePicker(sidebar: w)
    }
  }
  func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
    guard activeTool == nil, let tab = current, !tab.isTablePage, tab.gridEditing.browsing else { return true }
    return tab.gridEditing.canLeave()
  }
  func outlineViewSelectionDidChange(_ notification: Notification) {
    // A catalog refresh can clear and immediately restore the same node.
    // Wait for selection restoration before querying the new preview.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.counts.cancelIfStale()
      if let node = self.tree.item(atRow: self.tree.selectedRow) as? Node, node.kind == "pending" {
        self.directory?.resolve(node, automatic: true) { [weak self, weak node] in
          guard let self, let node, self.selected === node else { return }
          self.current?.reconcilePreview()
        }
        return
      }
      self.current?.reconcilePreview()
    }
  }
  @objc func focusTree() {
    guard tree.selectedRow >= 0, let view = tree.item(atRow: tree.selectedRow) as? Node else {
      return
    }
    if view.kind == "edge" {
      directory?.move(view)
    } else if view.kind == "more" {
      moreObjects(view)
    } else if view.kind == "database" {
      if search.stringValue.isEmpty { useDatabase(view.title) }
    } else {
      current?.reconcilePreview()
    }
    owner?.nativeBar.validateVisibleItems()
  }
  func markUpdated(_ next: Object) -> Bool {
    guard !configurationUpdated, profile.str("id") == next.str("id"),
      profile.num("revision") < next.num("revision") else { return false }
    configurationUpdated = true
    connectionOwner?.superseded = true
    updateConnectionLabel()
    needsLayout = true
    return true
  }
  func applyPresentation(_ next: Object) -> Bool {
    guard profile.str("id") == next.str("id"),
      profile.num("revision") == next.num("revision"),
      profile.num("viewRevision") < next.num("viewRevision")
    else { return false }
    let changeMode = CatalogPolicy.mode(profile.str("mode")) != CatalogPolicy.mode(next.str("mode"))
    for key in ["name", "mode", "environment", "viewRevision"] { profile[key] = next[key] }
    updateConnectionLabel()
    needsLayout = true
    for tab in tabs { tab.syncPresentation(profile) }
    if profile.lite, let server, tree.row(forItem: server) >= 0 {
      tree.reloadItem(server, reloadChildren: false)
    }
    if changeMode {
      // Saving preferences (including a library refresh in another window) must not open a connection.
      if CatalogPolicy.mode(next.str("mode")) == "Auto" {
        loadMode = "Auto"
        updateCatalogStatus()
      } else {
        useCatalogMode(next.str("mode"))
      }
    }
    return true
  }
  func updateRun() {
    if owner?.active === self { owner?.updateToolbar() } else { updateCreateTable() }
  }
  func newTab(sql: String = "", title: String? = nil, draft: Bool = false) {
    seq += 1
    let t = QueryPane(self, title ?? L("ui.query") + String(seq), sql: sql)
    t.changed = draft
    t.editor.options =
      SQL.sameName(current?.dbName, database) ? (current?.editor.options ?? []) : []
    let page = WorkPage(t)
    workPages.append(page)
    display(page)
  }
  func metadata(_ sql: String, item: Node? = nil, _ done: @escaping (Cells) -> Void) {
    // 手写 SQL 修改示例后，首次展开的节点也属于该标签的私有会话。
    if item != nil, hasLocalSample { sampleCatalogSession = current?.session }
    let g = refreshID
    let version = item?.detailVersion
    let apply: SchemaStore.Reply = { [weak self, weak item] res in
      guard let self, self.refreshID == g, item?.detailVersion == version else { return }
      item?.loading = false
      switch res {
      case .success(let data):
        guard let d = data as? Object else { return }
        done(d.rows)
        if d.flag("truncated") { self.hint.stringValue = L("ui.first_50_000_items") }
      case .failure(let e):
        self.hint.stringValue = e.localizedDescription
        self.hint.toolTip = e.localizedDescription
      }
    }
    let valid = { [weak item] in item?.detailVersion == version }
    if let item, item.kind == "indexes",
      SchemaStore.shared.reuseIndexNames(in: self, table: item.detail, valid: valid, receive: apply) { return }
    if let item, item.kind == "table" || item.kind == "view" {
      let shape = TableShape(database: database, table: item.title, lite: profile.lite, view: item.kind == "view")
      readPart(.columns, shape: shape, sql: sql, valid: valid, apply)
    } else { readSchema(sql, apply) }
  }
  func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
    (item as? Node)?.children.count ?? visible.count
  }
  func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
    ((item as? Node)?.children ?? visible)[index]
  }
  func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
    guard let n = item as? Node else { return false }
    return !["column", "asset", "more", "edge"].contains(n.kind)
      && (!n.loaded || !n.children.isEmpty)
  }
  func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
    let id = NSUserInterfaceItemIdentifier("ObjectRow")
    let row = outlineView.makeView(withIdentifier: id, owner: self) as? SidebarRow ?? SidebarRow()
    row.identifier = id
    return row
  }
  func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any)
    -> NSView?
  {
    guard let n = item as? Node else { return nil }
    let id = NSUserInterfaceItemIdentifier("Tree")
    let cell =
      outlineView.makeView(withIdentifier: id, owner: self) as? SchemaCell
      ?? SchemaCell(frame: .init(x: 0, y: 0, width: 190, height: 25))
    if cell.textField == nil {
      cell.identifier = id
      let icon = NSImageView()
      icon.setAccessibilityElement(false)
      let title = label("")
      icon.imageScaling = .scaleProportionallyDown
      icon.imageAlignment = .alignCenter
      title.box(24, 4, 165, 20)
      title.autoresizingMask = [.width]
      cell.add(icon, title, cell.detail)
      cell.textField = title
      cell.imageView = icon
    }
    let group = ["group", "category", "fields", "indexes"].contains(n.kind)
    let title = n.kind == "server" && profile.lite ? "SQLite · " + profile.str("name") : n.title
    cell.textField?.stringValue = title
    cell.textField?.setAccessibilityLabel(n.primary ? title + " · " + L("index.primary") : title)
    cell.useFont(strong: group || n === selectedDB || n.kind == "server")
    cell.isField = n.kind == "column"
    let showCount = group && (n.loaded || n.total != nil || !n.children.isEmpty)
    cell.detail.stringValue =
      cell.isField ? n.detail : showCount ? String(n.total ?? n.children.count) : ""
    cell.toolTip = title + "  " + n.detail
    cell.detail.toolTip = nil
    if n.kind == "table" || n.kind == "view" { counts.label(n, in: cell) }
    cell.needsLayout = true
    cell.imageView?.isHidden = false
    var symbol = n.kind == "view" ? "eye" : "tablecells"
    if group { symbol = "folder" }
    if n.kind == "database" { symbol = "cylinder.split.1x2.fill" }
    if n.kind == "server" { symbol = "server.rack" }
    if n.kind == "asset" { symbol = "doc.text" }
    if n.kind == "more" { symbol = "plus.circle" }
    if n.kind == "edge" { symbol = n.pageStart == 1 ? "chevron.down" : "chevron.up" }
    if n.kind == "pending" {
      symbol = n.listedAsView ? "eye" : n.catalogHint == "table" ? "tablecells" : "square.grid.2x2"
      cell.toolTip = L("catalog.verify")
    }
    if n.kind == "noMatch" { symbol = "magnifyingglass" }
    if n.kind == "column" {
      cell.imageView?.image = FieldIcon.type(n.detail, primary: n.primary).browserImage
    } else {
      cell.imageView?.image = NSImage(
        systemSymbolName: symbol, accessibilityDescription: title)?
        .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
    }
    cell.setColors(
      title: n.kind == "column"
        ? Design.muted : n.kind == "more" ? Design.accent : group ? Design.text : Design.glyph,
      icon: n.primary
        ? Design.number
        : n.kind == "column" ? Design.muted : n.kind == "database" ? Design.positive : Design.accent
    )
    return cell
  }
  private func updateFolderIcon(_ notification: Notification, expanded: Bool) {
    guard let node = notification.userInfo?["NSObject"] as? Node,
      ["group", "category", "fields", "indexes"].contains(node.kind)
    else { return }
    let row = tree.row(forItem: node)
    guard row >= 0,
      let cell = tree.view(atColumn: 0, row: row, makeIfNecessary: false) as? SchemaCell
    else { return }
    cell.imageView?.contentTintColor = expanded ? Design.accent : Design.muted
  }
  func outlineViewItemDidExpand(_ notification: Notification) {
    updateFolderIcon(notification, expanded: true)
  }
  func outlineViewItemDidCollapse(_ notification: Notification) {
    updateFolderIcon(notification, expanded: false)
  }

  func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
    guard let node = item as? Node, node.kind == "pending" else { return true }
    directory?.resolve(node) { [weak self, weak node] in
      if let self, let node { self.tree.expandItem(node) }
    }
    return false
  }

  func outlineViewItemWillExpand(_ notification: Notification) {
    guard let n = notification.userInfo?["NSObject"] as? Node else { return }
    requestChildren(n)
  }

  func requestChildren(_ n: Node) {
    guard !n.loaded, !n.loading else { return }
    if n.kind == "pending" {
      directory?.resolve(n) { [weak self, weak n] in
        guard let self, let n, self.tree.isItemExpanded(n) else { return }
        self.requestChildren(n)
      }
      return
    }
    let lit = SQL.literal(database, lite: profile.lite)
    if n.kind == "category" || n.kind == "indexes" {
      let sql: String
      switch n.detail {
      case "ui.triggers":
        sql =
          profile.lite
          ? "SELECT name FROM sqlite_schema WHERE type='trigger'"
          : "SELECT TRIGGER_NAME FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA=" + lit
      case "classic.events":
        sql = "SELECT EVENT_NAME FROM information_schema.`EVENTS` WHERE EVENT_SCHEMA=" + lit
      case "classic.methods", "classic.functions":
        sql =
          "SELECT ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA=" + lit
          + " AND ROUTINE_TYPE='" + (n.detail == "classic.methods" ? "PROCEDURE" : "FUNCTION") + "'"
      default:
        sql =
          profile.lite
          ? "SELECT name FROM pragma_index_list(" + SQL.literal(n.detail, lite: true) + ")"
          : "SELECT DISTINCT INDEX_NAME FROM information_schema.STATISTICS WHERE TABLE_SCHEMA="
            + lit + " AND TABLE_NAME=" + SQL.literal(n.detail, lite: false)
      }
      n.loading = true
      metadata(sql, item: n) { [weak self, weak n] rows in
        guard let self, let n else { return }
        let names = rows.compactMap { $0.first.map(cellText) }
        n.loaded = true
        if n.kind == "indexes", !names.isEmpty, n.children.map(\.title).elementsEqual(names, by: SQL.sameName) { return }
        let selected = self.selectedDetail(in: n)
        n.children = names.map { Node($0, "asset") }
        self.tree.reloadItem(n, reloadChildren: true)
        self.restoreDetail(selected, in: n)
      }
      return
    }
    guard ["view", "table"].contains(n.kind) else { return }
    n.loading = true
    metadata(columnSQL(n.title), item: n) { [weak self, weak n, weak tab = current] rows in
      guard let self, let n, !rows.isEmpty, rows.allSatisfy({ $0.count >= 2 }) else { return }
      let selected = self.selectedDetail(in: n)
      n.loaded = true
      let existing = n.children.first { $0.kind == "fields" }
      let fields = existing ?? Node(L("ui.columns"), "fields")
      if let indexes = n.children.first(where: { $0.kind == "indexes" }), self.tree.isItemExpanded(indexes) {
        self.requestChildren(indexes)
      }
      if let tab, self.sharesColumnOptions(with: tab) {
        self.columnOptions.replace(rows.compactMap { $0.first as? String }, for: n.title)
      }
      if let previous = fields.columnRows, SchemaStore.sameRows(previous, rows) { return }
      fields.loaded = true
      fields.columnRows = rows
      if fields.children.elementsEqual(rows, by: { SQL.sameName($0.title, cellText($1[0])) }) {
        for (field, row) in zip(fields.children, rows) {
          let detail = cellText(row[1]), primary = row.count > 3 && cellText(row[3]) == "PRI"
          guard !SQL.sameName(field.detail, detail) || field.primary != primary else { continue }
          field.detail = detail
          field.primary = primary
          self.tree.reloadItem(field)
        }
        return
      }
      fields.children = rows.map { r in
        let field = Node(cellText(r[0]), "column")
        field.detail = cellText(r[1])
        field.primary = r.count > 3 && cellText(r[3]) == "PRI"
        return field
      }
      if existing != nil {
        self.tree.reloadItem(fields, reloadChildren: true)
      } else {
        let indexes = Node(L("ui.indexes"), "indexes")
        indexes.detail = n.title
        n.children = n.kind == "table" ? [fields, indexes] : [fields]
        self.tree.reloadItem(n, reloadChildren: true)
        if n.expandFields { self.tree.expandItem(fields) }
        if n.expandIndexes && n.kind == "table" { self.tree.expandItem(indexes) }
      }
      self.restoreDetail(selected, in: n)
    }
  }
  private func selectedDetail(in node: Node) -> Node? {
    guard let item = tree.item(atRow: tree.selectedRow) as? Node, let parent = tree.parent(forItem: item) as? Node
    else { return nil }
    return parent === node || tree.parent(forItem: parent) as? Node === node ? item : nil
  }

  private func restoreDetail(_ selected: Node?, in node: Node) {
    guard let selected else { return }
    let candidates = node.children + node.children.flatMap(\.children)
    let child = candidates.first { $0.kind == selected.kind && SQL.sameName($0.title, selected.title) }
    let row = tree.row(forItem: child ?? node)
    if row >= 0 { tree.selectRowIndexes([row], byExtendingSelection: false) }
  }
  func columnSQL(_ table: String) -> String {
    TableShape(database: database, table: table, lite: profile.lite, view: false).editFieldsSQL
  }
  var selected: Node? {
    guard tree.selectedRow >= 0, let n = tree.item(atRow: tree.selectedRow) as? Node,
      ["table", "view"].contains(n.kind)
    else { return nil }
    return n
  }
  @objc func activateObjectRow() {
    // A double-click on whitespace must not reopen a previously selected table.
    let alternate = NSApp.currentEvent?.modifierFlags.contains(.option) == true
    activateObject(at: tree.clickedRow, insertName: Preferences.insertName != alternate)
  }

  func toggleGroup(_ node: Node) {
    if tree.isItemExpanded(node) {
      tree.collapseItem(node)
    } else if tree.isExpandable(node) {
      tree.expandItem(node)
    }
  }

  func activateObject(at row: Int, insertName: Bool = false) {
    guard row >= 0, row < tree.numberOfRows, let item = tree.item(atRow: row) as? Node else {
      return
    }
    if row != tree.selectedRow { tree.selectRowIndexes([row], byExtendingSelection: false) }
    if insertName && ["column", "view", "table", "pending", "asset"].contains(item.kind),
      current?.acceptsEditorCommands == true,
      let editor = current?.editor
    {
      editor.insertText(SQL.ident(item.title), replacementRange: editor.selectedRange())
      window?.makeFirstResponder(editor)
      return
    }
    switch item.kind {
    case "server", "group", "category", "fields", "indexes": toggleGroup(item)
    case "database":
      if item === selectedDB && search.stringValue.isEmpty {
        toggleGroup(item)
      } else {
        useDatabase(item.title)
      }
    case "more": moreObjects(item)
    case "edge": directory?.move(item)
    case "pending":
      guard let origin = current else { return }
      directory?.resolve(item) { [weak self, weak item, weak origin] in
        guard let self, let item, let origin, self.current === origin,
          self.owner?.active === self, self.selected === item
        else { return }
        self.browseSelection()
      }
    case "table", "view": browseSelection()
    case "column": showStructure(0, preselect: item.title)
    case "asset":
      guard let parent = tree.parent(forItem: item) as? Node else { return }
      if parent.kind == "indexes" {
        showStructure(1, preselect: item.title)
      } else if let kind = objectKind(parent), let type = StoredObject.Kind(rawValue: kind) {
        presentObject(type, mode: .source)
      }
    default: break
    }
  }

  var canBrowseSelection: Bool {
    guard selected != nil, let tab = current else { return false }
    return !tab.pendingStart && !tab.running && !tab.pageLoading && !tab.closedSession
  }
  func browseSelection() {
    guard canBrowseSelection, let tab = current else { return }
    if tab.isTablePage || activeTool != nil {
      openSelected()
      return
    }
    showTableData(in: tab)
  }

  private func showTableData(in tab: QueryPane) {
    if tab.bottom.isHidden {
      tab.bottom.isHidden = false
      tab.divider.adjustSubviews()
    }
    tab.showSection("classic.table_data")
    if tab.mode == "classic.table_data" && !tab.gridEditing.pending { owner?.focus(.output) }
  }

  func openSelected(separate: Bool = false) {
    guard let node = selected else { return }
    if !separate, !hasLocalSample,
      let existing = tabs.firstIndex(where: {
        $0.isTablePage && $0.tableName.utf8.elementsEqual(node.title.utf8)
          && $0.dbName.utf8.elementsEqual(database.utf8)
      }
      )
    {
      select(existing)
      return
    }
    openTable(
      TableShape(
        database: database, table: node.title, lite: profile.lite, view: node.kind == "view"))
  }

  private var hasLocalSample: Bool {
    profile.str("id") == "demo" && current?.sampleChanged == true
  }

  /// The example lives only inside the originating lease. A new tab would
  /// silently recreate the seed data, dropping all changes from its view.
  private func browseLocalSample(_ shape: TableShape) {
    guard let tab = current, let page = page(for: tab), tab.canReadSample,
      tab.sampleReads.isEmpty, !tab.pageLoading, tab.gridEditing.canLeave() else {
      notice(L("tableChange.busy"))
      return
    }
    if !tab.isTablePage, !shape.view, !SQL.sameName(tab.browserShape?.target, shape.target),
      nodes.first?.children.contains(where: {
        $0.kind == "table" && SQL.sameName($0.title, shape.table)
      }) == true {
      search.stringValue = ""
      revealTable = shape.table
      performFilter()
    }
    guard tab.browserShape?.view == shape.view, SQL.sameName(tab.browserShape?.target, shape.target) else {
      notice(L("work.sampleSession"))
      return
    }
    if selectedPage !== page { display(page) }
    guard current === tab, SQL.sameName(tab.browserShape?.target, shape.target) else {
      notice(L("work.sampleSession"))
      return
    }
    showTableData(in: tab)
  }

  func openTable(_ shape: TableShape) {
    guard SQL.sameName(database, shape.database), !shape.table.isEmpty, shape.lite == profile.lite else {
      return
    }
    if hasLocalSample {
      browseLocalSample(shape)
      return
    }
    let tab = QueryPane(self, shape.table, sql: "")
    tab.bindTable(shape)
    let page = WorkPage(tab)
    workPages.append(page)
    display(page)
  }

  /// An explicit query keeps the original typed result and bulk operations.
  /// Opening a regular data page never creates or executes an editor script.
  func openTableResult(_ shape: TableShape) {
    guard SQL.sameName(database, shape.database), !shape.table.isEmpty else { return }
    guard !hasLocalSample else {
      notice(L("work.sampleSession"))
      return
    }
    let sql = "SELECT * FROM " + shape.target + " LIMIT 1000;"
    newTab(sql: sql, title: shape.table)
    guard let tab = current else { return }
    tab.tableName = shape.table
    tab.dbName = database
    tab.isView = shape.view
    directory?.bindCurrentTab()
    readTabFields(tab)
    tab.runSQL(sql, table: true)
  }

  /// This request belongs to a table tab and remains valid when the browser
  /// switches databases or cancels its list of names.
  func readTabFields(_ tab: QueryPane) {
    guard current === tab, activeTool == nil, !tab.fetchingFields,
      SQL.sameName(tab.dbName, database), !tab.tableName.isEmpty else { return }
    let shape = TableShape(database: database, table: tab.tableName, lite: tab.profile.lite, view: tab.isView)
    let state = TablePreview.Keys.reading(UUID())
    tab.resultKeys = state
    tab.readTableFields(shape, in: self, current: { [weak tab] in tab?.resultKeys == state }) {
      [weak self, weak tab] rows, _, unique, issue in
      guard let self, let tab, tab.resultKeys == state else { return }
      tab.resultKeys = .current
      guard !tab.closedSession, !tab.sessionLost, self.tabs.contains(where: { $0 === tab }),
        SQL.sameName(tab.dbName, shape.database), SQL.sameName(tab.tableName, shape.table) else { return }
      tab.fields = rows
      tab.pk = unique.isEmpty ? RowKey.primary(rows) : unique
      tab.gridEditing.fieldsReady(tab.grid)
      tab.exportSheet?.receivedFields(tab)
      guard SQL.sameName(self.database, shape.database) else { return }
      if let issue { self.updateCatalogStatus(issue, failure: true) }
      if !rows.isEmpty, self.sharesColumnOptions(with: tab) {
        self.columnOptions.replace(rows.compactMap { $0.first as? String }, for: shape.table)
      }
    }
  }
}

final class SchemaCell: NSTableCellView {
  let detail = label("", 11)
  var isField = false
  private var titleColor = Design.text, iconColor = Design.accent
  var isStrong = false
  var rowSelected = false {
    didSet {
      if rowSelected != oldValue {
        applyColors()
        useFont(strong: isStrong)
      }
    }
  }

  override var backgroundStyle: NSView.BackgroundStyle {
    didSet { applyColors() }
  }

  func setColors(title: NSColor, icon: NSColor) {
    titleColor = title
    iconColor = icon
    applyColors()
  }

  private func applyColors() {
    let selected = backgroundStyle == .emphasized
    let foreground = NSColor.alternateSelectedControlTextColor
    textField?.textColor = selected ? foreground : rowSelected ? Design.accent : titleColor
    detail.textColor = selected ? foreground : rowSelected ? Design.accent : Design.muted
    imageView?.contentTintColor = selected ? foreground : rowSelected ? Design.accent : iconColor
  }

  override func layout() {
    super.layout()
    // An inset outline can lay a cell out past the trailing edge of its clip view.
    let clip = enclosingScrollView?.contentView
    let rightEdge = clip.map { convert($0.bounds, from: $0).maxX } ?? bounds.maxX
    let width = max(0, min(bounds.maxX, rightEdge) - bounds.minX)
    let left: CGFloat = isField ? 16 : 19
    // Right-aligned label cells need padding on both sides of the alignment rect.
    let trailing: CGFloat = 10, gap: CGFloat = 6
    let ideal = ceil(detail.intrinsicContentSize.width) + 6
    let minimumTitle = max(48, TextRole.browser.font.pointSize * 4)
    let available = width - left - minimumTitle - trailing - gap
    let reserved = detail.stringValue.isEmpty || available < min(ideal, 30)
      ? 0 : min(available, 132, ideal)
    detail.alignment = .right
    let textHeight = min(bounds.height, ceil(textField?.intrinsicContentSize.height ?? TextRole.browser.style.lineHeight))
    let detailHeight = min(bounds.height, ceil(detail.intrinsicContentSize.height))
    detail.box(width - reserved - trailing, bounds.midY - detailHeight / 2, reserved, detailHeight)
    textField?.box(left, bounds.midY - textHeight / 2, width - reserved - left - (reserved > 0 ? trailing + gap : 4), textHeight)
    let side = FieldIcon.side
    imageView?.box(0, floor((bounds.height - side) / 2), side, side)
  }
}

final class BrowserTree: NSOutlineView {
  #if SQLPIER_UI_TESTS
    private(set) var fullReloads = 0
    override func reloadData() {
      fullReloads += 1
      super.reloadData()
    }
  #endif
  weak var browser: Workspace?
  lazy var namePasteboard = NSPasteboard.general
  private var copyTarget: Node? {
    guard let browser, browser.owner?.active === browser, window?.firstResponder === self,
      window?.attachedSheet == nil, !isHiddenOrHasHiddenAncestor, selectedRow >= 0
    else { return nil }
    return item(atRow: selectedRow) as? Node
  }
  override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
    if item.action == #selector(copyObjectName(_:)) { return copyTarget?.copyableName != nil }
    return super.validateUserInterfaceItem(item)
  }
  @objc(copy:) func copyObjectName(_ sender: Any?) {
    if let node = copyTarget { copyName(of: node) }
  }
  func copyName(of node: Node) {
    if let name = node.copyableName { QueryPane.publishText(name, to: namePasteboard) }
  }

  override func keyDown(with event: NSEvent) {
    if [36, 76].contains(event.keyCode),
      event.modifierFlags.intersection([.control, .command, .shift]).isEmpty
    {
      if !event.isARepeat {
        browser?.activateObject(at: selectedRow, insertName: event.modifierFlags.contains(.option))
      }
      return
    }
    super.keyDown(with: event)
  }
  override func menu(for event: NSEvent) -> NSMenu? {
    let target = row(at: convert(event.locationInWindow, from: nil))
    if target >= 0 { selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false) }
    browser?.owner?.selectFocus(self)
    return browser?.objectMenu(target >= 0 ? item(atRow: target) as? Node : nil)
  }
}
