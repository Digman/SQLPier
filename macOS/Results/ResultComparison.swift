import AppKit

extension MainWindow {
  func compare(fetch: FieldStream.Fetch? = nil) {
    guard let window, window.attachedSheet == nil else { return }
    let panes = content.arrangedSubviews.compactMap { ($0 as? Workspace)?.current }
    guard peer != nil, panes.count == 2, panes.allSatisfy(\.canCompareData) else {
      notice(L("ui.split_the_window_and_load_query"))
      return
    }
    let previous = resultsComparison
    if let previous, previous.matches(panes) {
      previous.panel.displayTool()
      return
    }
    let inputs = panes.map(ComparisonInput.init)
    let targets = zip(panes, inputs).map { ComparisonTarget($0, input: $1) }

    func capture(_ progress: Progress?) throws -> [ResultSlice] {
      var remaining = 32 << 20
      return try inputs.map { input in
        let values = try input.source.resolve(
          input.rows, remaining: &remaining,
          overflow: L("large.compareLimit"), progress: progress, fetch: fetch)
        return try ResultSlice(
          name: input.name, columns: input.columns, rows: values,
          primary: input.primary)
      }
    }
    let present: (Result<[ResultSlice], Error>) -> Void = { [weak self, weak window] result in
      guard let self, self.resultsComparison === previous, let window, window.attachedSheet == nil, window.isVisible,
        panes == self.content.arrangedSubviews.compactMap({ ($0 as? Workspace)?.current }),
        zip(panes, targets).allSatisfy({ pane, target in pane.canCompareData && target.matches(pane) })
      else { return }
      do {
        let values = try result.get()
        // 新快照成功后再替换旧页，取消或补读失败不破坏已有比较。
        previous?.close()
        guard self.resultsComparison == nil else { return }
        let sheet = ResultComparison(values[0], values[1])
        sheet.targets = targets
        if values[0].primary == values[1].primary, !values[0].primary.isEmpty {
          sheet.selectKey(values[0].primary)
        }
        self.resultsComparison = sheet
        sheet.panel.present(in: self, for: self.tab, retaining: sheet, page: .comparison, cancel: { [weak sheet] in sheet?.close() }) {
          [weak self] _ in self?.resultsComparison = nil
        }
      } catch { notice(L("ui.compare_both_results"), error.localizedDescription) }
    }
    if inputs.contains(where: { $0.rows.containsDeferred }) {
      ResultRead(L("large.comparing")).run(
        in: window, work: { try capture($0) }, completion: present)
    } else {
      present(Result { try capture(nil) })
    }
  }
}

