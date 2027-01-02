import AppKit

extension QueryPane {
  func refreshOutput() {
    cellHover.dismiss()
    tableBar.filtering.dismiss()
    if infoPane?.isHidden == false { infoPane?.hide() }
    previewTarget = nil
    stoppedPreview = nil
    tableBar.isHidden = true
    if workspace?.current === self { workspace?.counts.cancelIfStale() }
    if profilerPane?.isHidden == false { profilerPane?.reset() }
    let signature = "\(mode)/\(max(1, resultCount))/\(set)"
    if signature != tabSignature {
      tabSignature = signature
      let sections = Self.outputSections
      var views = [Button]()
      let count = max(1, resultCount)
      for i in 0..<count {
        let title = resultCount > 1 ? L("ui.result") + String(i + 1) : L("ui.results")
        let b = Button("\(i+1)  " + title, "tablecells") { [weak self] in self?.showResult(i) }
        b.toolTip = L("browse.sqlResult")
        b.makeContext = { [weak self] in self?.outputMenu("", index: i) }
        views.append(b)
      }
      var active = set
      for (idx, item) in sections.enumerated() {
        let (key, icon) = item
        if mode == key { active = views.count }
        let b = Button("\(count+idx+1)  " + L(key), icon) { [weak self] in
          guard let self, showSection(key) else { return }
          if mode == key && (key == "classic.info" || key == "classic.table_data") && !gridEditing.pending {
            workspace?.owner?.focus(.output)
          }
        }
        b.makeContext = { [weak self] in self?.outputMenu(key) }
        if key == "classic.table_data" { b.toolTip = L("browse.help") }
        if key == "classic.profiler" && profileQueries {
          b.symbol = "chart.bar.fill"
          b.toolTip = L("perf.scope")
        }
        b.contentTintColor = idx == 2 ? Design.positive : idx == 0 ? Design.number : Design.accent
        views.append(b)
      }
      Shortcuts.shared.hints.navigation(views, connections: false)
      resultTabs.populate(views, selected: active)
    }
    previewFind.isHidden = true
    viewChoice.title = L(textMode ? "layout.text" : "layout.grid")
    viewChoice.symbol = textMode ? "text.alignleft" : "tablecells"
    viewChoice.toolTip = L(textMode ? "classic.text" : "classic.grid")
    viewChoice.setAccessibilityLabel(viewChoice.toolTip)
    let showingGrid = mode.isEmpty && !textMode
    marks.isHidden = !showingGrid
    gridBox.isHidden = !showingGrid
    preview.boxView.isHidden = true
    detailBox.isHidden = showingGrid
    refreshResultKeys()
    if textMode && mode.isEmpty { renderText() }
    layoutRegions()
    if workspace?.current === self { workspace?.updateRun() }
  }
  // Menu validation must not finish a live cell editor.
  var canSwitchOutput: Bool {
    !gridEditing.saving && !gridEditing.hasEdits && gridEditing.borrowed == nil
  }

  private func leaveOutput() -> Bool {
    // A direct tab click can arrive while the field editor still owns the selection.
    if gridEditing.editor != nil && gridEditing.hasEdits {
      if !gridEditing.saving { gridEditing.note(L("gridEdit.finish"), problem: true) }
      return false
    }
    return gridEditing.canLeave()
  }

