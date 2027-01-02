import AppKit

/// The table cursor has its own result, pagination, selection and filter.
/// Reads in a pending transaction borrow the pane's session, never its job.
struct TablePreviewRequest: Equatable {
  static let sizes = [100, 250, 500]
  let shape: TableShape
  let revision: Int
  let refresh: Int
  let offset: Int
  let limit: Int
  var filter: TableFilter = .none
  var sort: TableSort = .none
  var navigation: TableNavigation?

  var projection: TableFieldProjection?

  var sql: String { select(projection?.list ?? "*") }
  var fullSQL: String { select("*") }

  private func select(_ columns: String) -> String {
    var statement = "SELECT " + columns + " FROM " + shape.target + filter.clause
    if let cursor = navigation?.predicate {
      statement += (filter.isEmpty ? " WHERE " : " AND ") + cursor
    }
    statement += (navigation?.order ?? sort.clause) + " LIMIT \(limit + 1)"
    if navigation?.predicate == nil { statement += " OFFSET \(offset)" }
    return statement
  }

  func sameObject(_ shape: TableShape, revision: Int, refresh: Int) -> Bool {
    self.revision == revision && self.refresh == refresh && self.shape.view == shape.view
      && self.shape.lite == shape.lite && SQL.sameName(self.shape.database, shape.database)
      && SQL.sameName(self.shape.table, shape.table)
  }
  static func == (left: Self, right: Self) -> Bool {
    left.offset == right.offset && left.limit == right.limit && left.filter == right.filter
      && left.sort == right.sort
      && left.sameObject(right.shape, revision: right.revision, refresh: right.refresh)
  }

  func page(_ data: Object) throws -> TablePreview {
    guard !data.flag("truncated") else { throw PierError(L("browse.clipped")) }
    guard !data.columns.isEmpty, let rows = data["rows"] as? Cells,
      rows.count <= limit + 1, rows.allSatisfy({ $0.count == data.columns.count })
    else { throw PierError(L("ui.invalid_result")) }
    var slice = Array(rows.prefix(limit))
    let reversed = navigation?.backwards == true
    if reversed { slice.reverse() }
    return TablePreview(
      request: self, columns: data.columns, rows: slice,
      more: reversed || rows.count > limit, typed: data.flag("typed"))
  }
}

struct TablePreview {
  // This follows the page through tab switches and F5. Only loading a new
  // page can make a draft for a reclassified object editable again.
  enum CatalogState { case current, checking, changed }
  enum Keys: Equatable { case current, stale, reading(UUID) }
  let snapshotID = UUID()
  let request: TablePreviewRequest
  let columns: [String]
  let rows: Cells
  let more: Bool
  var typed: Bool = false
  var inlineLimit = Int.max
  var cache: TableCellCache?
  var source: ResultPage {
    ResultPage(job: cache?.job ?? "", set: 0, page: request.offset / request.limit, tableCache: cache)
  }
  var fields: Cells = []
  var rowIDColumn: Int?
  var uniqueKey = [Int]()
  var metadataIssue: String?
  var catalogState: CatalogState = .current
  var emptied = false
  var keys: Keys = .current
  var range: String {
    guard !rows.isEmpty else { return L("browse.none") }
    return L(
      "browse.location",
      ["first": String(request.offset + 1), "last": String(request.offset + rows.count)])
  }
}

final class TableBrowseBar: NSView {
  weak var tab: QueryPane?
  lazy var filtering = TableFilterControls(self)
  let target = label("", 11.5, .medium), range = label("", 11)
  private let icon = NSImageView(), separator = Panel(Design.rule)
  private(set) var activity: NSProgressIndicator?
  let size = popup(TablePreviewRequest.sizes.map { L("browse.perPage", ["n": String($0)]) })
  private(set) var request: TablePreviewRequest?
  private(set) var more = false
  private(set) lazy var total = Button("—", tip: L("counts.help")) {
    [weak self] in
    guard let self, let request, self.isCurrent(request), let ws = tab?.workspace,
      let node = ws.browserNode
    else { return }
    if ws.counts.counting(node) { ws.counts.cancel() } else { ws.counts.exact(browser: true) }
  }
  private lazy var previous = Button(icon: "chevron.left", tip: L("ui.previous_page")) {
    [weak self] in self?.move(-1)
  }
  private lazy var next = Button(icon: "chevron.right", tip: L("ui.next_page")) { [weak self] in
    self?.move(1)
  }
  private lazy var refresh = Button(icon: "arrow.clockwise", tip: L("ui.refreshView"), shortcut: Shortcuts.refreshView) {
    [weak self] in self?.tab?.refreshView("classic.table_data")
  }
  private lazy var separate: Button = Button(
    icon: "plus.square.on.square", tip: L("browse.keep")
  ) { [weak self] in
    guard let self, let tab, let ws = tab.workspace, let request, self.isCurrent(request) else {
      return
    }
    if tab.isTablePage {
      pageActions()?.popUp(positioning: nil, at: NSPoint(x: 0, y: separate.bounds.maxY), in: separate)
    } else { ws.openTable(request.shape) }
  }
  var limit: Int { TablePreviewRequest.sizes[max(0, size.indexOfSelectedItem)] }

