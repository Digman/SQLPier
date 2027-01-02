import AppKit

extension Workspace {
  /// 另一个标签可能在批次执行期间读完了旧字段。只重读正在显示的总览，不重跑原查询。
  /// 清理回调可能晚于发起标签的关闭；内存示例只影响原标签的私有数据库。
  func invalidateInfo(from source: QueryPane?) {
    SchemaStore.shared.invalidate(in: self, tab: source)
    expireSchemaViews(shape: nil, source: source)
  }

  func expireSchemaViews(shape: TableShape?, source: QueryPane?, except: Structure? = nil,
    keeping: QueryPane? = nil, tables: Set<Data>? = nil, afterAlter: TableChange.Alteration? = nil) {
    func matches(_ name: String?) -> Bool {
      if let tables { return name.map { tables.contains(Data($0.utf8)) } == true }
      return shape.map { SQL.sameName(name, $0.target) } ?? true
    }
    // 标记只读定义过期，不触碰结构页未保存的字段和表选项。
    for tool in owner?.toolsOpen ?? [] where tool.source?.workspace === self {
      guard let page = tool.controller as? Structure, page !== except, matches(page.shape.target) else { continue }
      if profile.str("id") == "demo" && tool.source !== source { continue }
      page.invalidateDDL(afterAlter: afterAlter != nil)
    }
    for tab in tabs where tab !== keeping && (tab.infoPane != nil || tab.mode == "classic.info") {
      if profile.str("id") == "demo" && tab !== source { continue }
      if !matches(tab.infoPane?.target.shape.target ?? tab.previewTarget) { continue }
      if let afterAlter, let pane = tab.infoPane {
        if pane.current, tab.window != nil, SchemaStore.shared.canReuse(in: self, tab: tab, shape: pane.target.shape) {
          // Revalidate the sections in place without invalidating the writer's
          // readback or switching the reader through an empty results pane.
          tab.requestNumber += 1
          pane.present(reload: true, afterAlter: afterAlter)
          continue
        }
        tab.infoPosition = pane.position
      }
      tab.invalidateInfoPreview()
    }
  }

  func releaseHiddenMetadata() {
    for tab in tabs where tab !== current || tab.window == nil || tab.mode != "classic.info" {
      tab.retireInfo()
    }
    for page in workPages where page !== selectedPage || window == nil {
      (page.panel?.controller as? Structure)?.suspendMetadata()
    }
  }
}

extension QueryPane {
  var infoTarget: InfoTarget? {
    guard let ws = workspace, let shape = ws.shape, ws.current === self, ws.activeTool == nil,
      !closedSession, !sessionLost, !isTablePage, SQL.sameName(dbName, shape.database) else { return nil }
    return InfoTarget(connection: ws.profile.executionID, revision: ws.profile.num("revision"),
      refresh: ws.refreshID, shape: shape)
  }

  func showInfo(refresh: Bool, switching: Bool) {
    guard let target = infoTarget else {
      detail.string = L("ui.select_a_table_or_view")
      return
    }
    if refresh, let ws = workspace {
      SchemaStore.shared.invalidate(in: ws, tab: self, shape: target.shape)
      ws.expireSchemaViews(shape: target.shape, source: self, keeping: self)
    }
    previewTarget = target.shape.target
    if switching && !refresh && infoPane?.target != target && infoPosition?.target != target {
      // 先合并树上连续选择，再创建表格和文本控件，避免为路过的对象重复布局。
      let number = requestNumber
      previewLoading = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
        guard let self, mode == "classic.info", requestNumber == number else { return }
        guard infoTarget == target else {
          previewLoading = false
          reconcilePreview()
          return
        }
        showInfo(refresh: false, switching: false)
      }
      return
    }
    let pane: InfoPane
    if let existing = infoPane, existing.target == target, let ws = workspace,
      SchemaStore.shared.canReuse(in: ws, tab: self, shape: target.shape) {
      pane = existing
    } else {
      discardInfo()
      pane = InfoPane(self, target: target)
      infoPane = pane
      bottom.addSubview(pane)
    }
    detailBox.isHidden = true
    pane.present(reload: refresh || pane.expired)
  }

  func retireInfo() {
    guard let pane = infoPane else { return }
    infoPosition = pane.position
    if mode == "classic.info" {
      requestNumber += 1
      previewTarget = nil
      if preview.boxView.superview !== bottom { preview.releaseRows() }
    }
    discardInfo()
  }

  func invalidateInfoPreview(keepLoaded: Bool = false) {
    let showing = mode == "classic.info"
    if showing {
      requestNumber += 1
      previewTarget = nil
    }
    if keepLoaded { infoPane?.hide() } else { discardInfo() }
    if showing && window != nil && !closedSession { reconcilePreview() }
  }

  func discardInfo() {
    if let pane = infoPane {
      pane.hide()
      pane.removeFromSuperview()
      infoPane = nil
    }
  }
}