  @discardableResult
  func showResult(_ index: Int, text: Bool? = nil) -> Bool {
    guard !isTablePage, !pendingStart, leaveOutput() else { return false }
    cancelSelectionRead()
    requestNumber += 1
    mode = ""
    if let text { textMode = text }
    if index != set, index < resultCount {
      invalidateFilter()
      pages = 0
      resultRows = 0
      pageLimit = 1000
      filter.isEnabled = false
      set = index
      page = 0
      sortIndex = nil
      cacheOrder = nil
      columnFilter = nil
      filter.stringValue = ""
      rows = []
      reloadGridRows()
      reloadPage()
    }
    summary.stringValue = failed || sessionLost || resultTruncated || cols.isEmpty ? message : ""
    if !job.isEmpty { updateFilterSummary() }
    refreshOutput()
    return true
  }
  @discardableResult
  func changeView(_ text: Bool) -> Bool {
    guard !isTablePage, leaveOutput() else { return false }
    cancelSelectionRead()
    textMode = text
    refreshOutput()
    return true
  }
  func renderText() {
    detail.string =
      ([cols.joined(separator: "\t")] + display.map { $0.map(cellText).joined(separator: "\t") })
      .joined(separator: "\n")
  }
  func refreshResultKeys() {
    if mode.isEmpty, !textMode, tableResult, resultKeys == .stale {
      workspace?.readTabFields(self)
    }
  }
  /// A workspace shares one object tree between all query tabs. Rebind the
  /// visible preview after returning to the tab or changing the tree selection.
  func reconcilePreview(returning: Bool = false) {
    guard let ws = workspace, ws.current === self, ws.activeTool == nil else { return }
    refreshResultKeys()
    guard ["classic.table_data", "classic.info"].contains(mode) else { return }
    if tableSnapshot?.keys == .stale { refreshTableKeys() }
    if gridEditing.pending {
      gridEditing.update()
      return
    }
    if let target = browserShape?.target {
      if SQL.sameName(previewTarget, target) {
        if mode == "classic.info" {
          if previewLoading && infoPane?.isHidden != false { return }
          if infoPane?.current == true {
            if (!SchemaStore.shared.canReuse(in: ws, tab: self, shape: infoPane?.target.shape)
              || infoPane?.expired == true) && !previewLoading {
              showSection(mode, refresh: true)
            }
            return
          }
        }
        if mode == "classic.table_data", let request = tableBar.request, tableBar.isCurrent(request),
          tableSnapshot?.request == request || previewLoading || stoppedPreview == request
        {
          if returning, staleTableRequest != nil, !previewLoading, stoppedPreview == nil {
            if tableSnapshot?.emptied == true { refreshEmptiedTable(request.shape) }
            else { showSection(mode, refresh: true, offset: request.offset) }
          } else {
            tableBar.updateCount()
          }
          return
        }
      }
    } else if previewTarget == nil && detail.string == L("ui.select_a_table_or_view") {
      return
    }
    showSection(mode)
  }
  @discardableResult
  func showSection(
    _ key: String, refresh: Bool = false, offset: Int? = nil,
    tableFilter: TableFilter? = nil, tableSort: TableSort? = nil, afterWrite: GridSave.Kind? = nil
  ) -> Bool {
    guard workspace?.selectedPage?.paused == nil, workspace?.activeTool == nil,
      (!isTablePage || key == "classic.table_data"), !pendingStart, !running,
      !pageLoading, leaveOutput() else { return false }
    let switchingInfo = key == "classic.info" && mode == key
    if switchingInfo, let ws = workspace, let pane = infoPane, pane.target == infoTarget,
      !pane.isHidden, pane.current || refresh {
      guard refresh || pane.expired || !SchemaStore.shared.canReuse(in: ws, tab: self, shape: pane.target.shape)
      else { return true }
      requestNumber += 1
      showInfo(refresh: true, switching: false)
      return true
    }
    if key == "classic.table_data", mode == key, let ws = workspace,
      let request = tableBar.request, tableBar.isCurrent(request),
      SQL.sameName(previewTarget, request.shape.target),
      previewActive || previewLoading || afterWrite != nil
    {
      guard !previewLoading else { return false }
      guard refresh || offset != nil || tableFilter != nil || tableSort != nil else { return true }
      // Keep the displayed page bound to its request until the replacement is ready.
      cancelSelectionRead()
      requestNumber += 1
      tableBar.filtering.dismiss()
      if let afterWrite { awaitTableReadback(afterWrite) }
      loadTablePreview(
        request.shape, in: ws, refresh: refresh, offset: offset, filter: tableFilter,
        sort: tableSort, afterWrite: afterWrite)
      return true
    }
    cancelSelectionRead()
    requestNumber += 1
    mode = key
    refreshOutput()
    detail.scrollToBeginningOfDocument(nil)
    detail.string = ""
    summary.stringValue = L(key)
    summary.textColor = Design.muted
    summary.toolTip = nil
    switch key {
    case "ui.messages":
      detail.showMessages(messages.output(transientFailure: statusUnknown || missingReceipt ? message : nil))
    case "ui.history":
      detail.showHistory(timeline.entries)
    case "classic.profiler": displayReport()
    case "classic.table_data":
      guard let ws = workspace, let shape = browserShape else {
        detail.string = L("ui.select_a_table_or_view")
        return false
      }
      loadTablePreview(
        shape, in: ws, refresh: refresh, offset: offset, filter: tableFilter, sort: tableSort)
    case "classic.info":
      if statusUnknown {
        summary.stringValue = message
        summary.toolTip = message
        summary.textColor = .systemOrange
      }
      showInfo(refresh: refresh, switching: switchingInfo)
    default: break
    }
    return true
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    cancelSelectionRead()
    marks.needsDisplay = true
    if gridEditing.visible && mode.isEmpty { gridEditing.update() }
  }
}

