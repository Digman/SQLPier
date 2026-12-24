import AppKit

final class Node: NSObject {
  let title: String, searchTitle: String
  var kind: String
  var total: Int?, loading = false
  var pageStart: Int?
  var catalogHint: String?
  var listedAsView: Bool { kind == "view" || (kind == "pending" && catalogHint == "view") }
  var expandFields = true, expandIndexes = false
  var detailVersion = 0
  var measurement: TableMeasurement?
  var children = [Node](), loaded = false, detail = "", primary = false
  init(_ s: String, _ k: String) {
    title = s
    kind = k
    searchTitle = s.lowercased()
  }

  func resetDetails(in tree: NSOutlineView) {
    if let fields = children.first(where: { $0.kind == "fields" }) {
      expandFields = tree.isItemExpanded(fields)
      expandIndexes = children.contains { $0.kind == "indexes" && tree.isItemExpanded($0) }
    }
    detailVersion += 1
    loaded = false
    loading = false
    measurement = nil
    children = []
  }
}
final class DatabasePicker: NSPopUpButton {
  weak var workspace: Workspace?
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let workspace, let db = workspace.selectedDB, !db.title.isEmpty else { return nil }
    return workspace.objectMenu(db, picker: true)
  }
}

final class Workspace: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate,
  NSSearchFieldDelegate, NSSplitViewDelegate
{
  private(set) var profile: Object
  weak var owner: MainWindow?
  var tableWrite: SchemaExecution?
  var revealTable: String?
  // The array may already have changed by the time select() runs on close.
  // A modified example belongs to one tab's in-memory session.
  var sampleCatalogSession: String?
  var database: String, tabs = [QueryPane](), index = 0, seq = 0
  var current: QueryPane? { tabs.indices.contains(index) ? tabs[index] : nil }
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
  lazy var counts = TableCounter(self)
  var catalogReader: CatalogReader?
  var directory: CatalogBrowser?
  var catalogInterrupted = false
  var catalogLoadError: String?
  var databaseNames = [String](), databaseNamesComplete = false
  var databaseReader: CatalogReader?, firstBatchMS = 0
  var displayLimits = [CatalogPolicy.batch, CatalogPolicy.batch]
  var objectCount = 0, renderedCount = 0
  var columnOptions = [String]()
  var lastTreeUpdate = Date.distantPast
  var catalogBusy: Bool {
    databaseReader != nil || catalogReader != nil || directory?.service.busy == true
  }
  lazy var metadataOptions = Button("", "slider.horizontal.3", tip: L("catalog.options")) {
    [weak self] in
    self?.showCatalogOptions()
  }
  lazy var loadAction = Button("", "arrow.clockwise", tip: L("ui.refresh")) { [weak self] in
    guard let self else { return }
    if self.catalogBusy { self.cancelLoading() } else { self.refresh() }
  }
  #if SQLPIER_UI_TESTS
    var schemaSender: StartDelivery.Sender?
    var catalogSender: CatalogReader.Sender?
    var directorySender: CatalogReader.Sender?
  #endif
  lazy var addTab = Button("", "plus", tip: L("ui.new_query")) { [weak self] in self?.newTab() }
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
    databases.font = .systemFont(ofSize: 12, weight: .medium)
    databases.addItem(withTitle: database.isEmpty ? L("ui.select_database") : database)
    databases.setAccessibilityLabel(L("ui.database"))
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
    databases.isBordered = true
    databases.controlSize = .small
    databases.font = .systemFont(ofSize: 12, weight: .medium)
    info.stringValue =
      p.lite
      ? (p.str("id") == "demo"
        ? L("ui.sqlite_in_memory_demo")
        : "SQLite   ·   " + URL(fileURLWithPath: p.str("sqlite")).lastPathComponent)
      : "MySQL   ·   " + p.str("host") + ":" + String(p.num("port"))
    info.textColor = p.str("environment") == "Production" ? .systemRed : Design.muted
    info.toolTip = info.stringValue
    info.lineBreakMode = .byTruncatingMiddle
    side.add(sourceLabel, search, treeBox, catalogSpinner, hint, metadataOptions, loadAction)
    right.add(strip, info)
    strip.closeSelected = { [weak self] in self?.closeCurrent() }
    tree.browser = self
    tree.target = self
    tree.action = #selector(focusTree)
    updateSearchSummary()
    right.onResize = { [weak self] in self?.layoutPanels() }
    side.onResize = { [weak self] in self?.layoutPanels() }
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
  func layoutPanels() {
    let w = side.bounds.width
    let h = side.bounds.height
    let r = right.bounds
    let header: CGFloat = sourceLabel.isHidden ? 44 : 64
    search.box(9, h - 36, w - 48, 28)
    metadataOptions.box(w - 35, h - 36, 28, 28)
    sourceLabel.box(9, h - 60, w - 18, 18)
    loadAction.box(w - 32, 0, 28, 27)
    let spinnerY = (loadAction.frame.midY - catalogSpinner.frame.height / 2).rounded()
    catalogSpinner.setFrameOrigin(NSPoint(x: 9, y: spinnerY))
    let hintX: CGFloat = catalogSpinner.isHidden ? 9 : catalogSpinner.frame.maxX + 6
    hint.box(hintX, 5, loadAction.frame.minX - 2 - hintX, 17)
    treeBox.box(0, 28, w, h - header - 28)
    let height = strip.itemHeight
    let space = min(298, r.width - strip.tabWidth - 34)
    info.isHidden = space < 130
    let suffix: CGFloat = info.isHidden ? 0 : space + 26
    info.box(r.width - space - 13, r.height - height + floor((height - 18) / 2), space, 18)
    strip.box(0, r.height - height, r.width - suffix, height)
    current?.box(0, 0, r.width, r.height - height)
    if let owner, owner.active === self, !side.isHidden, w > 0 {
      owner.fitDatabasePicker(sidebar: w)
    }
  }
  func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
    guard let tab = current, tab.gridEditing.browsing else { return true }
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
  func applyPresentation(_ next: Object) -> Bool {
    guard profile.str("id") == next.str("id"),
      profile.num("revision") == next.num("revision"),
      profile.num("viewRevision") < next.num("viewRevision")
    else { return false }
    let changeMode = CatalogPolicy.mode(profile.str("mode")) != CatalogPolicy.mode(next.str("mode"))
    for key in ["name", "mode", "viewRevision"] { profile[key] = next[key] }
    for tab in tabs { tab.syncPresentation(profile) }
    if profile.lite, let server, tree.row(forItem: server) >= 0 {
      tree.reloadItem(server, reloadChildren: false)
    }
    if changeMode { useCatalogMode(next.str("mode")) }
    return true
  }
  func updateRun() { if owner?.active === self { owner?.updateToolbar() } }
  func newTab(sql: String = "", title: String? = nil, draft: Bool = false) {
    seq += 1
    let t = QueryPane(self, title ?? L("ui.query") + String(seq), sql: sql)
    t.changed = draft
    t.editor.options =
      SQL.sameName(current?.dbName, database) ? (current?.editor.options ?? []) : []
    tabs.append(t)
    select(tabs.count - 1)
  }
  func select(_ i: Int) {
    guard tabs.indices.contains(i) else { return }
    for view in right.subviews where view is QueryPane {
      if view !== tabs[i], let tab = view as? QueryPane {
        tab.gridEditing.finishEditor()
        tab.cancelSelectionRead()
        if tab.previewLoading || tab.preview.boxView.isHidden, tab.previewTarget != nil {
          tab.requestNumber += 1
          tab.previewTarget = nil
        }
      }
      view.removeFromSuperview()
    }
    let reloadSample = sampleCatalogSession != (tabs[i].sampleChanged ? tabs[i].session : nil)
    index = i
    counts.cancelIfStale()
    right.addSubview(tabs[i])
    if !SQL.sameName(tabs[i].dbName, database) {
      database = tabs[i].dbName
      selectDatabaseItem(database)
      startBrowser()
    } else if reloadSample {
      startBrowser(force: true)
    }
    directory?.bindCurrentTab()
    strip.populate(
      tabs.enumerated().map { idx, t in
        let b = Button(t.caption, t.tableName.isEmpty ? "doc.text" : "tablecells") { [weak self] in
          self?.select(idx)
        }
        t.tabButton = b
        t.updateTabIcon()
        b.makeContext = { [weak self, weak t] in
          guard let t else { return nil }
          return self?.tabMenu(t)
        }
        return b
      } + [addTab], selected: i)
    needsLayout = true
    updateRun()
    tabs[i].reconcilePreview()
    window?.makeFirstResponder(tabs[i].editor)
  }
  func closeCurrent() {
    guard let t = current else { return }
    if t.running {
      notice(L("ui.stop_the_query_first"))
      return
    }
    guard owner?.canClose([self], only: [t]) == true, current === t else { return }
    t.close()
    t.removeFromSuperview()
    tabs.remove(at: index)
    if tabs.isEmpty { newTab() } else { select(min(index, tabs.count - 1)) }
  }
  func metadata(_ sql: String, item: Node? = nil, _ done: @escaping (Cells) -> Void) {
    let g = refreshID
    let version = item?.detailVersion
    readSchema(sql) { [weak self, weak item] res in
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
        n.children = rows.map { Node(cellText($0[0]), "asset") }
        n.loaded = true
        self.tree.reloadItem(n, reloadChildren: true)
      }
      return
    }
    guard ["view", "table"].contains(n.kind) else { return }
    n.loading = true
    metadata(columnSQL(n.title), item: n) { [weak self, weak n] rows in
      guard let self, let n else { return }
      n.loaded = true
      let fields = Node(L("ui.columns"), "fields")
      fields.loaded = true
      let indexes = Node(L("ui.indexes"), "indexes")
      indexes.detail = n.title
      n.children = n.kind == "table" ? [fields, indexes] : [fields]
      fields.children = rows.map { r in
        let field = Node(cellText(r[0]), "column")
        field.detail = cellText(r[1])
        field.primary = r.count > 3 && cellText(r[3]) == "PRI"
        return field
      }
      self.tree.reloadItem(n, reloadChildren: true)
      if n.expandFields { self.tree.expandItem(fields) }
      if n.expandIndexes && n.kind == "table" { self.tree.expandItem(indexes) }
      self.addColumnOptions(rows)
    }
  }
  func columnSQL(_ table: String) -> String {
    profile.lite
      ? TableShape.sqliteFields(table: table, raw: true)
      : "SHOW COLUMNS FROM " + SQL.qualified(database, table)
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
    if tab.bottom.isHidden {
      tab.bottom.isHidden = false
      tab.divider.adjustSubviews()
    }
    tab.showSection("classic.table_data")
  }

  func openSelected(separate: Bool = false) {
    guard let node = selected else { return }
    if !separate,
      let existing = tabs.firstIndex(where: {
        $0.tableName.utf8.elementsEqual(node.title.utf8)
          && $0.dbName.utf8.elementsEqual(database.utf8)
      }
      )
    {
      select(existing)
      if tabs[existing].fields.isEmpty { readTabFields(tabs[existing]) }
      return
    }
    openTable(
      TableShape(
        database: database, table: node.title, lite: profile.lite, view: node.kind == "view"))
  }

  func openTable(_ shape: TableShape) {
    guard SQL.sameName(database, shape.database), !shape.table.isEmpty else { return }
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
    guard !tab.fetchingFields, SQL.sameName(tab.dbName, database), !tab.tableName.isEmpty else {
      return
    }
    let db = tab.dbName
    let table = tab.tableName
    tab.fetchingFields = true
    RPC.send([
      "op": "query", "id": profile.str("id"), "revision": profile.num("revision"),
      "sql": columnSQL(table),
    ]) { [weak self, weak tab] response in
      guard let self, let tab, self.tabs.contains(where: { $0 === tab }) else { return }
      tab.fetchingFields = false
      guard SQL.sameName(tab.dbName, db), SQL.sameName(tab.tableName, table) else { return }
      do {
        guard let data = try response.get() as? Object, !data.flag("truncated") else {
          throw PierError(L("ui.invalid_result"))
        }
        let rows = data.rows
        tab.fields = rows
        tab.pk = rows.indices.filter { rows[$0].count > 3 && cellText(rows[$0][3]) == "PRI" }
        tab.gridEditing.fieldsReady(tab.grid)
        tab.exportSheet?.receivedFields(tab)
        if SQL.sameName(self.database, db) { self.addColumnOptions(rows) }
      } catch {
        tab.fields = []
        tab.pk = []
        if SQL.sameName(self.database, db) {
          self.updateCatalogStatus(error.localizedDescription, failure: true)
        }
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
    let width = bounds.width
    let left: CGFloat = isField ? 16 : 19
    let ideal =
      ceil((detail.stringValue as NSString).size(withAttributes: [.font: detail.font!]).width) + 6
    let reserved = detail.stringValue.isEmpty ? 0 : min(max(0, width - 65), min(80, ideal))
    detail.alignment = .right
    let textHeight = min(bounds.height, max(17, TextRole.browser.style.lineHeight + 2))
    let y = floor((bounds.height - textHeight) / 2)
    detail.box(width - reserved - 4, y, reserved, textHeight)
    textField?.box(left, y, width - reserved - left - 6, textHeight)
    let side = FieldIcon.side
    imageView?.box(0, floor((bounds.height - side) / 2), side, side)
  }
}

final class BrowserTree: NSOutlineView {
  weak var browser: Workspace?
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