private final class InfoDocument: NSView {
  override var isFlipped: Bool { true }
}

/// 每个查询页只缓存上一次查看的对象。字段表沿用原预览控件，离开信息页时归还给表数据。
final class InfoPane: NSView {
  weak var tab: QueryPane?
  let target: InfoTarget
  private(set) var data: TableInfo
  struct Position {
    let target: InfoTarget, expanded: Set<InfoSection>, point: NSPoint, selection: NSRange?
    let grids: [InfoSection: PreviewGrid.Position]
  }
  private var restore: Position?
  private var started = ProcessInfo.processInfo.systemUptime
  var expired: Bool { ProcessInfo.processInfo.systemUptime - started >= SchemaStore.lifetime }
  private var refreshing = Set<InfoSection>()
  private var showWait = false
  private var grids = [InfoSection: PreviewGrid]()
  var indexes: PreviewGrid { grid(.indexes) }
  var references: PreviewGrid { grid(.references) }
  private var sqlBox: NSScrollView?
  var visibleSQL: SQLPreview? { sqlBox?.documentView as? SQLPreview }
  var sql: SQLPreview {
    if let visibleSQL { return visibleSQL }
    let text = SQLPreview()
    text.usesFindBar = true
    text.textContainerInset = NSSize(width: 12, height: 8)
    text.autoresizingMask = [.width, .height]
    text.backgroundColor = Design.canvas
    text.font = TextRole.sql.font
    text.setAccessibilityLabel("DDL")
    let box = scrollPane(text, horizontal: false)
    box.isHidden = true
    document.addSubview(box)
    sqlBox = box
    return text
  }
  var position: Position {
    var positions = grids.mapValues { $0.position }
    if data.loaded.contains(.fields), tab?.preview.boxView.superview === document {
      positions[.fields] = tab?.preview.position
    }
    return Position(target: target, expanded: expanded, point: scroll.contentView.bounds.origin,
      selection: visibleSQL?.selectedRange(), grids: positions)
  }
  private let bar = Panel(Design.chrome), document = InfoDocument()
  private lazy var scroll = scrollPane(document, horizontal: false)
  private let title = label("", 12, .semibold), note = label("", 11), counts = label("", 11)
  private lazy var refresh = Button(icon: "arrow.clockwise", tip: L("ui.refreshView"), shortcut: Shortcuts.refreshView) { [weak self] in
    guard let self, current else { return }
    tab?.refreshView("classic.info")
  }
  private lazy var structure = Button(icon: "tablecells", tip: L("structure.open")) { [weak self] in
    guard let self, current else { return }
    tab?.workspace?.presentStructure(target.shape)
  }
  private lazy var copy = Button(icon: "doc.on.doc", tip: L("structure.copy")) { [weak self] in
    self?.copyDefinition(.ddl)
  }
  private var headings = [InfoSection: Button]()
  private var messages = [InfoSection: NSTextField]()
  private(set) var expanded: Set<InfoSection> = [.fields, .indexes]
  private var loading: InfoSection?
  private var ticket = 0
  private var pendingCopy: (() -> Void)?
  private(set) var related = IndexSet()
  private var sections: [InfoSection] { target.shape.view ? [.fields, .ddl] : [.fields, .indexes, .references, .ddl] }
  var current: Bool {
    guard let tab, tab.requestNumber == ticket else { return false }
    return tab.infoPane === self && !isHidden && tab.mode == "classic.info" && tab.infoTarget == target
      && SQL.sameName(tab.previewTarget, target.shape.target) && !tab.running && !tab.pendingStart
  }
  var responder: NSView {
    if let tab, !tab.preview.boxView.isHidden { return tab.preview.table }
    if let grid = grids[.indexes], !grid.boxView.isHidden { return grid.table }
    if sqlBox?.isHidden == false { return sql }
    return refresh
  }