/// A separate grid keeps the active result's order, selection and cursor.
final class PreviewGrid: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  let table = PreviewTable()
  lazy var boxView = scrollPane(table)

  struct Position {
    let selection: [Int: Data], point: NSPoint, widths: [CGFloat]
  }
  var position: Position { capture(key: 0) }
  private func metadataName(_ row: Int, key: Int) -> Data? {
    guard rows.indices.contains(row), rows[row].indices.contains(key), let name = rows[row][key] as? String else { return nil }
    return Data(name.utf8)
  }
  func capture(key: Int, renamed: String? = nil) -> Position {
    var selection = [Int: Data]()
    for row in table.selectedRowIndexes {
      selection[row] = renamed.map { Data($0.utf8) } ?? metadataName(row, key: key)
    }
    return Position(selection: selection, point: boxView.contentView.bounds.origin,
      widths: table.tableColumns.map(\.width))
  }
  func restore(_ state: Position, key: Int = 0, keepViewport: Bool = false) {
    if !keepViewport, state.widths.count == table.numberOfColumns {
      for (column, width) in zip(table.tableColumns, state.widths) where column.width != width { column.width = width }
    }
    var selected = IndexSet(), moved = Set<Data>()
    for (row, name) in state.selection {
      if metadataName(row, key: key) == name { selected.insert(row) }
      else { moved.insert(name) }
    }
    if !moved.isEmpty {
      for row in rows.indices where !selected.contains(row) {
        if let name = metadataName(row, key: key), moved.remove(name) != nil { selected.insert(row) }
        if moved.isEmpty { break }
      }
    }
    if selected != table.selectedRowIndexes { table.selectRowIndexes(selected, byExtendingSelection: false) }
    guard !keepViewport else { return }
    boxView.contentView.scroll(to: state.point)
    boxView.reflectScrolledClipView(boxView.contentView)
  }
  var rows = Cells()
  private(set) var fieldTypes = [String]()
  private(set) var numericColumns = IndexSet()
  var shares = [Double]()
  func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection indexes: IndexSet)
    -> IndexSet
  {
    table.output?.gridEditing.selection(in: tableView, proposed: indexes) ?? indexes
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    table.structure?.selectionChanged()
    if let tab = table.output, tab.mode == "classic.info" { tab.infoPane?.selectionChanged() }
    if table.output?.mode == "classic.table_data" { table.output?.cancelSelectionRead() }
    table.output?.marks.needsDisplay = true
    table.output?.gridEditing.update()
  }
  func tableView(_ view: NSTableView, didClick tableColumn: NSTableColumn) {
    let extending = (view.headerView as? GridHeader)?.extendingSort == true
    table.output?.sortTable(by: tableColumn, extending: extending)
  }
  func tableView(_ view: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: view, owner: self)
  }
  override init() {
    super.init()
    table.delegate = self
    table.dataSource = self
    table.rowHeight = Preferences.gridHeight
    table.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
    table.backgroundColor = Design.canvas
    table.gridColor = Design.rule
    table.gridStyleMask = [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
    table.columnAutoresizingStyle = .noColumnAutoresizing
    table.setAccessibilityLabel(L("classic.table_data"))
  }
  func releaseRows() {
    table.endRowWait()
    rows = []
    table.reloadData()
  }

  /// Only used when the same metadata page still has the same set of columns.
  func updateMetadata(_ next: Cells, reconfigure: (Int) -> Bool = { _ in false }) {
    let oldCount = rows.count, common = min(oldCount, next.count)
    let changed = IndexSet((0..<common).filter { !SchemaStore.sameRow(rows[$0], next[$0]) || reconfigure($0) })
    rows = next
    table.resizeRows(from: oldCount, to: next.count)
    if !changed.isEmpty {
      table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
    }
  }

  /// Only lay out the visible part of the empty grid. These temporary headers
  /// never form a TablePreview and cannot be used for row or schema actions.
  func prepareTable(_ names: [String]) {
    guard table.waitingRows == nil else { return }
    let count = max(1, Int(ceil(boxView.bounds.width / 128)) + 1)
    let titles = names.isEmpty ? Array(repeating: "", count: count) : Array(names.prefix(count))
    if table.isEnabled || !table.tableColumns.map(\.title).elementsEqual(titles, by: SQL.sameName) {
      table.deselectAll(nil)
      let widths = titles.map { CGFloat(min(280, max(128, $0.prefix(32).count * 8 + 24))) }
      set(["columns": titles, "rows": Cells()], widths: widths)
    }
    table.isEnabled = false
    table.allowsColumnResizing = false
    table.allowsColumnReordering = false
  }

  // Keep raw values and source positions intact for selection and SQL generation.
  private var displayedTarget: String?
  private var formatCell: (([Any], Int) -> String)?
  // Same-page readbacks keep the viewport. Only a row write keeps sort marks.
  @discardableResult
  func set(
    _ data: Object, order: [Int] = [], widths: [CGFloat] = [], types: [String] = [],
    target: String? = nil, keepViewport: Bool = false, format: (([Any], Int) -> String)? = nil
  ) -> Bool {
    table.output?.cellHover.dismiss()
    if !table.isEnabled, table.output != nil {
      table.isEnabled = true
      table.allowsColumnResizing = true
    }
    formatCell = format
    let names = data.columns
    let dataColumns = table.tableColumns.drop(while: { $0.identifier.rawValue == "#" })
    let preserve =
      (target.map { SQL.sameName(displayedTarget, $0) } == true
        || (target == nil && displayedTarget == nil && (table.structure != nil || table.info != nil
          || table.output?.mode == "classic.info")))
      && dataColumns.count == names.count
      && dataColumns.allSatisfy { column in
        guard let i = Int(column.identifier.rawValue), names.indices.contains(i) else { return false }
        return SQL.sameName(column.title, names[i])
      }
    let horizontal = preserve ? boxView.contentView.bounds.minX : 0
    displayedTarget = target
    let oldCount = table.waitingRows ?? rows.count
    rows = data.rows
    let refresh = preserve && table.waitingRows != nil
    let reuse = preserve && target != nil && table.waitingRows == nil
      && (oldCount == rows.count || keepViewport) && table.output?.gridEditing.pending == false
    table.endRowWait()
    if fieldTypes != types {
      fieldTypes = types
      numericColumns = IndexSet(
        types.indices.filter {
          let family = FieldIcon.type(types[$0])
          return family == .integer || family == .decimal
        })
    }
    if !preserve {
      if table.output != nil { table.layoutState.begin() }
      for c in table.tableColumns.reversed() { table.removeTableColumn(c) }
      table.fieldColumn = 0
      let titles = data.columns
      let indices = order.isEmpty ? Array(titles.indices) : order
      for (position, i) in indices.enumerated() where titles.indices.contains(i) {
        let title = titles[i]
        let column = NSTableColumn(identifier: .init(String(i)))
        column.headerCell = ColumnTitle(textCell: title)
        column.title = title
        column.width =
          widths.indices.contains(position)
          ? widths[position]
          : CGFloat(
            min(
              360,
              max(
                98, (rows.prefix(30).map { cellText($0[i]).prefix(44).count }.max() ?? 0) * 8 + 22))
          )
        table.addTableColumn(column)
      }
      if let tab = table.output, tab.mode == "classic.table_data", let page = tab.tableSnapshot,
        target != nil { table.layoutState.restore(page) }
    }
    if refresh || reuse {
      table.resizeRows(from: oldCount, to: rows.count)
      table.refreshCells(rows, numeric: numericColumns)
    } else { table.reloadData() }
    if table.output != nil { table.layoutState.updatePin() }
    if !table.tableColumns.isEmpty {
      let clip = boxView.contentView
      if clip.bounds.minX != horizontal {
        table.scroll(NSPoint(x: horizontal, y: clip.bounds.minY))
      }
      // AppKit accounts for the pinned header when revealing the first row.
      if !refresh && !rows.isEmpty && (!preserve || !keepViewport && table.output?.mode == "classic.table_data") {
        table.scrollRowToVisible(0)
      }
      if preserve {
        let visible = table.columnIndexes(in: clip.documentVisibleRect)
        if let first = visible.first(where: { !table.tableColumns[$0].isHidden }),
          !visible.contains(table.fieldColumn) || table.tableColumns[table.fieldColumn].isHidden {
          table.fieldColumn = first
        }
      }
    }
    return refresh
  }
  func numberOfRows(in tableView: NSTableView) -> Int {
    table.output?.gridEditing.rowCount(in: tableView, data: rows.count) ?? rows.count
  }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    if column?.identifier.rawValue == "#" { return FieldTable.numberCell(row) }
    guard let column, table.displays(column), let i = Int(column.identifier.rawValue) else { return nil }
    if let input = table.output?.gridEditing.cell(tableView, row: row, column: i) { return input }
    guard rows.indices.contains(row),
      rows[row].indices.contains(i)
    else { return nil }
    if let view = table.structure?.inlineCell(row: row, index: i, title: column.title, original: rows[row][i]) {
      return view
    }
    if i == 1, let info = table.info, info.isIndexTable(table), info.data.indexes.indices.contains(row) {
      let id = NSUserInterfaceItemIdentifier("InfoIndexKind")
      let cell = table.makeView(withIdentifier: id, owner: self) as? ComparisonCell ?? ComparisonCell(id)
      let index = info.data.indexes[row]
      cell.set(index.kind, color: info.related.contains(row) ? Design.accent : Design.text,
        icon: index.symbol, emphasis: info.related.contains(row))
      return cell
    }
    if i == 2, shares.indices.contains(row) {
      let id = NSUserInterfaceItemIdentifier("SQLPierProfileShare")
      let share =
        table.makeView(withIdentifier: id, owner: self) as? StageShare
        ?? StageShare(labelWithString: "")
      share.identifier = id
      share.share = CGFloat(shares[row])
      share.stringValue = cellText(rows[row][i])
      share.font = TextRole.result.font
      share.alignment = .right
      share.needsDisplay = true
      return share
    }
    let cell = GridField.reuse(in: table, owner: self)
    if table.output != nil && formatCell == nil {
      cell.show(rows[row][i], numeric: numericColumns.contains(i))
      return cell
    }
    cell.font = TextRole.result.font
    let related = table.info?.indexes.table === table && table.info?.related.contains(row) == true
    cell.textColor = related ? Design.accent : Design.text
    if related { cell.font = NSFontManager.shared.convert(TextRole.result.font, toHaveTrait: .boldFontMask) }
    let value = formatCell?(rows[row], i) ?? cellText(rows[row][i])
    cell.stringValue = String(value.prefix(512))
    cell.toolTip = formatCell == nil && table.info == nil ? nil : cell.stringValue
    return cell
  }
}