  init(_ pane: QueryPane) {
    tab = pane
    super.init(frame: .zero)
    isHidden = true
    target.lineBreakMode = .byTruncatingMiddle
    target.textColor = Design.text
    icon.contentTintColor = Design.accent
    icon.imageScaling = .scaleProportionallyUpOrDown
    range.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    range.textColor = Design.muted
    range.alignment = .center
    range.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(jump)))
    range.lineBreakMode = .byTruncatingMiddle
    size.controlSize = .small
    size.isBordered = false
    size.font = .systemFont(ofSize: 11)
    size.setAccessibilityLabel(L("browse.size"))
    size.toolTip = L("browse.size")
    size.target = self
    size.action = #selector(changeSize)
    separate.font = .systemFont(ofSize: 11, weight: .medium)
    separate.setAccessibilityLabel(L("menu.stickyTab"))
    total.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    total.alignsLeading = true
    add(
      icon, target, separator, range, previous, next, size, refresh, separate, total,
      filtering.search, filtering.button, filtering.matches)
  }
  required init?(coder: NSCoder) { fatalError() }

  func showActivity() {
    guard activity == nil else { return }
    let spinner = NSProgressIndicator()
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isIndeterminate = true
    spinner.setAccessibilityLabel(L("ui.loading_2"))
    spinner.box(12, 10, 16, 16)
    icon.isHidden = true
    addSubview(spinner)
    activity = spinner
    spinner.startAnimation(nil)
    tab?.gridEditing.update()
  }

  func stopActivity() {
    guard let activity else { return }
    activity.stopAnimation(nil)
    activity.removeFromSuperview()
    self.activity = nil
    icon.isHidden = false
  }

  func isCurrent(_ value: TablePreviewRequest) -> Bool {
    guard let tab, tab.mode == "classic.table_data", let ws = tab.workspace,
      ws.current === tab, !tab.closedSession, let shape = ws.browserShape
    else { return false }
    return value.sameObject(shape, revision: ws.profile.num("revision"), refresh: ws.refreshID)
  }
  var interactiveRequest: TablePreviewRequest? {
    guard let request, isCurrent(request), !isHidden, let tab, !tab.pendingStart,
      !tab.running, !tab.pageLoading, !tab.previewLoading, !tab.gridEditing.pending,
      tab.window?.attachedSheet == nil, let ws = tab.workspace, ws.activeTool == nil, ws.owner?.active === ws
    else { return nil }
    return request
  }

  func show(_ value: TablePreviewRequest, page: TablePreview? = nil, failed: Bool = false) {
    let same =
      request?.sameObject(value.shape, revision: value.revision, refresh: value.refresh) == true
    request = value
    let dedicated = tab?.isTablePage == true
    separate.symbol = dedicated ? "ellipsis.circle" : "plus.square.on.square"
    separate.toolTip = L(dedicated ? "browse.actions" : "browse.keep")
    separate.setAccessibilityLabel(separate.toolTip)
    isHidden = false
    let loading = page == nil && !failed
    filtering.update(value, page: page, sameObject: same)
    updateCount(loading: loading)
    icon.image = NSImage(
      systemSymbolName: value.shape.view ? "eye" : "tablecells",
      accessibilityDescription: nil)
    target.stringValue = value.shape.table
    target.toolTip = value.shape.target + "\n" + L("browse.help")
    icon.toolTip = target.toolTip
    if let page, !page.rows.isEmpty {
      range.stringValue = "\(value.offset + 1)–\(value.offset + page.rows.count)"
    } else {
      range.stringValue = loading ? "…" : "—"
    }
    range.toolTip = page?.range ?? range.stringValue
    range.setAccessibilityLabel(range.toolTip)
    more = page?.more == true
    setAvailable(!loading)
    needsLayout = true
    if page == nil || tab?.preview.boxView.isHidden == true { tab?.layoutRegions() }
  }
  func setAvailable(_ available: Bool) {
    if let request, request.limit != limit,
      let index = TablePreviewRequest.sizes.firstIndex(of: request.limit)
    {
      size.selectItem(at: index)
    }
    if tab?.previewLoading != true || tab?.previewActive != true {
      previous.isEnabled = available && (request?.offset ?? 0) > 0
      next.isEnabled = available && more
    }
    refresh.isEnabled = available
    size.isEnabled = available
    filtering.setAvailable(available)
  }
  func updateCount(loading: Bool = false) {
    guard let request, isCurrent(request), let ws = tab?.workspace, let node = ws.browserNode else {
      return
    }
    total.title = ws.counts.toolbarTitle(node, loading: loading)
    total.toolTip = ws.counts.tooltip(node)
    let summary = ws.counts.summary(node, besideMatches: !request.filter.isEmpty)
    total.setAccessibilityLabel(summary)
    total.setAccessibilityHelp(ws.counts.actionHint(node))
    total.needsDisplay = true
  }

  @objc private func changeSize() {
    tab?.showSection("classic.table_data", refresh: true, offset: 0)
  }

  func addSizes(to menu: NSMenu) {
    for (index, value) in TablePreviewRequest.sizes.enumerated() {
      let item = CommandItem(L("browse.perPage", ["n": String(value)])) { [weak self] in
        guard let self, self.size.isEnabled, self.limit != value, let request,
          self.isCurrent(request)
        else { return }
        self.size.selectItem(at: index)
        self.changeSize()
      }
      item.state = limit == value ? .on : .off
      menu.addItem(item)
    }
  }
  func pageActions() -> NSMenu? {
    guard let tab, tab.isTablePage, let request = interactiveRequest else { return nil }
    let menu = NSMenu()
    menu.entry("browse.jump", "arrow.right.to.line") { [weak self] in self?.jump() }
    menu.entry("browse.resetColumns", "rectangle.split.3x1") { [weak tab] in
      tab?.resetPreviewColumns()
    }
    menu.entry("browse.inSQL", "chevron.left.forwardslash.chevron.right") { [weak tab] in
      tab?.workspace?.openTableResult(request.shape)
    }
    menu.divide()
    menu.entry("ui.export_results", "tray.and.arrow.up", tab.canExportPreview) { [weak tab] in
      tab?.exportPreview(as: nil)
    }
    menu.requireTarget { [weak self] in self?.interactiveRequest == request }
    return menu
  }

  @objc private func jump() {
    guard let before = interactiveRequest,
      let raw = inputValue(L("browse.jump"), detail: before.shape.target, placeholder: "1",
        action: L("browse.go"), symbol: "arrow.right.to.line", initial: String(before.offset + 1)),
      interactiveRequest == before else { return }
    guard let row = Int(raw.trimmingCharacters(in: .whitespaces)), row > 0,
      row < Int.max - 1000 else {
      notice(L("browse.invalidRow"))
      return
    }
    tab?.showSection("classic.table_data", refresh: true, offset: row - 1)
  }

  private func move(_ direction: Int) {
    guard let request = interactiveRequest, direction < 0 ? request.offset > 0 : more else { return }
    tab?.showSection(
      "classic.table_data", refresh: true,
      offset: max(0, request.offset + direction * request.limit))
  }

  private var paged: Bool { (request?.offset ?? 0) > 0 || more }
  private var rangeWidth: CGFloat {
    guard paged else { return 0 }
    return bounds.width < 560 ? 76 : 112
  }
  private var pageWidth: CGFloat {
    bounds.width < 540 ? 0 : min(100, max(70, size.intrinsicContentSize.width + 4))
  }
  private var toolsStart: CGFloat {
    bounds.width - 64 - pageWidth - (paged ? rangeWidth + 56 : 0)
  }
  var filterArea: NSRect {
    // 匹配数和表名共用左侧空间，提交条件不改变搜索框的显示门槛。
    let width = min(190, toolsStart - 251)
    guard width >= 126 else { return .zero }
    return NSRect(x: toolsStart - width - 36, y: 5, width: width, height: 25)
  }
  var gutter: CGFloat {
    let digits = String((request?.offset ?? 0) + (request?.limit ?? limit)).count
    return max(42, CGFloat(digits * 7 + 18))
  }
  override func layout() {
    super.layout()
    let edge = ToolbarGeometry.button
    separate.iconBox(bounds.width - 4 - edge, 3)
    refresh.iconBox(separate.frame.minX - edge, 3)
    size.isHidden = pageWidth == 0
    size.box(refresh.frame.minX - 4 - pageWidth, 5, pageWidth, 25)
    for item: NSView in [next, previous, range] { item.isHidden = !paged }
    previous.iconBox(toolsStart, 3)
    range.centerPageNumber(x: previous.frame.maxX, width: rangeWidth, middle: previous.frame.midY)
    next.iconBox(previous.frame.maxX + rangeWidth, 3)

    filtering.button.iconBox(toolsStart - 33, 3)
    filtering.search.isHidden = filterArea.isEmpty
    filtering.search.frame = filterArea
    let available = max(0, (filterArea.isEmpty ? toolsStart - 33 : filterArea.minX) - 8)
    let matched = filtering.matches
    let showMatches = request?.filter.isEmpty == false
    let matchesWidth =
      showMatches ? min(max(0, available - 82), matched.intrinsicContentSize.width) : 0
    // Reserve space independently of the count. Use spare room for longer numbers.
    let contentWidth = max(0, available - matchesWidth - 54)
    let totalRoom = contentWidth - 43
    var totalWidth = totalRoom >= 44 ? min(totalRoom, 92) : 0
    let nameWidth = min(contentWidth - totalWidth, ceil(target.intrinsicContentSize.width) + 12)
    if totalWidth > 0 && !showMatches { totalWidth = min(contentWidth - nameWidth, 120) }
    icon.box(13, 11, 14, 14)
    target.box(34, 8, nameWidth, 18)
    separator.isHidden = totalWidth + matchesWidth < 35
    separator.box(target.frame.maxX + 9, 9, 1, 17)
    total.isHidden = totalWidth == 0
    total.box(separator.frame.maxX + 1, 3, totalWidth, 28)
    matched.isHidden = matchesWidth < 35
    matched.box(total.frame.maxX + 2, 5, matchesWidth, 25)
  }
}