  init(_ tab: QueryPane, target: InfoTarget) {
    self.tab = tab
    self.target = target
    data = TableInfo(shape: target.shape)
    if let ws = tab.workspace, let stamp = SchemaStore.shared.timestamp(ws.schemaKey(target.shape, tab: tab)) {
      started = stamp
    }
    super.init(frame: .zero)
    isHidden = true
    bar.edges = .minYEdge
    title.stringValue = [target.shape.database, target.shape.table].filter { !$0.isEmpty }.joined(separator: ".")
    title.toolTip = title.stringValue
    title.lineBreakMode = .byTruncatingMiddle
    note.textColor = Design.muted
    counts.textColor = Design.muted
    counts.alignment = .right
    bar.add(title, note, counts, refresh, copy, structure)
    scroll.backgroundColor = Design.canvas
    add(bar, scroll)
    for section in sections {
      let button = Button(section.title, "chevron.right") { [weak self] in self?.toggle(section) }
      button.alignsLeading = true
      button.iconSize = 11
      button.font = .systemFont(ofSize: 12, weight: .semibold)
      let message = label("", 11)
      headings[section] = button
      messages[section] = message
      document.add(button, message)
    }
    if let saved = tab.infoPosition, saved.target == target && !tab.schemaUncertain {
      restore = saved
      expanded = saved.expanded
    }
    tab.infoPosition = nil
  }
  required init?(coder: NSCoder) { fatalError() }

  private func grid(_ section: InfoSection) -> PreviewGrid {
    if let grid = grids[section] { return grid }
    let grid = PreviewGrid()
    grids[section] = grid
    grid.table.info = self
    grid.table.style = .plain
    grid.table.allowsColumnReordering = false
    grid.table.allowsMultipleSelection = true
    grid.table.rowSizeStyle = .custom
    grid.table.intercellSpacing = NSSize(width: 1, height: 1)
    grid.table.setAccessibilityLabel(section.title)
    grid.boxView.isHidden = true
    document.addSubview(grid.boxView)
    applyPreferences()
    return grid
  }

  func applyPreferences() {
    visibleSQL?.font = TextRole.sql.font
    for grid in grids.values {
      grid.table.applyGridPreferences()
    }
    needsLayout = true
  }