final class ResultComparePanel: ToolPanel {
  weak var owner: ResultComparison?
  override func cancelOperation(_ sender: Any?) { owner?.close() }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if Shortcuts.shared.matches("ui.find", Chord(event)), let owner {
      owner.focusSearch()
      return true
    }
    if Chord(event) == Chord("w", .command) {
      owner?.close()
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

/// One immutable snapshot per side. Filtering, swapping and viewing values
/// never query a database or modify the editor's result or current selection.
final class ResultComparison: NSObject, NSTableViewDataSource, NSTableViewDelegate,
  NSSearchFieldDelegate
{
  typealias Pair = ResultDifference.Pair
  typealias Status = ResultDifference.Status
  let panel = ResultComparePanel(
    contentRect: NSRect(x: 0, y: 0, width: 950, height: 588),
    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  let root = Panel(Design.canvas), headline = Panel(Design.surface),
    tools = Panel(.windowBackgroundColor)
  let bottom = Panel(.windowBackgroundColor), info = Panel(Design.surface)
  let labels = [label("", 12, .medium), label("", 12, .medium)]
  let side = [label("", 11, .semibold), label("", 11, .semibold)]
  let match = popup([]), matchTitle = label(L("compare.match"), 12, .medium)
  let filter = popup([L("diff.changes"), L("diff.all")] + Status.allCases.map(\.title))
  let search = NSSearchField()
  let rows = NSTableView(), fields = NSTableView()
  lazy var grid = scrollPane(rows, horizontal: false)
  lazy var details = scrollPane(fields, horizontal: false)
  let status = label("", 11.5, .medium), meta = label("", 11.5), detail = label("", 12, .medium)
  let hint = label(L("diff.detailHint"), 11), empty = label("", 13, .medium)
  lazy var swap = Button(icon: "arrow.left.arrow.right", tip: L("diff.swap")) { [weak self] in
    self?.swapSides()
  }
  lazy var sync = NSButton(title: L("sync.preview"), target: self, action: #selector(previewSync))
  var targets = [ComparisonTarget]() { didSet { updateSync() } }
  lazy var copy = NSButton(title: L("diff.copyTable"), target: self, action: #selector(copyRows))
  lazy var done = NSButton(title: L("ui.close"), target: self, action: #selector(close))
  private(set) var delta: ResultDifference
  private(set) var pairs = [Pair](), visible = [Pair]()
  private var options = [[Int]](), names = [String](), issue = ""
  var key: [Int] {
    options.indices.contains(match.indexOfSelectedItem) ? options[match.indexOfSelectedItem] : []
  }
  var current: Pair? {
    visible.indices.contains(rows.selectedRow) ? visible[rows.selectedRow] : nil
  }

  init(_ a: ResultSlice, _ b: ResultSlice) {
    delta = ResultDifference(a: a, b: b)
    super.init()
    panel.title = L("ui.compare_filtered_pages_order_independent")
    panel.isReleasedWhenClosed = false
    panel.contentMinSize = NSSize(width: 774, height: 458)
    panel.contentView = root
    panel.owner = self
    root.add(headline, tools, grid, info, details, bottom, empty)
    headline.edges = .minYEdge
    tools.edges = .minYEdge
    info.edges = .maxYEdge
    bottom.edges = .maxYEdge
    headline.add(labels[0], labels[1], side[0], side[1], swap)
    tools.add(matchTitle, match, filter, search, status)
    info.add(detail, hint)
    bottom.add(meta, sync, copy, done)
    rows.allowsMultipleSelection = true
    for (i, title) in [L("compare.left"), L("compare.right")].enumerated() {
      side[i].stringValue = title
      side[i].textColor = i == 0 ? Design.number : Design.positive
    }
    for item in [hint, meta, status] { item.textColor = .secondaryLabelColor }
    empty.alignment = .center
    empty.textColor = .secondaryLabelColor
    hint.alignment = .right
    match.setAccessibilityLabel(L("compare.match"))
    match.target = self
    match.action = #selector(matchRows)
    filter.setAccessibilityLabel(L("diff.status"))
    filter.target = self
    filter.action = #selector(apply)
    search.placeholderString = L("compare.search")
    search.setAccessibilityLabel(L("compare.search"))
    search.delegate = self
    search.sendsSearchStringImmediately = true
    copy.toolTip = L("diff.copyHint")
    done.useLocalKey("\r")
    done.refreshLocalHint(Chord("w", .command))
    Shortcuts.shared.hints.watch(search, title: L("compare.search"), ids: ["ui.find"])
    configure(
      rows,
      [
        L("diff.status"), L("compare.leftRow"), L("compare.rightRow"), L("compare.value"),
        L("compare.difference"),
      ])
    configure(fields, [L("compare.column"), L("compare.left"), L("compare.right")])
    fields.target = self
    fields.doubleAction = #selector(showValue)
    root.onResize = { [weak self] in self?.layout() }
    layout()
    reset(key: [])
  }

  private func configure(_ table: NSTableView, _ titles: [String]) {
    table.style = .fullWidth
    table.usesAlternatingRowBackgroundColors = true
    table.allowsColumnReordering = false
    table.columnAutoresizingStyle = .noColumnAutoresizing
    table.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
    table.intercellSpacing = NSSize(width: 0, height: 1)
    table.rowHeight = table === rows ? 27 : 24
    for (i, title) in titles.enumerated() {
      let c = NSTableColumn(identifier: .init(String(i)))
      c.headerCell = ColumnTitle(textCell: title)
      c.title = title
      c.minWidth = 54
      c.isEditable = false
      table.addTableColumn(c)
    }
    table.dataSource = self
    table.delegate = self
  }

  func layout() {
    let w = root.bounds.width
    let h = root.bounds.height
    let half = (w - 76) / 2
    headline.box(0, h - 64, w, 64)
    for i in 0...1 {
      let x = i == 0 ? CGFloat(16) : w / 2 + 24
      side[i].box(x, 36, half, 19)
      labels[i].box(x, 11, half, 20)
    }
    swap.iconBox(w / 2 - 14, 17)
    tools.box(0, h - 111, w, 47)
    matchTitle.box(14, 13, 68, 20)
    match.box(82, 9, 174, 29)
    status.box(266, 13, w - 620, 20)
    filter.box(w - 342, 9, 131, 29)
    search.box(w - 202, 11, 188, 26)
    let attr = max(117, min(floor((h - 190) * 0.46), 258))
    grid.box(0, attr + 78, w, h - attr - 189)
    empty.box(18, grid.frame.midY - 18, w - 36, 25)
    info.box(0, attr + 46, w, 32)
    detail.box(14, 6, w - 350, 19)
    hint.box(w - 343, 6, 326, 19)
    details.box(0, 46, w, attr)
    bottom.box(0, 0, w, 46)
    let edge = DialogActions(width: w, centerY: 22).trailing([(sync, 154), (copy, 132), (done, 93)])
    meta.box(15, 12, edge - 15 - DialogActions.gap, 21)
    let remainder = grid.contentSize.width - 284
    let keyWidth = floor(remainder * 0.47)
    for (c, width) in zip(rows.tableColumns, [110, 87, 87, keyWidth, remainder - keyWidth]) {
      c.width = width
    }
    let valueWidth = floor((details.contentSize.width - 210) / 2)
    for (c, width) in zip(fields.tableColumns, [210, valueWidth, valueWidth]) { c.width = width }
  }
  func swapSides() {
    let original = key
    delta = ResultDifference(a: delta.b, b: delta.a)
    targets.reverse()
    reset(key: original)
  }
  func selectKey(_ key: [Int]) {
    guard let i = options.firstIndex(of: key) else { return }
    match.selectItem(at: i)
    matchRows()
  }
  private func reset(key: [Int]) {
    options = delta.keys
    names = delta.names
    for (label, source) in zip(labels, [delta.a, delta.b]) {
      label.stringValue = source.name
      label.toolTip = source.name
    }
    match.removeAllItems()
    for columns in options {
      if columns.isEmpty {
        match.addItem(withTitle: L("compare.whole"))
      } else if columns.count > 1 {
        match.addItem(withTitle: L("compare.primary"))
      } else {
        match.addItem(withTitle: "\(columns[0]+1) · \(names[columns[0]])")
      }
    }
    match.selectItem(at: options.firstIndex(of: key) ?? 0)
    matchRows()
  }

  @objc func matchRows() {
    issue = ""
    do { pairs = try delta.pairs(key: key) } catch {
      pairs = []
      issue = error.localizedDescription
    }
    apply()
  }
  func focusSearch() {
    guard let window = search.window, (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
      window.makeFirstResponder(search) else { return }
    search.currentEditor()?.selectAll(nil)
  }

  private var appliedSearch = ""
  func controlTextDidChange(_ obj: Notification) {
    guard (search.currentEditor() as? NSTextView)?.hasMarkedText() != true,
      !SQL.sameName(appliedSearch, search.stringValue) else { return }
    apply()
  }
  private func caption(_ pair: Pair) -> String {
    let row = pair.left.map { delta.a.rows[$0] } ?? pair.right.map { delta.b.rows[$0] } ?? []
    let index = key.isEmpty ? Array(row.indices.prefix(4)) : key
    let suffix = key.isEmpty && row.count > index.count ? "  …" : ""
    return index.map { row[$0].render(limit: 72) }.joined(separator: " · ") + suffix
  }
  private func differences(_ pair: Pair) -> String {
    if pair.changed.isEmpty { return pair.status == .same ? "—" : pair.status.title }
    return pair.changed.map { names[$0] }.joined(separator: ", ")
  }
  @objc func apply() {
    let index = filter.indexOfSelectedItem
    let term = search.stringValue
    appliedSearch = term
    visible = pairs.filter { p in
      guard index == 1 || (index == 0 ? p.status != .same : p.status.rawValue == index - 2)
      else { return false }
      if term.isEmpty || differences(p).localizedCaseInsensitiveContains(term) { return true }
      return (0..<delta.width).contains { col in
        let (a, b) = delta.values(p, column: col)
        return [a, b].contains { $0?.render().localizedCaseInsensitiveContains(term) == true }
      }
    }
    let changed = pairs.filter { $0.status != .same }.count
    let same = issue.isEmpty && changed == 0 && (0..<delta.width).allSatisfy(delta.common)
    let headers = (0..<delta.width).allSatisfy(delta.common)
    meta.textColor =
      !headers || !issue.isEmpty ? Design.number : same ? Design.positive : Design.muted
    meta.stringValue =
      !issue.isEmpty
      ? issue
      : !headers
        ? L("compare.headers")
        : same
          ? L("ui.current_pages_match") : L("compare.scope", ["n": String(changed)])
    meta.toolTip = meta.stringValue
    status.stringValue = L(
      "diff.count", ["shown": String(visible.count), "total": String(pairs.count)])
    copy.isEnabled = !visible.isEmpty
    empty.isHidden = !visible.isEmpty
    empty.stringValue =
      !issue.isEmpty
      ? issue : same && index == 0 ? L("ui.current_pages_match") : L("diff.noMatches")
    rows.reloadData()
    if visible.isEmpty {
      rows.deselectAll(nil)
    } else {
      rows.selectRowIndexes([0], byExtendingSelection: false)
      rows.scrollRowToVisible(0)
    }
    inspect()
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    if notification.object as? NSTableView === rows { inspect() }
  }
  private var selectedPairs: [Pair] {
    rows.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil }
  }
  private var destination: DataSync? {
    guard targets.count == 2, targets[0].lite == targets[1].lite,
      let source = targets[1].source else { return nil }
    return DataSync(target: source.shape.target, fields: source.fields,
      primary: source.keys, lite: source.shape.lite)
  }

  private func updateSync() {
    let selected = selectedPairs
    let deleting = !selected.isEmpty && selected.allSatisfy { $0.status == .right }
    let canWrite = destination?.canMatch(delta, key: key) == true
    let validRows = deleting || selected.allSatisfy { $0.status == .left || $0.status == .changed }
    sync.title = L(deleting ? "sync.previewDelete" : "sync.preview")
    sync.isEnabled = canWrite && RowBudget.changes.contains(selected.count) && validRows
    sync.toolTip = L(!canWrite ? "sync.keys" : deleting ? "sync.right" : "sync.choose")
  }

  // 字段定义可能在结果之后到达；行没变也要重新识别主键和可写目标。
  func matches(_ panes: [QueryPane]) -> Bool {
    guard panes.count == 2, targets.count == 2,
      delta.a.primary == panes[0].comparisonPrimary, delta.b.primary == panes[1].comparisonPrimary
    else { return false }
    return zip(targets, panes).allSatisfy { target, pane in
      guard target.matches(pane) else { return false }
      return target.source?.matches(pane) ?? (pane.comparisonDestination == nil)
    }
  }

  private var sourcesCurrent: Bool {
    guard let owner = panel.host, owner.resultsComparison === self, owner.peer != nil,
      targets.count == 2, let destination = targets[1].pane,
      targets[1].source?.matches(destination) == true else { return false }
    let sides = owner.content.arrangedSubviews.compactMap { $0 as? Workspace }
    return targets.allSatisfy { target in
      guard let ws = target.workspace, sides.contains(where: { $0 === ws }),
        ws.activeTool == nil || ws.activeTool === panel, let pane = ws.current else { return false }
      return target.matches(pane)
    }
  }

  @objc private func previewSync() {
    guard let destination, sync.isEnabled else { return }
    let target = targets[1]
    guard let ws = target.workspace, sourcesCurrent else {
      notice(L("structure.changed"))
      return
    }
    let selection = selectedPairs
    do {
      let plan = try destination.plan(delta, key: key, selected: selection,
        deleting: selection.first?.status == .right)
      plan.review(in: ws, target: delta.b.name) { sourcesCurrent && targets[1] === target }
    } catch { notice(L("sync.title"), error.localizedDescription) }
  }

  private func inspect() {
    updateSync()
    fields.reloadData()
    let selection = current
    detail.stringValue = selection.map { caption($0) } ?? L("compare.select")
    detail.toolTip = detail.stringValue
    hint.isHidden = selection == nil
    if let selection { fields.scrollRowToVisible(selection.changed.first ?? 0) }
  }
  @objc func close() { panel.finishTool() }

  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: tableView, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int {
    tableView === rows ? visible.count : current == nil ? 0 : delta.width
  }
  func tableView(_ table: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard let id = tableColumn?.identifier, let i = Int(id.rawValue) else { return nil }
    let cell =
      table.makeView(withIdentifier: id, owner: self) as? ComparisonCell ?? ComparisonCell(id)
    if table === rows {
      guard visible.indices.contains(row) else { return nil }
      let p = visible[row]
      let color: NSColor
      let icon: String
      switch p.status {
      case .left:
        color = Design.number
        icon = "arrow.left.circle.fill"
      case .right:
        color = Design.positive
        icon = "arrow.right.circle.fill"
      case .changed:
        color = Design.accent
        icon = "pencil.circle.fill"
      case .same:
        color = Design.muted
        icon = "equal.circle"
      }
      switch i {
      case 0: cell.set(p.status.title, color: color, icon: icon, emphasis: true)
      case 1, 2: cell.set(p.position(i == 1 ? p.left : p.right), color: Design.muted, code: true)
      case 3: cell.set(caption(p), code: true)
      default: cell.set(differences(p), color: color)
      }
    } else {
      guard let p = current, names.indices.contains(row) else { return nil }
      let (l, r) = delta.values(p, column: row)
      if i == 0 {
        cell.set(
          names[row], color: delta.common(row) ? Design.text : Design.number, emphasis: l != r)
      } else {
        let value = i == 1 ? l : r
        cell.set(
          value?.render(limit: 260) ?? "—",
          color: value == nil
            ? Design.muted : l == r ? Design.text : i == 1 ? Design.number : Design.positive,
          code: true)
      }
    }
    return cell
  }
  @objc private func showValue() {
    let i = fields.clickedRow
    guard names.indices.contains(i), let p = current else { return }
    let (l, r) = delta.values(p, column: i)
    let text = [L("compare.left"), l?.render() ?? "—", "", L("compare.right"), r?.render() ?? "—"]
      .joined(separator: "\n")
    showText(names[i], text)
  }
  func report() -> String {
    var lines = [
      [
        L("diff.status"), L("compare.leftRow"), L("compare.rightRow"),
        L("compare.column"), L("compare.left"), L("compare.right"),
      ].joined(separator: "\t")
    ]
    for p in visible {
      for i in 0..<delta.width {
        let (a, b) = delta.values(p, column: i)
        if p.status == .changed && a == b && delta.common(i) { continue }
        lines.append(
          [
            p.status.title, p.position(p.left), p.position(p.right), String(reflecting: names[i]),
            a?.render() ?? "—", b?.render() ?? "—",
          ].joined(separator: "\t"))
      }
    }
    return lines.joined(separator: "\n")
  }
  @objc private func copyRows() { if !visible.isEmpty { clipboard(report()) } }
}