/// Only one bounded, read-only preview RPC can be running in a workspace.
/// Rapid selection changes replace the queued read. Never cancel a SQL tab's job.
final class PreviewReadQueue {
  typealias Completion = (Result<Any, Error>) -> Void
  private let send: CatalogReader.Sender
  private var active = false
  private var waiting: (() -> Void)?

  init(send: @escaping CatalogReader.Sender = RPC.send) { self.send = send }

  func submit(_ request: Object, current: @escaping () -> Bool, receive: @escaping Completion) {
    enqueue(current: current, receive: receive) { [send] in send(request, $0) }
  }

  func enqueue(
    current: @escaping () -> Bool, receive: @escaping Completion,
    read: @escaping (@escaping Completion) -> Void
  ) {
    if active {
      waiting = { [weak self] in self?.enqueue(current: current, receive: receive, read: read) }
      return
    }
    guard current() else { return }
    active = true
    read { [weak self] reply in
      guard let self else { return }
      if current() { receive(reply) }
      self.active = false
      let latest = self.waiting
      self.waiting = nil
      latest?()
    }
  }

  func discardWaiting() { waiting = nil }
}

extension QueryPane {
  func stopTableRead() {
    guard previewLoading, mode == "classic.table_data", previewStop == nil else { return }
    stoppedPreview = tableBar.request
    if let previewReader {
      let request = QueryStop()
      previewStop = request
      showStopProgress()
      indicateWait(for: request)
      previewReader.cancel()
    } else {
      // 尚在排队或读取字段时使本次请求失效，不取消共享的元数据或编辑器 SQL。
      requestNumber += 1
      finishStoppedPreview()
    }
  }

