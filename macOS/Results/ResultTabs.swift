import AppKit

extension QueryPane {
  func refreshOutput() {
    tableBar.filtering.dismiss()
    previewTarget = nil
    tableBar.isHidden = true
    if workspace?.current === self { workspace?.counts.cancelIfStale() }
    if profilerPane?.isHidden == false { profilerPane?.reset() }
    let signature = "\(mode)/\(resultCount)/\(set)"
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
        let b = Button("\(count+idx+1)  " + L(key), icon) { [weak self] in self?.showSection(key) }
        b.makeContext = { [weak self] in self?.outputMenu(key) }
        if key == "classic.table_data" { b.toolTip = L("browse.help") }
        if key == "classic.profiler" && profileQueries {
          b.symbol = "chart.bar.fill"
          b.toolTip = L("perf.scope")
        }
        b.contentTintColor = idx == 2 ? Design.positive : idx == 0 ? Design.number : Design.accent
        views.append(b)
      }
      resultTabs.populate(views, selected: active)
    }
    previewFind.isHidden = true
    for b in [pager, back, next] { b.isHidden = !mode.isEmpty }
    viewChoice.title = L(textMode ? "layout.text" : "layout.grid")
    viewChoice.symbol = textMode ? "text.alignleft" : "tablecells"
    viewChoice.toolTip = L(textMode ? "classic.text" : "classic.grid")
    viewChoice.setAccessibilityLabel(viewChoice.toolTip)
    let showingGrid = mode.isEmpty && !textMode
    marks.isHidden = !showingGrid
    gridBox.isHidden = !showingGrid
    preview.boxView.isHidden = true
    detailBox.isHidden = showingGrid
    if textMode && mode.isEmpty { renderText() }
    layoutRegions()
    if workspace?.current === self { workspace?.updateRun() }
  }
  func showResult(_ index: Int) {
    guard !pendingStart, gridEditing.canLeave() else { return }
    cancelSelectionRead()
    requestNumber += 1
    mode = ""
    if index != set, index < resultCount {
      invalidateFilter()
      pages = 0
      filter.isEnabled = false
      set = index
      page = 0
      sortIndex = nil
      columnFilter = nil
      filter.stringValue = ""
      rows = []
      renderGrid()
      reloadPage()
    }
    summary.stringValue = failed || sessionLost || resultTruncated || cols.isEmpty ? message : ""
    if !job.isEmpty { updateFilterSummary() }
    refreshOutput()
  }
  func changeView(_ text: Bool) {
    guard gridEditing.canLeave() else { return }
    cancelSelectionRead()
    textMode = text
    refreshOutput()
  }
  func renderText() {
    detail.string =
      ([cols.joined(separator: "\t")] + display.map { $0.map(cellText).joined(separator: "\t") })
      .joined(separator: "\n")
  }
  /// A workspace shares one object tree between all query tabs. Rebind the
  /// visible preview after returning to the tab or changing the tree selection.
  func reconcilePreview() {
    guard let ws = workspace, ws.current === self,
      ["classic.table_data", "classic.info"].contains(mode)
    else { return }
    if gridEditing.pending {
      gridEditing.update()
      return
    }
    if let target = ws.shape?.target {
      if SQL.sameName(previewTarget, target) {
        if mode == "classic.info" { return }
        if let request = tableBar.request, tableBar.isCurrent(request),
          tableSnapshot?.request == request || previewLoading
        {
          tableBar.updateCount()
          return
        }
      }
    } else if previewTarget == nil && detail.string == L("ui.select_a_table_or_view") {
      return
    }
    showSection(mode)
  }
  func showSection(
    _ key: String, refresh: Bool = false, offset: Int? = nil,
    tableFilter: TableFilter? = nil, tableSort: TableSort? = nil
  ) {
    guard !pendingStart, !running, !pageLoading, gridEditing.canLeave() else { return }
    if key == "classic.info", mode == key, !refresh, let target = workspace?.shape?.target,
      SQL.sameName(previewTarget, target), previewActive || previewLoading
    {
      return
    }
    if key == "classic.table_data", mode == key, let ws = workspace,
      let request = tableBar.request, tableBar.isCurrent(request),
      SQL.sameName(previewTarget, request.shape.target),
      previewActive || previewLoading
    {
      guard !previewLoading, refresh || offset != nil || tableFilter != nil || tableSort != nil
      else { return }
      // Keep the displayed page bound to its request until the replacement is ready.
      cancelSelectionRead()
      requestNumber += 1
      tableBar.filtering.dismiss()
      loadTablePreview(
        request.shape, in: ws, refresh: refresh, offset: offset, filter: tableFilter,
        sort: tableSort)
      return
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
      detail.string = messages.text(
        transientFailure: statusUnknown || missingReceipt ? message : nil)
    case "ui.history":
      detail.string = QueryMessages.historyText(history)
    case "classic.profiler": displayReport()
    case "classic.table_data":
      guard let ws = workspace, let shape = ws.shape else {
        detail.string = L("ui.select_a_table_or_view")
        return
      }
      loadTablePreview(
        shape, in: ws, refresh: refresh, offset: offset, filter: tableFilter, sort: tableSort)
    case "classic.info":
      guard let ws = workspace, let shape = ws.shape
      else {
        detail.string = L("ui.select_a_table_or_view")
        return
      }
      let target = shape.target
      previewTarget = target
      let sql = ws.columnSQL(shape.table)
      detail.string = L("ui.loading_2")
      summary.stringValue = sql
      readPreview(sql, in: ws, refresh: refresh) { [weak self] response in
        guard let self else { return }
        do {
          guard let data = try response.get() as? Object else {
            throw PierError(L("ui.invalid_result"))
          }
          let focused = self.window?.firstResponder === self.detail
          guard data.rows.allSatisfy({ $0.count == data.columns.count }) else {
            throw PierError(L("ui.invalid_result"))
          }
          self.previewTarget = target
          self.preview.table.deselectAll(nil)
          self.preview.table.setAccessibilityLabel(L(key))
          self.preview.set(data)
          self.detailBox.isHidden = true
          self.preview.boxView.isHidden = false
          self.summary.stringValue = L(
            "grid.infoCount",
            ["table": target, "n": String(self.preview.rows.count)])
          self.summary.toolTip = sql
          if focused { self.window?.makeFirstResponder(self.preview.table) }
          if data.flag("truncated") { self.summary.stringValue += "  ·  " + L("ui.truncated") }
        } catch { self.detail.string = error.localizedDescription }
      }
    default: break
    }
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
  var rows = Cells()
  private(set) var fieldTypes = [String]()
  private var numericColumns = IndexSet()
  var shares = [Double]()
  func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection indexes: IndexSet)
    -> IndexSet
  {
    table.output?.gridEditing.selection(in: tableView, proposed: indexes) ?? indexes
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    table.structure?.selectionChanged()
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
  // Keep raw values and source positions intact for selection and SQL generation.
  private var displayedTarget: String?
  private var formatCell: (([Any], Int) -> String)?
  func set(
    _ data: Object, order: [Int] = [], widths: [CGFloat] = [], types: [String] = [],
    target: String? = nil, format: (([Any], Int) -> String)? = nil
  ) {
    formatCell = format
    let preserve =
      target.map { SQL.sameName(displayedTarget, $0) } == true
      && table.tableColumns.map(\.title).elementsEqual(data.columns, by: SQL.sameName)
    let horizontal = preserve ? boxView.contentView.bounds.minX : 0
    displayedTarget = target
    rows = data.rows
    if fieldTypes != types {
      fieldTypes = types
      numericColumns = IndexSet(
        types.indices.filter {
          let family = FieldIcon.type(types[$0])
          return family == .integer || family == .decimal
        })
    }
    if !preserve {
      for c in table.tableColumns { table.removeTableColumn(c) }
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
    }
    table.reloadData()
    if !table.tableColumns.isEmpty {
      let clip = boxView.contentView
      if clip.bounds.minX != horizontal {
        table.scroll(NSPoint(x: horizontal, y: clip.bounds.minY))
      }
      // AppKit accounts for the pinned header when revealing the first row.
      if !rows.isEmpty { table.scrollRowToVisible(0) }
      if preserve {
        let visible = table.columnIndexes(in: clip.documentVisibleRect)
        if let first = visible.first, !visible.contains(table.fieldColumn) {
          table.fieldColumn = first
        }
      }
    }
  }
  func numberOfRows(in tableView: NSTableView) -> Int {
    table.output?.gridEditing.rowCount(in: tableView, data: rows.count) ?? rows.count
  }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard let column, let i = Int(column.identifier.rawValue) else { return nil }
    if let input = table.output?.gridEditing.cell(tableView, row: row, column: i) { return input }
    guard rows.indices.contains(row),
      rows[row].indices.contains(i)
    else { return nil }
    if let view = table.structure?.inlineCell(row: row, index: i, title: column.title) {
      return view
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
    let id = NSUserInterfaceItemIdentifier("Preview")
    let cell =
      table.makeView(withIdentifier: id, owner: self) as? GridField
      ?? GridField(labelWithString: "")
    cell.identifier = id
    if table.output != nil && formatCell == nil {
      cell.show(rows[row][i])
      if numericColumns.contains(i) { cell.alignment = .right }
      return cell
    }
    cell.font = TextRole.result.font
    cell.textColor = Design.text
    let value = formatCell?(rows[row], i) ?? cellText(rows[row][i])
    cell.stringValue = String(value.prefix(512))
    cell.toolTip = formatCell == nil ? nil : cell.stringValue
    return cell
  }
}

final class RowChecks: NSView {
  weak var tab: QueryPane?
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
  @objc func redraw() { needsDisplay = true }
  override func draw(_ rect: NSRect) {
    guard let t = tab else { return }
    let browsing = t.mode == "classic.table_data"
    let table: NSTableView = browsing ? t.preview.table : t.grid
    let clip = (browsing ? t.preview.boxView : t.gridBox).contentView
    let start = browsing ? t.tableBar.request?.offset ?? 0 : 0
    let header = table.headerView?.bounds.height ?? 24
    Design.chrome.setFill()
    rect.intersection(bounds).fill()
    let count = t.gridEditing.isTable(table) ? t.gridEditing.rows.count : table.numberOfRows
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
        let selected = table.isRowSelected(i)
        if selected {
          Design.active.setFill()
          NSRect(x: 0, y: row.minY, width: bounds.width - 1, height: row.height).fill()
        }
        let inserting = t.gridEditing.visible && i == t.gridEditing.rows.count
        let text = (inserting ? "＋" : String(start + i + 1)) as NSString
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
    t.grid.refreshSelection()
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
    (table as? CellGrid)?.refreshSelection()
    needsDisplay = true
    window?.makeFirstResponder(table)
  }
}