  func present(reload: Bool, afterAlter: TableChange.Alteration? = nil) {
    guard let tab else { return }
    if reload {
      // A second change can arrive before the first has finished. Include
      // outstanding sections without extending the lifetime of untouched ones.
      var affected = data.loaded
      switch afterAlter {
      case .comment: affected.formIntersection([.fields, .comment, .ddl])
      case .keys: affected.remove(.comment)
      default: started = ProcessInfo.processInfo.systemUptime
      }
      refreshing.formUnion(affected)
      let visible = expanded.union([.comment])
      for section in refreshing.subtracting(visible) {
        data.clear(section)
        grids[section]?.releaseRows()
        if section == .ddl { visibleSQL?.showSQL("", lite: target.shape.lite) }
        if section == .indexes { related = [] }
      }
      refreshing.formIntersection(visible)
      if afterAlter == nil { data.errors.removeAll() }
      pendingCopy = nil
      loading = nil
    }
    let opening = isHidden
    isHidden = false
    ticket = tab.requestNumber
    showWait = false
    let moved = tab.preview.boxView.superview !== document
    if moved {
      document.addSubview(tab.preview.boxView)
      tab.preview.boxView.isHidden = true
      if data.loaded.contains(.fields) { display(.fields) }
    }
    update(layoutOutput: opening || moved)
    loadNext()
    if tab.previewLoading {
      let number = ticket
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
        guard let self, ticket == number, current, loading != nil else { return }
        showWait = true
        update()
      }
    }
  }

  func hide() {
    isHidden = true
    loading = nil
    pendingCopy = nil
    if let tab, tab.preview.boxView.superview === document {
      tab.preview.boxView.isHidden = true
      tab.previewFind.isHidden = true
      tab.bottom.addSubview(tab.preview.boxView, positioned: .below, relativeTo: tab.resultBand)
    }
  }

  func toggle(_ section: InfoSection) {
    guard current, sections.contains(section) else { return }
    if expired && !expanded.contains(section) {
      expanded.insert(section)
      tab?.showSection("classic.info", refresh: true)
      return
    }
    if !expanded.insert(section).inserted {
      expanded.remove(section)
      if refreshing.remove(section) != nil { data.clear(section) }
    } else { data.errors[section] = nil }
    update()
    loadNext()
    if expanded.contains(section) { reveal(section) }
  }

  func reveal(_ section: InfoSection) {
    layoutSubtreeIfNeeded()
    guard let heading = headings[section] else { return }
    let height = min(scroll.contentSize.height, max(0, document.bounds.height - heading.frame.minY))
    document.scrollToVisible(NSRect(x: 0, y: heading.frame.minY, width: 1, height: height))
  }

  /// 同一时刻只提交一个分区；共享队列的唯一等待位置留给最新对象。回调不跨读取代次。
  private func loadNext() {
    guard current, let tab, let ws = tab.workspace, loading == nil else { return }
    var queue: [InfoSection] = [.fields]
    if pendingCopy != nil { queue.append(.ddl) }
    queue += [.indexes, .comment, .references, .ddl]
    guard let section = queue.first(where: {
      (!data.loaded.contains($0) || refreshing.contains($0)) && data.errors[$0] == nil
        && ($0 == .comment || expanded.contains($0) || ($0 == .ddl && pendingCopy != nil))
        && $0.query(target.shape) != nil
    }), let query = section.query(target.shape) else {
      tab.previewLoading = false
      if let saved = restore {
        restore = nil
        layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: saved.point)
        if let range = saved.selection, let text = visibleSQL, NSMaxRange(range) <= text.string.utf16.count {
          text.setSelectedRange(range)
        }
      }
      return
    }
    loading = section
    tab.previewLoading = true
    let number = ticket
    let valid = { [weak self, weak tab] in
      self?.current == true && self?.loading == section && tab?.requestNumber == number
    }
    ws.previewReads.enqueue(current: valid, receive: { [weak self, weak tab] result in
      guard let self, let tab else { return }
      loading = nil
      let wasLoaded = refreshing.remove(section) != nil
      let grid = section == .fields ? tab.preview : grids[section]
      let saved = restore?.grids[section] ?? (wasLoaded ? grid?.position : nil)
      do {
        let old = data
        try data.accept(result.get(), for: section)
        if !wasLoaded || !data.sameSection(section, as: old) {
          display(section, updating: wasLoaded)
          if let saved { (section == .fields ? tab.preview : grids[section])?.restore(saved) }
          if section == .fields, !tab.previewFind.isHidden, !tab.previewFind.search.stringValue.isEmpty,
            (tab.previewFind.search.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            tab.previewFind.update(keepingSelection: true)
          }
        }
      } catch {
        data.clear(section)
        data.errors[section] = error.localizedDescription
        if section == .indexes { related = [] }
        if section == .fields { selectionChanged() }
        grid?.set([:])
        if section == .ddl { visibleSQL?.showSQL("", lite: target.shape.lite) }
      }
      update()
      if !wasLoaded && restore == nil && (section == .ddl || section == .references) && expanded.contains(section) { reveal(section) }
      if section == .ddl {
        let action = pendingCopy
        pendingCopy = nil
        action?()
      }
      loadNext()
    }) { [weak ws, target] done in
      guard let ws else { done(.failure(CancellationError())); return }
      ws.readPart(.info(section, lite: target.shape.lite), shape: target.shape, sql: query, valid: valid, done)
    }
  }

  func isIndexTable(_ table: PreviewTable) -> Bool { grids[.indexes]?.table === table }

  private func display(_ section: InfoSection, updating: Bool = false) {
    guard let tab else { return }
    func show(_ grid: PreviewGrid, _ names: [String], _ rows: Cells, _ widths: [CGFloat]) {
      if updating { grid.updateMetadata(rows) }
      else { grid.set(["columns": names, "rows": rows], widths: widths) }
    }
    switch section {
    case .fields:
      let grid = tab.preview
      if !updating { grid.table.deselectAll(nil) }
      grid.table.setAccessibilityLabel(section.title)
      let compact = bounds.width < 900
      let widths: [CGFloat] = compact ? [106, 140, 96, 52, 147, 122, 160] : [145, 168, 96, 62, 157, 130, 230]
      show(grid, data.fieldTitles, data.fields, widths)
      selectionChanged()
    case .indexes:
      let names = [L("structure.index"), L("index.kind"), L("index.right")] + (target.shape.lite ? [] : [L("structure.algorithm")])
      let rows = data.indexes.map { Array($0.row.prefix(names.count)) }
      show(indexes, names, rows, [170, 120, 323, 103])
      selectionChanged()
    case .references:
      let names = (target.shape.lite ? [] : [L("structure.constraintName")])
        + [L("structure.column"), L("structure.parent"), L("ui.parent_column"), "ON UPDATE", "ON DELETE"]
      let widths: [CGFloat] = bounds.width < 900 ? [132, 120, 133, 132, 112, 112] : [165, 165, 165, 132, 112, 112]
      show(references, names, data.references, widths)
    case .ddl:
      let text = sql, range = text.selectedRange(), point = sqlBox?.contentView.bounds.origin
      text.showSQL(data.ddl, lite: target.shape.lite, version: tab.profile.str("serverVersion"), originalDDL: true)
      if updating {
        if NSMaxRange(range) <= data.ddl.utf16.count { text.setSelectedRange(range) }
        if let point { sqlBox?.contentView.scroll(to: point) }
      }
    case .comment: break
    }
  }

  func selectionChanged() {
    guard current, let tab else { return }
    let selected = tab.preview.table.selectedRowIndexes
    let names = Set(selected.compactMap { row -> Data? in
      guard data.fields.indices.contains(row), let name = data.fields[row][0] as? String else { return nil }
      return Data(name.utf8)
    })
    let matches = IndexSet(data.indexes.indices.filter { row in
      data.indexes[row].columns.contains { names.contains(Data($0.utf8)) }
    })
    let changed = related.symmetricDifference(matches)
    related = matches
    if !changed.isEmpty, let indexes = grids[.indexes] {
      let visible = changed.intersection(IndexSet(data.indexes.indices))
      if !visible.isEmpty {
        indexes.table.reloadData(forRowIndexes: visible, columnIndexes: IndexSet(indexes.table.tableColumns.indices))
      }
      if let row = matches.first { indexes.table.scrollRowToVisible(row) }
    }
    if let message = messages[.indexes], data.loaded.contains(.indexes), !data.indexes.isEmpty {
      message.stringValue = matches.isEmpty ? "" : L("info.related", ["n": String(matches.count)])
      message.toolTip = message.stringValue
      message.textColor = Design.accent
    }
  }

  private var canCopy: Bool {
    guard current, let tab, let ws = tab.workspace else { return false }
    return ws.owner?.active === ws && tab.window?.attachedSheet == nil && refreshing.isEmpty
  }

  func copyDefinition(_ section: InfoSection, row: Int = -1, to board: NSPasteboard = .general) {
    guard canCopy, let tab else { return }
    let change = board.changeCount, number = ticket
    let table = section == .indexes ? indexes.table : tab.preview.table
    let selection = table.selectedRowIndexes
    let finish = { [weak self, weak table] in
      guard let self, canCopy, ticket == number, board.changeCount == change,
        section == .ddl || (table?.selectedRowIndexes == selection && selection.contains(row)) else { return }
      let value: String?
      switch section {
      case .fields:
        guard data.fields.indices.contains(row), let name = data.fields[row][0] as? String else { return }
        value = data.columnDefinition(name)
      case .indexes:
        guard data.indexes.indices.contains(row) else { return }
        let index = data.indexes[row]
        value = index.definition ?? target.shape.indexDefinition(index.name, ddl: data.ddl)
      case .ddl: value = data.ddl
      default: return
      }
      guard let value, !value.isEmpty else {
        note.stringValue = data.errors[.ddl] ?? L("info.definitionUnavailable")
        note.toolTip = note.stringValue
        note.textColor = .systemRed
        needsLayout = true
        return
      }
      QueryPane.publishText(value, to: board)
    }
    if expired && data.loaded.contains(.ddl) { data.clear(.ddl) }
    if data.loaded.contains(.ddl) || (section == .indexes && target.shape.lite) { finish(); return }
    pendingCopy = finish
    data.errors[.ddl] = nil
    loadNext()
  }

  func addColumnCopies(_ menu: NSMenu, row: Int) {
    guard let tab, data.fields.indices.contains(row), let name = data.fields[row][0] as? String else { return }
    let selected = tab.preview.table.selectedRowIndexes
    menu.entry("ctx.copyName", "doc.on.doc") { QueryPane.publishText(name, to: .general) }
    if selected.count > 1 {
      let names = selected.compactMap { data.fields.indices.contains($0) ? data.fields[$0][0] as? String : nil }
      menu.entry("ctx.copyColumns") { QueryPane.publishText(names.map(SQL.ident).joined(separator: ", "), to: .general) }
    }
    if !target.shape.view {
      menu.entry("structure.copyColumn") { [weak self] in self?.copyDefinition(.fields, row: row) }
    }
    menu.divide()
  }

  func copyRows(_ table: PreviewTable) {
    guard canCopy else { return }
    let grid = table === indexes.table ? indexes : references
    guard grid.table === table, !grid.boxView.isHidden else { return }
    grid.copy(.rows(false), column: nil)
  }

  func menu(for table: PreviewTable, row: Int, column: Int) -> NSMenu? {
    let grid = table === indexes.table ? indexes : references
    guard canCopy, table === grid.table, !grid.boxView.isHidden, grid.rows.indices.contains(row) else { return nil }
    if !table.isRowSelected(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
    let selection = table.selectedRowIndexes, number = ticket
    let menu = NSMenu()
    if grid === indexes {
      let index = data.indexes[row]
      menu.entry("ctx.copyName", "doc.on.doc") { QueryPane.publishText(index.name, to: .general) }
      if let list = index.columnList {
        menu.entry("info.copyColumns") { QueryPane.publishText(list, to: .general) }
      }
      if !target.shape.lite || index.definition != nil {
        menu.entry("structure.copyIndex") { [weak self] in self?.copyDefinition(.indexes, row: row) }
      }
      menu.divide()
    }
    _ = menu.addGridCopies(selected: selection.count, visible: grid.rows.count, block: false,
      cell: table.tableColumns.indices.contains(column)) { [weak grid] op in
      grid?.copy(op, row: row, column: column)
    }
    menu.requireTarget { [weak self, weak grid] in
      self?.canCopy == true && self?.ticket == number && grid?.boxView.isHidden == false
        && grid?.table.selectedRowIndexes == selection
    }
    return menu
  }

  private func body(_ section: InfoSection) -> NSScrollView? {
    switch section {
    case .fields: return tab?.preview.boxView
    case .indexes, .references: return grids[section]?.boxView
    case .ddl: return sqlBox
    case .comment: return nil
    }
  }

  private func count(_ section: InfoSection) -> Int {
    switch section {
    case .fields: return data.fields.count
    case .indexes: return data.indexes.count
    case .references: return data.references.count
    case .ddl: return data.ddl.isEmpty ? 0 : 1
    case .comment: return 0
    }
  }

  private func update(layoutOutput: Bool = false) {
    guard let tab else { return }
    var totals = [String]()
    if data.loaded.contains(.fields) { totals.append(L("info.fields", ["n": String(data.fields.count)])) }
    if data.loaded.contains(.indexes) { totals.append(L("info.indexes", ["n": String(data.indexes.count)])) }
    counts.stringValue = totals.joined(separator: " · ")
    counts.toolTip = counts.stringValue
    note.stringValue = data.errors[.comment] == nil ? data.comment : L("info.commentFailed")
    note.toolTip = data.errors[.comment] ?? data.comment
    note.textColor = data.errors[.comment] == nil ? Design.muted : .systemOrange
    title.toolTip = [target.shape.target, note.toolTip ?? "", counts.stringValue].filter { !$0.isEmpty }.joined(separator: "\n")
    for section in sections {
      guard let button = headings[section], let message = messages[section] else { continue }
      let open = expanded.contains(section), loaded = data.loaded.contains(section)
      button.symbol = open ? "chevron.down" : "chevron.right"
      button.title = section.title + (loaded && section != .ddl ? "  \(count(section))" : "")
      button.setAccessibilityLabel(button.title)
      button.setAccessibilityValue(open ? L("info.expanded") : L("info.collapsed"))
      button.needsDisplay = true
      let error = data.errors[section]
      let waiting = showWait && loading == section
      message.stringValue = error ?? (!open ? "" : waiting ? L("ui.loading_2") : loaded && count(section) == 0 ? L("structure.empty") : "")
      message.toolTip = message.stringValue
      message.textColor = error == nil ? Design.muted : .systemRed
      body(section)?.isHidden = !open || !loaded || count(section) == 0
    }
    if !related.isEmpty && expanded.contains(.indexes) {
      messages[.indexes]?.stringValue = L("info.related", ["n": String(related.count)])
      messages[.indexes]?.textColor = Design.accent
    }
    let hideFind = tab.preview.boxView.isHidden && !tab.previewFind.isHidden
    if hideFind { tab.previewFind.isHidden = true }
    if (tab.window?.firstResponder === refresh || tab.window?.firstResponder === tab.detail) && !tab.preview.boxView.isHidden {
      tab.window?.makeFirstResponder(tab.preview.table)
    }
    needsLayout = true
    // Section changes affect the scroll document, not the surrounding output.
    if layoutOutput || hideFind { tab.layoutRegions() }
  }

  override func layout() {
    super.layout()
    guard !isHidden, tab?.preview.boxView.superview === document else { return }
    let w = bounds.width, top = max(0, bounds.height - 32)
    bar.box(0, top, w, 32)
    let edge = ToolbarGeometry.button
    refresh.iconBox(w - 4 - edge, 2)
    copy.iconBox(refresh.frame.minX - edge, 2)
    structure.iconBox(copy.frame.minX - edge, 2)
    let space = max(0, w - 116)
    let stats = ceil((counts.stringValue as NSString).size(withAttributes: [.font: counts.font!]).width) + 14
    counts.isHidden = space < stats + 125
    let room = space - (counts.isHidden ? 0 : stats + 12)
    counts.box(w - 104 - stats, 7, stats, 18)
    let nameWidth = note.stringValue.isEmpty || room < 210
      ? room : min(max(110, title.intrinsicContentSize.width + 6), room - 80)
    title.box(10, 7, nameWidth, 18)
    note.isHidden = room - nameWidth < 75
    note.box(20 + nameWidth, 7, room - nameWidth - 10, 18)
    scroll.box(0, 0, w, top)
    let width = scroll.contentSize.width
    var y: CGFloat = 0
    for section in sections {
      guard let button = headings[section], let message = messages[section] else { continue }
      let bw = min(width, button.intrinsicContentSize.width + 4)
      button.box(0, y, bw, 27)
      message.box(bw + 6, y + 5, width - bw - 14, 17)
      y += 27
      guard let view = body(section), !view.isHidden else { continue }
      let height: CGFloat
      if section == .ddl { height = max(136, min(400, top * 0.72)) }
      else {
        guard let table = view.documentView as? NSTableView else { continue }
        let header = table.headerView?.frame.height ?? 24
        let last = table.rect(ofRow: count(section) - 1).maxY
        let scroller = view.scrollerStyle == .legacy && table.frame.width > width
          ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let cap = max(110, top * (section == .fields ? 0.54 : 0.4))
        height = min(cap, header + last + scroller + 1)
      }
      view.box(0, y, width, height.rounded(.up))
      y += view.frame.height
    }
    document.setFrameSize(NSSize(width: width, height: max(top, y)))
  }
}
