import AppKit

extension MainWindow {
  func compareStructures() {
    guard let window, window.attachedSheet == nil else { return }
    if let comparison { comparison.panel.displayTool(); return }
    let sources = workspaces
    guard sources.contains(where: \.hasCatalogObjects) else {
      notice(L("design.unknown"))
      return
    }
    let sheet = ComparisonSheet(self, sources: sources)
    comparison = sheet
    sheet.panel.present(in: self, for: tab, retaining: sheet, page: .comparison, cancel: { [weak sheet] in sheet?.close() }) { [weak self] _ in
      self?.comparison?.invalidate()
      self?.comparison = nil
    }
    sheet.load()
  }
}

final class ComparePanel: ToolPanel {
  weak var comparison: ComparisonSheet?
  override func cancelOperation(_ sender: Any?) { comparison?.close() }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard let sheet = comparison else { return super.performKeyEquivalent(with: event) }
    let chord = Chord(event)
    if chord == Chord("w", .command) { sheet.close(); return true }
    if Shortcuts.shared.matches("ui.find", chord), sheet.canFind {
      sheet.focusSearch()
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

/// One combo box serves as a virtual list. AppKit asks for the names currently
/// visible, even when the object tree contains tens of thousands of tables.
final class ComparisonSource: NSObject, NSComboBoxDataSource, NSComboBoxDelegate {
  let sources: [Workspace]
  private var databases: [String]
  let name = label("", 11, .medium)
  let workspace = popup([])
  let table = NSComboBox()
  var onChange: (() -> Void)?
  var onTyping: (() -> Void)?
  private var tables = [Node](), views = [Node]()
  private var selecting = false
  private var suggestionID = 0
  private var composing: Bool { (table.currentEditor() as? NSTextView)?.hasMarkedText() == true }
  var scope: Workspace { sources[workspace.indexOfSelectedItem] }
  var count: Int { tables.count + views.count }
  var nodes: [Node] { tables.isEmpty ? views : tables }
  var shape: TableShape? {
    guard databases.indices.contains(workspace.indexOfSelectedItem),
      SQL.sameName(scope.database, databases[workspace.indexOfSelectedItem])
    else { return nil }
    let input = table.stringValue
    if let service = scope.directory?.service {
      let kind = service.knownKind(input)
      guard kind == "view" || kind == "table" else { return nil }
      return TableShape(database: scope.database, table: input, lite: false, view: kind == "view")
    }
    let view = views.contains { SQL.sameName($0.title, input) }
    guard view || tables.contains(where: { SQL.sameName($0.title, input) }) else { return nil }
    return TableShape(database: scope.database, table: input, lite: scope.profile.lite, view: view)
  }
  init(_ title: String, _ sources: [Workspace]) {
    self.sources = sources
    databases = sources.map(\.database)
    super.init()
    name.stringValue = title
    name.textColor = Design.muted
    for (idx, ws) in sources.enumerated() {
      workspace.addItem(withTitle: "\(idx+1)  \(ws.profile.str("name"))  /  \(ws.database)")
    }
    workspace.target = self
    workspace.action = #selector(pickWorkspace)
    workspace.setAccessibilityLabel(title + " · " + L("diff.source"))
    table.usesDataSource = true
    table.dataSource = self
    table.delegate = self
    table.target = self
    table.action = #selector(pickTable)
    table.completes = true
    table.font = .systemFont(ofSize: 12, weight: .medium)
    table.numberOfVisibleItems = 14
    table.placeholderString = L("diff.name")
    table.setAccessibilityLabel(title + " · " + L("diff.name"))
  }
  func refreshList() {
    suggestionID += 1
    let previous = table.stringValue
    let nested = selecting
    selecting = true
    defer { selecting = nested }
    for (index, source) in sources.enumerated()
    where databases[index].isEmpty && !source.database.isEmpty {
      databases[index] = source.database
      workspace.item(at: index)?.title =
        "\(index+1)  \(source.profile.str("name"))  /  \(source.database)"
    }
    let groups = scope.nodes
    tables = groups.first?.children ?? []
    views = groups.dropFirst().first?.children ?? []
    table.reloadData()
    table.stringValue = previous
  }
  func select(_ index: Int, preferred: String? = nil) {
    let nested = selecting
    selecting = true
    defer { selecting = nested }
    workspace.selectItem(at: index)
    refreshList()
    table.stringValue = preferred ?? ""
    if shape == nil && (scope.directory == nil || table.stringValue.isEmpty) {
      table.stringValue = nodes.first?.title ?? ""
    }
    workspace.toolTip = workspace.titleOfSelectedItem
  }
  @objc func pickWorkspace() {
    select(workspace.indexOfSelectedItem, preferred: table.stringValue)
    onChange?()
  }
  @objc func pickTable() {
    guard !selecting, !composing else { return }
    suggestionID += 1
    onChange?()
  }
  func controlTextDidChange(_ obj: Notification) {
    guard !selecting else { return }
    suggestionID += 1
    guard !composing else { return }
    onTyping?()
    guard let directory = scope.directory else { return }
    let query = table.stringValue, ticket = suggestionID
    directory.suggest(query, valid: { [weak self, weak directory] in
      guard let self, let directory, self.scope.directory === directory else { return false }
      return self.suggestionID == ticket && !self.composing && SQL.sameName(self.table.stringValue, query)
    }) { [weak self] tables, views in
      guard let self else { return }
      self.selecting = true
      self.tables = tables
      self.views = views
      self.table.reloadData()
      self.selecting = false
    }
  }
  func comboBoxSelectionDidChange(_ obj: Notification) {
    guard !selecting, !composing,
      let value = comboBox(table, objectValueForItemAt: table.indexOfSelectedItem) as? String
    else { return }
    suggestionID += 1
    table.stringValue = value
    onChange?()
  }
  func numberOfItems(in comboBox: NSComboBox) -> Int { count }
  func comboBox(_ comboBox: NSComboBox, objectValueForItemAt index: Int) -> Any? {
    guard (0..<count).contains(index) else { return nil }
    return index < tables.count ? tables[index].title : views[index - tables.count].title
  }
  func comboBox(_ comboBox: NSComboBox, indexOfItemWithStringValue string: String) -> Int {
    if let n = tables.firstIndex(where: { SQL.sameName($0.title, string) }) { return n }
    if let n = views.firstIndex(where: { SQL.sameName($0.title, string) }) {
      return tables.count + n
    }
    return NSNotFound
  }
  func comboBox(_ comboBox: NSComboBox, completedString string: String) -> String? {
    guard !composing, !string.isEmpty else { return nil }
    let prefix = string.lowercased()
    return tables.first { $0.searchTitle.hasPrefix(prefix) }?.title
      ?? views.first { $0.searchTitle.hasPrefix(prefix) }?.title
  }
  func layout(_ x: CGFloat, _ width: CGFloat) {
    name.box(x + 3, 43, width - 6, 18)
    let scopeWidth = (width * 0.51).rounded()
    workspace.box(x, 8, scopeWidth, 30)
    table.box(x + scopeWidth + 6, 11, width - scopeWidth - 8, 25)
  }
}

private struct ComparisonEndpoint {
  let workspace: Workspace
  let id: String
  let version: Int
  let shape: TableShape
  init?(_ picker: ComparisonSource) {
    guard let selection = picker.shape else { return nil }
    workspace = picker.scope
    id = workspace.profile.str("id")
    version = workspace.profile.num("revision")
    shape = selection
  }
  func current(_ owner: MainWindow, _ picker: ComparisonSource) -> Bool {
    owner.workspaces.contains(where: { $0 === workspace }) && picker.scope === workspace
      && workspace.profile.str("id") == id && workspace.profile.num("revision") == version
      && SQL.sameName(workspace.database, shape.database)
      && SQL.sameName(picker.table.stringValue, shape.table)
      && picker.shape?.view == shape.view
  }
  var label: String { workspace.profile.str("name") + " / " + shape.target }
}

final class ComparisonSheet: NSObject, NSTableViewDataSource, NSTableViewDelegate,
  NSSearchFieldDelegate
{
  weak var owner: MainWindow?
  let left, right: ComparisonSource
  let root = Panel(Design.canvas)
  let panel = ComparePanel(
    contentRect: NSRect(x: 0, y: 0, width: 1004, height: 640), styleMask: [.titled, .resizable],
    backing: .buffered, defer: false)
  let header = Panel(Design.surface), strip = Panel(.windowBackgroundColor),
    footer = Panel(.windowBackgroundColor)
  let status = label("", 11, .medium), count = label("", 11), empty = label("", 13, .medium)
  let pages = NSSegmentedControl(
    labels: SchemaSection.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
  let filter = popup([])
  let search = NSSearchField()
  let list = NSTableView(), attributes = NSTableView()
  lazy var listBox = scrollPane(list, horizontal: false)
  lazy var detailBox = scrollPane(attributes, horizontal: false)
  let summary = Panel(Design.surface), detailTitle = label("", 12, .semibold), hint = label("", 11)
  let divider = Panel(Design.rule)
  let originals = [NSTextView(), NSTextView()]
  lazy var originalBoxes = originals.map { scrollPane($0, horizontal: false) }
  lazy var swap = Button(icon: "arrow.left.arrow.right", tip: L("diff.swap")) { [weak self] in
    self?.swapSides()
  }
  lazy var refresh = Button(icon: "arrow.clockwise", tip: L("diff.auto")) { [weak self] in
    self?.load()
  }
  lazy var sync = NSButton(title: L("sync.preview"), target: self, action: #selector(previewSync))
  private var preparingSync = false
  lazy var copy = NSButton(title: L("diff.copy"), target: self, action: #selector(copyRows))
  lazy var copyLeft = NSButton(
    title: L("diff.leftDDL"), target: self, action: #selector(copySource))
  lazy var copyRight = NSButton(
    title: L("diff.rightDDL"), target: self, action: #selector(copySource))
  lazy var done = NSButton(title: L("ui.close"), target: self, action: #selector(close))
  private(set) var all = [SchemaDelta](), visible = [SchemaDelta](), details = [ComparedProperty]()
  private(set) var loaded = false, loading = false
  private var endpoints = [ComparisonEndpoint]()
  private var snapshots = [SchemaSnapshot?](repeating: nil, count: 2)
  private var readers = [CatalogReader]()
  private var revision = 0
  var section: SchemaSection { SchemaSection(rawValue: pages.selectedSegment) ?? .columns }
  private var isDDL: Bool { section == .ddl }

  init(_ owner: MainWindow, sources: [Workspace]) {
    self.owner = owner
    left = ComparisonSource(L("design.left"), sources)
    right = ComparisonSource(L("design.right"), sources)
    super.init()
    let available = sources.indices.filter { sources[$0].hasCatalogObjects }
    let first = available.first(where: { sources[$0] === owner.active }) ?? available.first ?? 0
    left.select(first, preferred: sources[first].shape?.table)
    let key = left.table.stringValue
    let alternate = sources.indices.first { idx in
      idx != first
        && sources[idx].nodes.prefix(2).contains { group in
          group.children.contains { SQL.sameName($0.title, key) }
        }
    }
    if let alternate {
      right.select(alternate, preferred: key)
    } else {
      let other = sources[first].nodes.prefix(2).lazy.compactMap {
        $0.children.first { $0.title != key }?.title
      }.first
      right.select(
        other == nil ? available.first(where: { $0 != first }) ?? first : first, preferred: other)
    }
    panel.contentMinSize = NSSize(width: 838, height: 484)
    panel.title = L("diff.title")
    panel.isReleasedWhenClosed = false
    panel.comparison = self
    panel.contentView = root
    prepare()
    root.onResize = { [weak self] in self?.layout() }
    layout()
  }
  private func prepare() {
    header.edges = .minYEdge
    strip.edges = .minYEdge
    summary.edges = .maxYEdge
    footer.edges = .maxYEdge
    root.add(header, strip, listBox, summary, detailBox, footer, empty, divider)
    for side in [left, right] {
      header.add(side.name, side.workspace, side.table)
      side.onChange = { [weak self] in self?.change() }
      side.onTyping = { [weak self] in self?.pending() }
    }
    header.add(swap)
    pages.selectedSegment = 0
    pages.segmentStyle = .rounded
    pages.target = self
    pages.action = #selector(changePage)
    pages.setAccessibilityLabel(L("diff.title"))
    filter.addItems(
      withTitles: [L("diff.changes"), L("diff.all")]
        + SchemaStatus.filters.map(\.title))
    filter.target = self
    filter.action = #selector(filterRows)
    filter.setAccessibilityLabel(L("diff.status"))
    search.placeholderString = L("diff.search")
    Shortcuts.shared.hints.watch(search, title: L("diff.search"), ids: ["ui.find"])
    search.delegate = self
    search.setAccessibilityLabel(L("diff.search"))
    search.sendsSearchStringImmediately = true
    strip.add(pages, count, filter, search, refresh, copyLeft, copyRight)
    count.textColor = Design.muted
    count.alignment = .right
    status.textColor = Design.muted
    empty.textColor = Design.muted
    empty.alignment = .center
    hint.textColor = Design.muted
    hint.alignment = .right
    summary.add(detailTitle, hint)
    list.allowsMultipleSelection = true
    sync.toolTip = L("sync.schemaHint")
    footer.add(status, sync, copy, done)
    for button in [copyLeft, copyRight, sync, copy, done] { button.bezelStyle = .rounded }
    done.useLocalKey("\u{1b}")
    done.refreshLocalHint(Chord("w", .command))
    Shortcuts.shared.hints.watch(refresh, title: L("diff.auto"), ids: [Shortcuts.refreshView])
    copy.toolTip = L("diff.copyHint")
    configure(
      list,
      [L("diff.status"), L("ui.name"), L("design.left"), L("design.right"), L("diff.changeFields")])
    configure(attributes, [L("diff.property"), L("design.left"), L("design.right")])
    attributes.doubleAction = #selector(showLongText)
    attributes.target = self
    for i in originals.indices {
      let text = originals[i]
      text.isEditable = false
      text.isSelectable = true
      text.isRichText = false
      text.isVerticallyResizable = true
      text.isHorizontallyResizable = false
      text.autoresizingMask = [.width]
      text.textContainer?.widthTracksTextView = true
      text.textContainerInset = NSSize(width: 10, height: 11)
      text.backgroundColor = Design.canvas
      text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
      text.textColor = Design.text
      text.setAccessibilityLabel(i == 0 ? L("design.left") : L("design.right"))
      root.add(originalBoxes[i])
    }
  }
  private func configure(_ table: NSTableView, _ labels: [String]) {
    table.style = .fullWidth
    table.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 25))
    table.usesAlternatingRowBackgroundColors = true
    table.allowsColumnReordering = false
    table.allowsColumnResizing = true
    table.allowsEmptySelection = true
    table.intercellSpacing = NSSize(width: 0, height: 1)
    table.rowHeight = table === list ? 27 : 23
    table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    for (idx, title) in labels.enumerated() {
      let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(idx)))
      col.headerCell = ColumnTitle(textCell: title)
      col.title = title
      col.minWidth = 56
      col.isEditable = false
      table.addTableColumn(col)
    }
    table.delegate = self
    table.dataSource = self
  }

  private var expanded = false
  lazy var back = NSButton(title: L("diff.back"), target: self, action: #selector(closeDetails))
  private var showingText: Bool { isDDL || expanded }
  var canFind: Bool {
    !showingText && !search.isHiddenOrHasHiddenAncestor
      && (search.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
  }
  func focusSearch() {
    guard canFind, panel.focus(search) else { return }
    search.currentEditor()?.selectAll(nil)
  }
  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let content = h - 68 - 44 - 47
    header.box(0, h - 68, w, 68)
    let width = (w - 82) / 2
    left.layout(14, width)
    right.layout(w / 2 + 27, width)
    swap.iconBox(w / 2 - 14, 10)
    strip.box(0, h - 112, w, 44)
    let segmentWidth = min(418, max(326, pages.intrinsicContentSize.width + 8))
    pages.box(13, 7, segmentWidth, 30)
    let countX = pages.frame.maxX + 6
    // Allow two 50,000-row metadata lists to differ completely at the minimum window size.
    let compact = ceil(("100000/100000" as NSString).size(withAttributes: [.font: count.font ?? NSFont.systemFont(ofSize: 11)]).width) + 8
    filter.box(max(w - 376, countX + compact + 8), 7, 130, 30)
    count.box(countX, 13, filter.frame.minX - 8 - countX, 18)
    updateCount()
    let start = filter.frame.maxX + 9
    search.box(start, 9, w - 56 - start, 26)
    refresh.iconBox(w - DialogActions.inset - ToolbarGeometry.button, 8)
    copyRight.box(refresh.frame.minX - DialogActions.gap - 140, 6, 140, 32)
    copyLeft.box(copyRight.frame.minX - DialogActions.gap - 140, 6, 140, 32)
    let requested = CGFloat(min(12, max(5, details.count)) * 24 + 26)
    let split = max(116, min(requested, content - (visible.count > 4 ? 178 : 123)))
    let row = list.selectedRow
    let keepVisible = row >= 0 && list.visibleRect.intersects(list.rect(ofRow: row))
    listBox.box(0, 47 + split + 30, w, content - split - 30)
    if keepVisible { list.scrollRowToVisible(row) }
    empty.box(34, listBox.frame.midY - 15, w - 68, 22)
    summary.box(0, 47 + split, w, 30)
    detailTitle.box(16, 6, w * 0.48, 18)
    hint.box(w * 0.49, 6, w * 0.51 - 16, 18)
    detailBox.box(0, 47, w, split)
    footer.box(0, 0, w, 47)
    let edge = DialogActions(width: w, centerY: 24).trailing([(sync, 156), (copy, 136), (done, 98)])
    back.frame = copy.frame
    status.box(16, 14, edge - 16 - DialogActions.gap, 19)
    divider.box(w / 2, 47, 1, content)
    for i in originals.indices {
      let box = originalBoxes[i]
      box.box(i == 0 ? 0 : w / 2 + 1, 47, w / 2 - 1, content)
      originals[i].frame.size.width = box.contentSize.width
    }
    let free = w - 148
    sizeColumns(list, [116, free * 0.205, free * 0.275, free * 0.275])
    sizeColumns(attributes, [max(160, w * 0.26), w * 0.355])
  }

  private func sizeColumns(_ table: NSTableView, _ widths: [CGFloat]) {
    var used: CGFloat = 0
    for (j, col) in table.tableColumns.enumerated() {
      col.width = j < widths.count ? widths[j].rounded() : max(56, root.bounds.width - used - 15)
      used += col.width
    }
  }

  private func updateVisibility() {
    for control: NSView in [listBox, detailBox, summary, search, filter, count] {
      control.isHidden = showingText
    }
    for box in originalBoxes { box.isHidden = !showingText || !loaded }
    divider.isHidden = !showingText || !loaded
    copyLeft.isHidden = !isDDL
    copyRight.isHidden = !isDDL
    copyLeft.isEnabled = loaded
    copyRight.isEnabled = loaded
    sync.isHidden = showingText || (section != .columns && section != .indexes)
    sync.isEnabled = canSync
    copy.isHidden = showingText
    if back.superview == nil { footer.add(back) }
    back.isHidden = !expanded
    copy.isEnabled = loaded && !visible.isEmpty
    empty.isHidden = loaded && (showingText || !visible.isEmpty)
  }

  private func reset() {
    invalidate()
    expanded = false
    loaded = false
    all = []
    visible = []
    details = []
    snapshots = [nil, nil]
    endpoints = []
    for view in originals { view.string = "" }
    list.reloadData()
    attributes.reloadData()
    detailTitle.stringValue = L("diff.details")
    hint.stringValue = ""
    updateCount()
    status.textColor = Design.muted
    status.stringValue = ""
    status.toolTip = nil
    updateVisibility()
  }
  func invalidate() {
    revision += 1
    preparingSync = false
    loading = false
    readers.forEach { $0.cancel() }
    readers.removeAll()
  }
  private func valid() -> Bool {
    guard let owner, endpoints.count == 2, owner.comparison === self else { return false }
    return endpoints[0].current(owner, left) && endpoints[1].current(owner, right)
  }
  private func fail(_ text: String) {
    reset()
    empty.stringValue = L("diff.unavailable")
    status.stringValue = text
    status.toolTip = text
    status.textColor = .systemRed
  }
  private func pending() {
    guard !valid() else { return }
    reset()
    empty.stringValue = L("diff.choose")
  }
  private func change() {
    if !valid() || (!loaded && !loading) { load() }
  }
  @objc func changePage() {
    search.stringValue = ""
    filter.selectItem(at: 0)
    load()
  }
  func swapSides() {
    if preparingSync { invalidate() }
    let a = left.workspace.indexOfSelectedItem
    let b = right.workspace.indexOfSelectedItem
    let x = left.table.stringValue
    let y = right.table.stringValue
    let ready = loaded && valid()
    left.select(b, preferred: y)
    right.select(a, preferred: x)
    if ready {
      endpoints.swapAt(0, 1)
      snapshots.swapAt(0, 1)
      expanded = false
      present()
    } else {
      load()
    }
  }
  func load() {
    reset()
    left.refreshList()
    right.refreshList()
    for picker in [left, right] where picker.shape == nil {
      let name = picker.table.stringValue
      guard let directory = picker.scope.directory, directory.service.ready,
        SQL.sameName(picker.scope.database, directory.service.database),
        CatalogDirectory.validName(name), directory.service.knownKind(name) == nil
      else { continue }
      let token = revision
      loading = true
      empty.stringValue = L("diff.read")
      directory.service.lookup(name) { [weak self, weak picker, weak directory] result in
        guard let self, self.revision == token, let picker, let directory,
          picker.scope.directory === directory, SQL.sameName(picker.table.stringValue, name)
        else { return }
        switch result {
        case .success(.some): self.load()
        case .success(nil): self.fail(L("catalog.missing"))
        case .failure(let error): self.fail(error.localizedDescription)
        }
      }
      return
    }
    guard let a = ComparisonEndpoint(left), let b = ComparisonEndpoint(right) else {
      empty.stringValue = L("diff.choose")
      return
    }
    endpoints = [a, b]
    guard valid() else {
      fail(L("structure.changed"))
      return
    }
    loading = true
    empty.stringValue = L("diff.read")
    status.stringValue = L("design.diffNote")
    let token = revision
    let section = section
    for (side, source) in endpoints.enumerated() {
      guard token == revision else { return }
      if side == 1 && sameSource { break }
      guard let sql = section.query(source.shape) else {
        snapshots[side] = try? SchemaSnapshot(entries: [])
        present()
        continue
      }
      if source.id == "demo", source.workspace.current?.sampleChanged == true {
        source.workspace.readSchema(sql, from: TableTarget(source.workspace)) { [weak self] reply in
          guard let self, self.revision == token, self.valid() else { return }
          do {
            guard let object = try reply.get() as? Object, !object.flag("truncated") else {
              throw PierError(L("structure.fail"))
            }
            self.snapshots[side] = try SchemaSnapshot(section, shape: source.shape,
              columns: object.columns, rows: object.rows)
            self.present()
          } catch { self.fail(error.localizedDescription) }
        }
        continue
      }
      readSection(sql, side: side, includeExpression: true)
    }
  }

  private func readSection(_ sql: String, side: Int, includeExpression: Bool) {
    let source = endpoints[side], token = revision, section = section
    let task = source.workspace.readerForCatalog(sql: sql, database: source.shape.database)
    readers.append(task)
    var rows = Cells()
    task.start { [weak self, weak task] batch, finished, error in
      guard let self, let task, token == self.revision else { return }
      guard self.valid() else {
        self.fail(L("structure.changed"))
        return
      }
      do {
        if let error {
          if includeExpression, rows.isEmpty, batch.isEmpty,
            section.canOmitExpression(error, shape: source.shape),
            let basic = section.query(source.shape, includeExpression: false)
          {
            self.readSection(basic, side: side, includeExpression: false)
            return
          }
          throw error
        }
        rows.append(contentsOf: batch)
        guard finished else { return }
        self.snapshots[side] = try SchemaSnapshot(
          section, shape: source.shape, columns: task.headers, rows: rows)
        self.present()
      } catch {
        self.fail((side == 0 ? L("design.left") : L("design.right")) + " · " + error.localizedDescription)
      }
    }
  }
  private var sameSource: Bool {
    guard let owner, endpoints.count == 2 else { return false }
    return endpoints[0].current(owner, right)
  }
  private func present() {
    if sameSource { snapshots[1] = snapshots[0] }
    guard let a = snapshots[0], let b = snapshots[1] else { return }
    guard valid() else {
      fail(L("structure.changed"))
      return
    }
    loaded = true
    loading = false
    readers.removeAll()
    left.table.toolTip = endpoints[0].label
    right.table.toolTip = endpoints[1].label
    if isDDL {
      showText([a.ddl, b.ddl])
      status.stringValue = L("diff.ddlNote")
      updateVisibility()
    } else {
      all = SchemaDelta.align(a, b)
      if !all.isEmpty && all.allSatisfy({ $0.status == .same }) { filter.selectItem(at: 1) }
      filterRows()
    }
  }
  func controlTextDidChange(_ obj: Notification) {
    if (search.currentEditor() as? NSTextView)?.hasMarkedText() != true { filterRows() }
  }
  private func updateCount() {
    let full = loaded && !isDDL ? L("diff.count", ["shown": String(visible.count), "total": String(all.count)]) : ""
    count.toolTip = full.isEmpty ? nil : full
    count.stringValue = full
    if !full.isEmpty && count.intrinsicContentSize.width > count.frame.width {
      count.stringValue = "\(visible.count)/\(all.count)"
    }
  }
  @objc func filterRows() {
    guard loaded && !isDDL else { return }
    let selected = visible.indices.contains(list.selectedRow) ? visible[list.selectedRow].name : nil
    let kind = filter.indexOfSelectedItem
    let kinds = SchemaStatus.filters
    let term = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    visible = all.filter { item in
      let keep =
        kind == 1
        || (kind == 0
          ? item.status != .same
          : kinds.indices.contains(kind - 2) && kinds[kind - 2] == item.status)
      return keep && item.matches(term)
    }
    let counts = Dictionary(grouping: all, by: \.status).mapValues(\.count)
    let noChanges = (counts[.same] ?? 0) == all.count
    let info = kinds.compactMap { kind in
      counts[kind].map { L("diff.part", ["name": kind.title, "count": String($0)]) }
    }.joined(separator: "      ")
    updateCount()
    status.stringValue = all.isEmpty ? L("diff.empty") : noChanges ? L("diff.identical") : info
    status.toolTip = status.stringValue
    status.textColor = noChanges && !all.isEmpty ? Design.positive : Design.muted
    empty.stringValue =
      all.isEmpty
      ? L("diff.empty") : (kind == 0 && noChanges ? L("diff.identical") : L("diff.noMatches"))
    copy.title = L(kind == 0 ? "diff.copy" : "diff.copyTable")
    list.reloadData()
    if visible.isEmpty {
      list.deselectAll(nil)
    } else {
      let index = visible.firstIndex(where: { SQL.sameName(selected, $0.name) }) ?? 0
      list.selectRowIndexes([index], byExtendingSelection: false)
      list.scrollRowToVisible(index)
    }
    selectDetails()
    updateVisibility()
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    if notification.object as? NSTableView === list { selectDetails() }
  }
  private func selectDetails() {
    sync.isEnabled = canSync
    guard visible.indices.contains(list.selectedRow) else {
      details = []
      attributes.reloadData()
      detailTitle.stringValue = L("diff.details")
      hint.stringValue = ""
      return
    }
    let row = visible[list.selectedRow]
    let previous = details.count
    details = row.details
    if previous != details.count { layout() }
    detailTitle.stringValue = row.name + " · " + row.status.title
    detailTitle.toolTip = detailTitle.stringValue
    hint.stringValue = L("diff.detailHint")
    attributes.reloadData()
    attributes.deselectAll(nil)
    attributes.scrollRowToVisible(details.firstIndex(where: \.changed) ?? 0)
  }
  private var selectedChanges: [SchemaDelta] {
    list.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
  }

  private var canSync: Bool {
    guard !preparingSync, loaded, valid(), let first = endpoints.first, let last = endpoints.last,
      !last.workspace.profile.flag("readonly"), last.id != "demo", !first.shape.view, !last.shape.view,
      first.shape.lite == last.shape.lite else { return false }
    return SchemaSync.accepts(section, changes: selectedChanges, lite: last.shape.lite)
  }

  @objc private func previewSync() {
    guard canSync, let a = snapshots[0], let b = snapshots[1] else { return }
    let source = endpoints[0], target = endpoints[1], token = revision, page = section
    let changes = selectedChanges
    preparingSync = true
    sync.isEnabled = false
    let show: (Result<Any, Error>) -> Void = { [weak self] response in
      guard let self, token == self.revision else { return }
      self.preparingSync = false
      self.sync.isEnabled = self.canSync
      guard self.valid(), self.section == page,
        self.selectedChanges.map({ Data($0.name.utf8) }) == changes.map({ Data($0.name.utf8) }) else { return }
      do {
        var definition = ""
        if page == .columns {
          guard let data = try response.get() as? Object else { throw PierError(L("structure.fail")) }
          definition = try source.shape.definition(data)
        }
        let plan = try SchemaSync.plan(section: page, changes: changes,
          target: target.shape, from: a, to: b, ddl: definition)
        plan.review(in: target.workspace, target: target.label, schema: true) {
          token == self.revision && self.valid() && !target.workspace.profile.flag("readonly")
        }
      } catch { notice(L("sync.title"), error.localizedDescription) }
    }
    if page == .columns {
      source.workspace.readSchema(source.shape.query(4), from: TableTarget(source.workspace), show)
    } else { show(.success(Object())) }
  }

  @objc private func copyRows() {
    guard loaded, valid(), !visible.isEmpty else { return }
    clipboard(SchemaDelta.report(visible, left: endpoints[0].label, right: endpoints[1].label))
    status.stringValue = L("diff.copied")
  }
  @objc private func copySource(_ sender: NSButton) {
    guard loaded, valid(), isDDL, let value = snapshots[sender === copyLeft ? 0 : 1]?.ddl else {
      return
    }
    clipboard(value)
    status.stringValue = L("diff.copied")
  }
  @objc private func showLongText() {
    let row = attributes.clickedRow
    guard details.indices.contains(row), valid() else { return }
    let value = details[row]
    expanded = true
    showText([value.left?.display ?? "—", value.right?.display ?? "—"])
    status.stringValue = detailTitle.stringValue + "   /   " + value.name
    updateVisibility()
  }
  @objc private func closeDetails() {
    expanded = false
    filterRows()
  }
  private func showText(_ strings: [String]) {
    for (i, source) in strings.enumerated() {
      let text = originals[i]
      text.string = source
      text.scrollToBeginningOfDocument(nil)
    }
  }
  @objc func close() {
    if expanded {
      closeDetails()
      return
    }
    invalidate()
    panel.finishTool()
  }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int {
    tableView === list ? visible.count : details.count
  }
  func tableView(_ table: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard let col = tableColumn, let index = Int(col.identifier.rawValue) else { return nil }
    let cell =
      (table.makeView(withIdentifier: col.identifier, owner: self) as? ComparisonCell)
      ?? ComparisonCell(col.identifier)
    if table === list {
      guard visible.indices.contains(row) else { return nil }
      let value = visible[row]
      let color: NSColor
      let icon: String
      switch value.status {
      case .unverified:
        color = .systemOrange
        icon = "questionmark.circle"
      case .added:
        color = Design.positive
        icon = "plus.circle.fill"
      case .removed:
        color = Design.number
        icon = "minus.circle.fill"
      case .changed:
        color = Design.accent
        icon = "pencil.circle.fill"
      case .same:
        color = Design.muted
        icon = "equal.circle"
      case .moved:
        color = Design.accent
        icon = "arrow.up.arrow.down.circle.fill"
      }
      switch index {
      case 0: cell.set(value.status.title, color: color, icon: icon, emphasis: true)
      case 1: cell.set(value.name, emphasis: true)
      case 2:
        cell.set(
          value.left?.label ?? "—", color: value.left == nil ? Design.muted : Design.text,
          code: true)
      case 3:
        cell.set(
          value.right?.label ?? "—", color: value.right == nil ? Design.muted : Design.text,
          code: true)
      default: cell.set(value.changedFields, color: Design.muted)
      }
    } else {
      guard details.indices.contains(row) else { return nil }
      let prop = details[row]
      if index == 0 {
        cell.set(
          prop.name, color: prop.changed ? Design.accent : Design.muted, emphasis: prop.changed)
      } else {
        let item = index == 1 ? prop.left : prop.right
        let color: NSColor =
          item == nil
          ? Design.muted
          : prop.changed ? (index == 1 ? Design.number : Design.positive) : Design.text
        cell.set(item?.display ?? "—", color: color, code: true)
      }
    }
    return cell
  }
}

final class ComparisonCell: NSTableCellView {
  private let caption = label("", 12), symbol = NSImageView()
  private var tone: NSColor = Design.text, iconColor: NSColor = Design.text
  private var fieldMark = false
  override var backgroundStyle: NSView.BackgroundStyle { didSet { recolor() } }

  private func recolor() {
    let selected = backgroundStyle == .emphasized
    let foreground = NSColor.alternateSelectedControlTextColor
    caption.textColor = selected ? foreground : tone
    symbol.contentTintColor = selected ? foreground : iconColor
  }
  init(_ identifier: NSUserInterfaceItemIdentifier) {
    super.init(frame: .zero)
    self.identifier = identifier
    textField = caption
    imageView = symbol
    add(caption, symbol)
  }
  required init?(coder: NSCoder) { fatalError() }
  func set(
    _ title: String, color: NSColor = Design.text, icon: String? = nil, emphasis: Bool = false,
    code: Bool = false, field: FieldIcon? = nil
  ) {
    caption.stringValue = title
    tone = color
    caption.font =
      code
      ? .monospacedSystemFont(ofSize: 11.5, weight: .regular)
      : .systemFont(ofSize: 12, weight: emphasis ? .medium : .regular)
    fieldMark = field != nil
    symbol.image =
      field?.image ?? icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    symbol.isHidden = symbol.image == nil
    iconColor = field == .primary ? Design.number : (fieldMark ? Design.muted : color)
    recolor()
    toolTip = title
    needsLayout = true
  }
  override func layout() {
    super.layout()
    let x: CGFloat = symbol.isHidden ? 8 : 29
    let side = fieldMark ? FieldIcon.side : 15
    symbol.box(8, round((bounds.height - side) / 2), side, side)
    caption.box(x, round((bounds.height - 16) / 2), bounds.width - x - 6, 16)
  }
}