  func finishStoppedPreview(_ error: Error? = nil) {
    previewLoading = false
    if preview.table.waitingRows != nil { preview.releaseRows() }
    let title = error?.localizedDescription ?? L("query.stoppedPreview")
    gridEditing.returnTo = nil
    if let page = tableSnapshot, page.request == stoppedPreview, !preview.boxView.isHidden {
      tableBar.show(page.request, page: page)
      gridEditing.note(title, problem: error != nil)
    } else {
      preview.boxView.isHidden = true
      detailBox.isHidden = false
      detail.string = title
      if let request = tableBar.request { tableBar.show(request, failed: true) }
      summary.stringValue = title
      summary.toolTip = title
      summary.textColor = error == nil ? Design.muted : .systemRed
    }
    layoutRegions()
    if workspace?.current === self { workspace?.updateRun() }
  }

  private func readPreview(
    _ table: TablePreviewRequest, in ws: Workspace, refresh: Bool,
    receive: @escaping PreviewReadQueue.Completion
  ) {
    let number = requestNumber
    let target = previewTarget
    let revision = ws.profile.num("revision")
    let generation = ws.refreshID
    let current = { [weak self, weak ws] in
      guard let self, let ws, ws.current === self, !self.closedSession,
        self.requestNumber == number, self.previewLoading, ws.refreshID == generation,
        ws.profile.num("revision") == revision, let target,
        SQL.sameName(self.previewTarget, target), SQL.sameName(ws.browserShape?.target, target)
      else { return false }
      return true
    }
    previewLoading = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
      guard current(), self?.preview.table.waitingRows == nil else { return }
      self?.tableBar.showActivity()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + (refresh ? 0 : 0.1)) { [weak self, weak ws] in
      guard current() else { return }
      guard let ws else { return }
      let complete: PreviewReadQueue.Completion = { [weak self] response in
        self?.previewLoading = false
        receive(response)
      }
      ws.previewReads.enqueue(current: current, receive: complete) { [weak self] done in
        guard let self else {
          done(.failure(PierError(L("row.stale"))))
          return
        }
        self.readOrderedPage(table, in: ws, refresh: refresh, current: current, done: done)
      }
    }
  }

  private func readOrderedPage(
    _ request: TablePreviewRequest, in ws: Workspace, refresh: Bool, current: @escaping () -> Bool,
    done: @escaping PreviewReadQueue.Completion
  ) {
    let previous = tableSnapshot.flatMap { candidate in
      candidate.request.sameObject(request.shape, revision: request.revision, refresh: request.refresh)
        && candidate.catalogState == .current ? candidate : nil
    }
    let stale = PierError(L("row.stale"))
    func run(_ fields: Cells, alias: Int?, unique: [Int] = [], issue: String? = nil) {
      guard current() else { done(.failure(stale)); return }
      if tableSnapshot == nil, !fields.isEmpty {
        preview.prepareTable(fields.map { cellText($0[0]) })
      }
      var ordered = request
      ordered.navigation = TableNavigation.make(request, fields: fields, from: previous, uniqueKey: unique)
      if profile.num("tableFields") == 1, profile.str("id") != "demo" {
        let budget = RowBudget.bytes - ordered.fullSQL.utf8.count + 1  // 替换 SELECT 中的 *
        ordered.projection = TableFieldProjection(shape: request.shape, fields: fields, alias: alias,
          unique: unique, budget: budget)
      }
      readTablePage(ordered) { result in
        done(result.map { page in
          var output = page
          output.metadataIssue = issue
          if fields.map({ cellText($0[0]) }).elementsEqual(output.columns, by: SQL.sameName) {
            output.uniqueKey = unique
            output.fields = fields
            output.rowIDColumn = alias
          }
          return output
        })
      }
    }
    if request.shape.view { run([], alias: nil); return }
    if let previous, !previous.fields.isEmpty,
      !refresh || previous.request.offset != request.offset || previous.request.sort != request.sort
        || previous.request.filter != request.filter {
      run(previous.fields, alias: previous.rowIDColumn, unique: previous.uniqueKey)
      return
    }
    // One fields read serves ordering and editing, including read-only tables.
    // Losing SHOW COLUMNS permission must not prevent a simple SELECT.
    readTableFields(request.shape, in: ws, current: current, done: run)
  }

  /// Index edits can change the unique row identity without changing the cells.
  /// A hidden tab does not read metadata until it becomes visible again.
  func refreshTableKeys() {
    guard let ws = workspace, ws.current === self, ws.activeTool == nil, ws.selectedPage?.paused == nil,
      mode == "classic.table_data", !previewLoading, let page = tableSnapshot, page.keys == .stale,
      page.catalogState == .current, tableBar.isCurrent(page.request) else { return }
    let state = TablePreview.Keys.reading(UUID())
    tableSnapshot?.keys = state
    let current = { [weak self] in self?.tableSnapshot?.keys == state }
    readTableFields(page.request.shape, in: ws, current: current) { [weak self] fields, alias, unique, issue in
      guard let self, current() else { return }
      if fields.map({ cellText($0[0]) }).elementsEqual(page.columns, by: SQL.sameName) {
        tableSnapshot?.uniqueKey = unique
        tableSnapshot?.fields = fields
        tableSnapshot?.rowIDColumn = alias
      } else if !fields.isEmpty {
        tableSnapshot?.catalogState = .changed
        staleTableRequest = requestNumber
      }
      tableSnapshot?.metadataIssue = issue
      tableSnapshot?.keys = .current
      gridEditing.fieldsReady(preview.table)
    }
  }

  func readTableFields(_ shape: TableShape, in ws: Workspace,
    current: @escaping () -> Bool, done: @escaping (Cells, Int?, [Int], String?) -> Void) {
    let source = TableTarget(ws)
    ws.readPart(shape.lite ? .tableColumns : .columns, shape: shape,
      sql: shape.columnMetadataQuery, from: source, valid: current) { result in
      if case .failure(let error) = result {
        done([], nil, [], error.localizedDescription)
        return
      }
      guard let response = try? result.get() as? Object, !response.flag("truncated"), response.str("error").isEmpty,
        response.rows.allSatisfy({ $0.count >= 6 && $0[0] is String && $0[1] is String })
      else { done([], nil, [], L("gridEdit.noMetadata")); return }
      let rows = response.rows
      let alias = shape.lite ? rows.firstIndex { $0.count > 6 && cellText($0[6]) == "1" } : nil
      let fields = shape.lite ? rows.map { Array($0.prefix(6)) } : rows
      guard !shape.view, RowKey.needsIndexes(fields, lite: shape.lite) else { done(fields, alias, [], nil); return }
      ws.readPart(.indexes, shape: shape, sql: shape.query(1), from: source, valid: current) { response in
        guard let data = try? response.get() as? Object, !data.flag("truncated"), data.str("error").isEmpty else {
          done(fields, alias, [], L("gridEdit.indexUnavailable"))
          return
        }
        done(fields, alias, RowKey.unique(fields, indexes: data.rows, shape: shape), nil)
      }
    }
  }

  // A successful TRUNCATE (or SQLite DELETE) invalidates every old row. A
  // concurrent insert can already be visible, so read page one instead of
  // synthesizing an empty result or running the editor's SQL.
  func refreshEmptiedTable(_ shape: TableShape) {
    guard tableSnapshot?.emptied == true, previewActive, stoppedPreview == nil,
      !sessionLost, !schemaUncertain, !closeRisk.mayRollback, rowCheck == nil,
      gridEditing.editor == nil, gridEditing.borrowed == nil, selectionRead == nil,
      let request = tableBar.interactiveRequest, SQL.sameName(request.shape.target, shape.target) else { return }
    showSection("classic.table_data", refresh: true, offset: 0)
  }

  func loadTablePreview(
    _ shape: TableShape, in ws: Workspace, refresh: Bool, offset: Int?,
    filter: TableFilter?, sort: TableSort?, afterWrite: GridSave.Kind? = nil
  ) {
    stoppedPreview = nil
    if refresh && offset == nil && filter == nil && sort == nil {
      SchemaStore.shared.invalidate(in: ws, tab: self, shape: shape)
      ws.expireSchemaViews(shape: shape, source: self)
    }
    let previous = tableBar.request.flatMap { tableBar.isCurrent($0) ? $0 : nil }
    let emptied = previous != nil && tableSnapshot?.emptied == true
    let start = filter == nil && sort == nil ? (offset ?? (emptied ? 0 : previous?.offset ?? 0)) : 0
    let request = TablePreviewRequest(
      shape: shape, revision: ws.profile.num("revision"),
      refresh: ws.refreshID, offset: start, limit: tableBar.limit,
      filter: filter ?? previous?.filter ?? .none, sort: sort ?? previous?.sort ?? .none)
    previewTarget = shape.target
    if !refresh, staleTableRequest == nil, let cached = tableSnapshot, cached.request == request {
      presentTablePreview(cached)
      refreshTableKeys()
      return
    }
    // Returning from a definition change rechecks the same page. Retain its
    // viewport and search, but never carry row identity across the new schema.
    let returning = refresh && offset != nil && staleTableRequest != nil && previewActive
      && tableSnapshot?.catalogState == .changed
    let samePage = previous == request && (afterWrite != nil || returning)
    let keepingPage = afterWrite != nil || (previewActive && previous != nil)
    previewPaging = keepingPage && (previous?.limit != request.limit || (offset != nil && previous?.offset != start))
    if !keepingPage {
      tableSnapshot = nil
      detail.string = ""
      detailBox.isHidden = true
      preview.boxView.isHidden = false
      tableBar.show(request)
      let fields = ws.browserNode?.children.first { $0.kind == "fields" }?.children ?? []
      preview.prepareTable(fields.map(\.title))
      preview.table.setAccessibilityLabel(L("ui.loading_2") + " " + shape.target)
      marks.needsDisplay = true
      summary.stringValue = ""
      summary.toolTip = request.sql
    }
    readPreview(request, in: ws, refresh: refresh) { [weak self] reply in
      guard let self, self.tableBar.isCurrent(request) else { return }
      do {
        guard let page = try reply.get() as? TablePreview else {
          throw PierError(L("ui.invalid_result"))
        }
        let stale = self.staleTableRequest == self.requestNumber
        if !stale { self.staleTableRequest = nil }
        if !stale && refresh && offset == nil && filter == nil && sort == nil && request.filter.isEmpty,
          let ws = self.workspace, let node = ws.browserNode
        {
          ws.counts.resetPage(node, isolatedTo: self.isolatesCount ? self : nil)
        }
        self.presentTablePreview(page, keepViewport: samePage || (returning && emptied))
        // A peer may have committed after this read started. Keep its result
        // available, but don't overwrite a newer measurement with older rows.
        if !stale {
          self.workspace?.counts.observe(page, afterUpdate: samePage && !emptied && (returning || afterWrite == .update))
        }
      } catch {
        if keepingPage, let page = self.tableSnapshot, self.previewActive {
          if emptied { self.stoppedPreview = page.request }
          self.tableBar.show(page.request, page: page)
          if page.fields.isEmpty { self.gridEditing.didLoad(page) }
          self.gridEditing.note(
            L("browse.refreshFailed", ["error": error.localizedDescription]), problem: true)
          return
        }
        if self.preview.table.waitingRows != nil { self.preview.releaseRows() }
        self.preview.boxView.isHidden = true
        self.detailBox.isHidden = false
        self.tableBar.show(request, failed: true)
        self.detail.string = error.localizedDescription
        self.summary.stringValue = error.localizedDescription
        self.summary.textColor = .systemRed
        self.gridEditing.refreshFailed(error)
        if afterWrite != nil { self.workspace?.updateRun() }
      }
    }
    gridEditing.note()
  }

  private func presentTablePreview(_ page: TablePreview, keepViewport: Bool = false) {
    let focused = window?.firstResponder === detail
    let interruptedCopy = selectionRead != nil && tableSnapshot?.snapshotID != page.snapshotID
    if interruptedCopy { cancelSelectionRead() }
    tableSnapshot = page
    tableBar.show(page.request, page: page)
    if preview.table.waitingRows != page.rows.count { preview.table.deselectAll(nil) }
    preview.table.setAccessibilityLabel(L("classic.table_data") + " " + page.request.shape.target)
    let fields = workspace?.browserNode?.children.first { $0.kind == "fields" }?.children ?? []
    let types = page.fields.isEmpty
      ? (fields.map(\.title).elementsEqual(page.columns, by: SQL.sameName) ? fields.map(\.detail) : [])
      : page.fields.map { cellText($0[1]) }
    let oldCount = preview.table.waitingRows
    let refreshed = preview.set(
      ["columns": page.columns, "rows": page.rows], types: types,
      target: page.request.shape.target, keepViewport: keepViewport)
    if !refreshed || !keepViewport || oldCount != page.rows.count {
      updateTableHeaders(page.request.sort)
      marks.needsDisplay = true
    }
    detailBox.isHidden = true
    preview.boxView.isHidden = false
    if !keepViewport { previewFind.search.stringValue = "" }
    gridEditing.didLoad(page)
    previewFind.update(keepingSelection: keepViewport)
    if interruptedCopy { gridEditing.note(L("report.changed")) }
    summary.stringValue = ""
    summary.toolTip = page.request.sql
    summary.textColor = Design.muted
    layoutRegions()
    workspace?.updateRun()
    if focused { window?.makeFirstResponder(preview.table) }
  }
}