final class RowChecks: NSView {
  weak var tab: QueryPane?
  #if SQLPIER_UI_TESTS
    private(set) var lastMarker = ""
  #endif
  private weak var drawnClip: NSClipView?
  private var drawnBounds = NSRect.zero
  override var isFlipped: Bool { true }
  init(_ tab: QueryPane) {
    self.tab = tab
    super.init(frame: .zero)
    for clip in [tab.gridBox.contentView, tab.preview.boxView.contentView] {
      clip.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(
        self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: clip)
    }
    setAccessibilityLabel(L("classic.select_all"))
    toolTip = L("layout.rowHint")
    setAccessibilityHelp(toolTip)
  }
  required init?(coder: NSCoder) { fatalError() }
  @objc private func redraw(_ note: Notification) {
    guard let tab, let clip = note.object as? NSClipView,
      clip === (tab.mode == "classic.table_data" ? tab.preview.boxView : tab.gridBox).contentView
    else { return }
    if clip !== drawnClip || clip.bounds.minY != drawnBounds.minY || clip.bounds.size != drawnBounds.size {
      needsDisplay = true
    }
  }
  override func draw(_ rect: NSRect) {
    guard let t = tab else { return }
    let browsing = t.mode == "classic.table_data"
    let table: NSTableView = browsing ? t.preview.table : t.grid
    let clip = (browsing ? t.preview.boxView : t.gridBox).contentView
    drawnClip = clip
    drawnBounds = clip.bounds
    let start = browsing ? t.tableBar.request?.offset ?? 0 : 0
    let header = table.headerView?.bounds.height ?? 24
    Design.chrome.setFill()
    rect.intersection(bounds).fill()
    let count = (table as? EditableTable)?.waitingRows
      ?? (t.gridEditing.isTable(table) ? t.gridEditing.rows.count : table.numberOfRows)
    let all = count > 0 && table.selectedRowIndexes == IndexSet(integersIn: 0..<count)
    let mark = NSRect(
      x: floor(bounds.midX) - 5.5, y: round(header / 2 - 6) + 0.5,
      width: 11, height: 11)
    let path = NSBezierPath(roundedRect: mark, xRadius: 2, yRadius: 2)
    if let selected = table.selectedRowIndexes.first, selected < count {
      Design.primary.setFill()
      path.fill()
      let tick = NSBezierPath()
      if all {
        tick.move(to: NSPoint(x: mark.midX - 3, y: mark.midY))
        tick.line(to: NSPoint(x: mark.midX - 1, y: mark.midY + 2))
        tick.line(to: NSPoint(x: mark.midX + 3, y: mark.midY - 2))
      } else {
        tick.move(to: NSPoint(x: mark.midX - 3, y: mark.midY))
        tick.line(to: NSPoint(x: mark.midX + 3, y: mark.midY))
      }
      NSColor.white.setStroke()
      tick.lineWidth = 1.5
      tick.stroke()
    } else {
      Design.muted.withAlphaComponent(0.6).setStroke()
      path.stroke()
    }
    Design.rule.setFill()
    NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
    NSRect(x: 0, y: header - 1, width: bounds.width, height: 1).fill()
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(
      rect: NSRect(x: 0, y: header, width: bounds.width, height: max(0, bounds.height - header))
    ).addClip()
    let rows = table.rows(in: clip.bounds)
    if rows.location != NSNotFound {
      for i in rows.location..<NSMaxRange(rows) {
        let row = convert(table.rect(ofRow: i), from: table)
        guard needsToDraw(NSRect(x: 0, y: row.minY, width: bounds.width, height: row.height)) else { continue }
        let selected = table.isRowSelected(i)
        if selected {
          Design.active.setFill()
          NSRect(x: 0, y: row.minY, width: bounds.width - 1, height: row.height).fill()
        }
        let inserting = t.gridEditing.visible && i == count
        let text = (inserting ? "＋" : String(start + i + 1)) as NSString
        #if SQLPIER_UI_TESTS
          if i == table.numberOfRows - 1 { lastMarker = text as String }
        #endif
        let style: [NSAttributedString.Key: Any] = [
          .font: NSFont.monospacedDigitSystemFont(
            ofSize: 11, weight: selected ? .semibold : .regular),
          .foregroundColor: selected ? Design.accent : Design.muted,
        ]
        let size = text.size(withAttributes: style)
        text.draw(
          at: NSPoint(
            x: round(bounds.width - size.width - 11),
            y: round(row.midY - size.height / 2)), withAttributes: style)
        Design.rule.setFill()
        NSRect(x: 0, y: row.maxY - 1, width: bounds.width, height: 1).fill()
      }
    }
    NSGraphicsContext.restoreGraphicsState()
  }
  private func table(for pane: QueryPane) -> NSTableView? {
    if pane.mode == "classic.table_data" && pane.previewActive { return pane.preview.table }
    return pane.canUseGrid ? pane.grid : nil
  }
  private func row(for event: NSEvent, in table: NSTableView) -> Int {
    // Row numbers are outside the table. AppKit requires both coordinates to be inside it.
    var point = table.convert(event.locationInWindow, from: nil)
    point.x = table.visibleRect.midX
    return table.row(at: point)
  }
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let t = tab, let table = table(for: t) else { return nil }
    let index = row(for: event, in: table)
    guard index >= 0 && index < table.numberOfRows else { return nil }
    guard t.gridEditing.move(to: index, column: 0) else { return nil }
    t.workspace?.owner?.selectFocus(self)
    window?.makeFirstResponder(table)
    if table === t.preview.table { return t.previewMenu(row: index, column: -1) }
    if !table.isRowSelected(index) {
      table.selectRowIndexes([index], byExtendingSelection: false)
    }
    t.grid.clearBlock()
    return t.rowMenu(index, 0, rowHeader: true)
  }
  override func mouseDown(with event: NSEvent) {
    guard let t = tab, let table = table(for: t) else { return }
    t.workspace?.owner?.selectFocus(self)
    let pt = convert(event.locationInWindow, from: nil)
    (table as? CellGrid)?.clearBlock()
    if pt.y < (table.headerView?.bounds.height ?? 24) {
      guard t.gridEditing.canLeave() else { return }
      let count = t.gridEditing.isTable(table) ? t.gridEditing.rows.count : table.numberOfRows
      if table.selectedRowIndexes == IndexSet(integersIn: 0..<count) {
        table.deselectAll(nil)
      } else {
        table.selectAll(nil)
      }
    } else {
      let i = row(for: event, in: table)
      guard i >= 0 && i < table.numberOfRows else { return }
      guard t.gridEditing.move(to: i, column: 0) else { return }
      guard !t.gridEditing.pending else { return }
      if table.isRowSelected(i) {
        table.deselectRow(i)
      } else {
        table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: true)
      }
    }
    needsDisplay = true
    window?.makeFirstResponder(table)
  }
}
