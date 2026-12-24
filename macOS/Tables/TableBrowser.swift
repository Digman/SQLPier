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

  var sql: String {
    "SELECT * FROM " + shape.target + filter.clause + sort.clause
      + " LIMIT \(limit+1) OFFSET \(offset)"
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
    return TablePreview(
      request: self, columns: data.columns, rows: Array(rows.prefix(limit)),
      more: rows.count > limit, typed: data.flag("typed"))
  }
}

struct TablePreview {
  // This follows the page through tab switches and F5. Only loading a new
  // page can make a draft for a reclassified object editable again.
  enum CatalogState { case current, checking, changed }
  let request: TablePreviewRequest
  let columns: [String]
  let rows: Cells
  let more: Bool
  var typed: Bool = false
  var fields: Cells = []
  var catalogState: CatalogState = .current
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
  private(set) lazy var total = Button(L("counts.now"), "number", tip: L("counts.help")) {
    [weak self] in
    guard let self, let request, self.isCurrent(request), let ws = tab?.workspace,
      let node = ws.tableNode
    else { return }
    if ws.counts.counting(node) { ws.counts.cancel() } else { ws.counts.exact() }
  }
  private lazy var previous = Button("", "chevron.left", tip: L("ui.previous_page")) {
    [weak self] in self?.move(-1)
  }
  private lazy var next = Button("", "chevron.right", tip: L("ui.next_page")) { [weak self] in
    self?.move(1)
  }
  private lazy var refresh = Button("", "arrow.clockwise", tip: L("grid.refreshPreview")) {
    [weak self] in
    self?.tab?.showSection("classic.table_data", refresh: true)
  }
  private lazy var separate = Button(
    "", "plus.square.on.square", tip: L("browse.keep")
  ) { [weak self] in
    guard let self, let tab, let ws = tab.workspace, let request, self.isCurrent(request) else {
      return
    }
    ws.openTable(request.shape)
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
    range.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    range.textColor = Design.muted
    range.alignment = .center
    range.lineBreakMode = .byTruncatingMiddle
    size.controlSize = .small
    size.isBordered = false
    size.font = .systemFont(ofSize: 11)
    size.setAccessibilityLabel(L("browse.size"))
    size.toolTip = L("browse.size")
    size.target = self
    size.action = #selector(changeSize)
    for button in [previous, next, refresh, separate] { button.iconSize = 12 }
    separate.font = .systemFont(ofSize: 11, weight: .medium)
    separate.setAccessibilityLabel(L("menu.stickyTab"))
    total.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    total.contentTintColor = Design.muted
    total.iconSize = 12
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
      ws.current === tab, !tab.closedSession, let shape = ws.shape
    else { return false }
    return value.sameObject(shape, revision: ws.profile.num("revision"), refresh: ws.refreshID)
  }
  var interactiveRequest: TablePreviewRequest? {
    guard let request, isCurrent(request), !isHidden, let tab, !tab.pendingStart,
      !tab.running, !tab.pageLoading, !tab.previewLoading, !tab.gridEditing.pending,
      tab.window?.attachedSheet == nil, let ws = tab.workspace, ws.owner?.active === ws
    else { return nil }
    return request
  }

  func show(_ value: TablePreviewRequest, page: TablePreview? = nil, failed: Bool = false) {
    let same =
      request?.sameObject(value.shape, revision: value.revision, refresh: value.refresh) == true
    request = value
    isHidden = false
    let loading = page == nil && !failed
    filtering.update(value, page: page, sameObject: same)
    updateCount()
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
    previous.isEnabled = available && (request?.offset ?? 0) > 0
    next.isEnabled = available && more
    refresh.isEnabled = available
    size.isEnabled = available
    filtering.setAvailable(available)
  }
  func updateCount() {
    guard let request, isCurrent(request), let ws = tab?.workspace, let node = ws.tableNode else {
      return
    }
    let busy = ws.counts.counting(node)
    total.title = ws.counts.summary(node, besideMatches: !request.filter.isEmpty)
    total.toolTip = ws.counts.tooltip(node)
    total.setAccessibilityLabel(total.title + " · " + L(busy ? "counts.cancel" : "ctx.count"))
    total.symbol = busy ? "stop.circle.fill" : ""
    total.needsDisplay = true
    needsLayout = true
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
  private func move(_ direction: Int) {
    guard let request, isCurrent(request), direction < 0 ? request.offset > 0 : more else { return }
    tab?.showSection(
      "classic.table_data", refresh: true,
      offset: max(0, request.offset + direction * request.limit))
  }

  private var paged: Bool { (request?.offset ?? 0) > 0 || more }
  private var rangeWidth: CGFloat {
    guard paged else { return 0 }
    return min(bounds.width < 560 ? 76 : 124, max(58, ceil(range.intrinsicContentSize.width) + 10))
  }
  private var pageWidth: CGFloat {
    bounds.width < 540 ? 0 : min(100, max(70, size.intrinsicContentSize.width + 4))
  }
  private var toolsStart: CGFloat {
    bounds.width - 64 - pageWidth - (paged ? rangeWidth + 56 : 0)
  }
  var filterArea: NSRect {
    let width = min(190, toolsStart - (request?.filter.isEmpty == false ? 312 : 251))
    guard width >= 126 else { return .zero }
    return NSRect(x: toolsStart - width - 36, y: 5, width: width, height: 25)
  }
  var gutter: CGFloat {
    let digits = String((request?.offset ?? 0) + (request?.limit ?? limit)).count
    return max(42, CGFloat(digits * 7 + 18))
  }
  override func layout() {
    super.layout()
    let end = bounds.width - 4
    separate.box(end - 28, 3, 28, 28)
    refresh.box(end - 56, 3, 28, 28)
    size.isHidden = pageWidth == 0
    size.box(end - 60 - pageWidth, 5, pageWidth, 25)
    for item: NSView in [next, previous, range] { item.isHidden = !paged }
    previous.box(toolsStart, 3, 28, 28)
    range.box(toolsStart + 28, 8, rangeWidth, 18)
    next.box(toolsStart + 28 + rangeWidth, 3, 28, 28)

    filtering.button.box(toolsStart - 33, 3, 28, 28)
    filtering.search.isHidden = filterArea.isEmpty
    filtering.search.frame = filterArea
    let available = max(0, (filterArea.isEmpty ? toolsStart - 33 : filterArea.minX) - 8)
    let matched = filtering.matches
    let showMatches = request?.filter.isEmpty == false
    let matchesWidth =
      showMatches ? min(max(0, available - 82), matched.intrinsicContentSize.width) : 0
    let totalRoom = max(0, available - 97 - matchesWidth)
    let totalWidth =
      totalRoom >= total.intrinsicContentSize.width ? total.intrinsicContentSize.width : 0
    let nameWidth = max(
      0,
      min(available - totalWidth - matchesWidth - 54, ceil(target.intrinsicContentSize.width) + 12))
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
  func readPreview(
    _ sql: String, in ws: Workspace, refresh: Bool, table: TablePreviewRequest? = nil,
    receive: @escaping PreviewReadQueue.Completion
  ) {
    let number = requestNumber
    let target = previewTarget
    let revision = ws.profile.num("revision")
    let generation = ws.refreshID
    let request: Object = [
      "op": "query", "id": ws.profile.str("id"), "revision": revision, "sql": sql,
    ]
    let current = { [weak self, weak ws] in
      guard let self, let ws, ws.current === self, !self.closedSession,
        self.requestNumber == number, self.previewLoading, ws.refreshID == generation,
        ws.profile.num("revision") == revision, let target,
        SQL.sameName(self.previewTarget, target), SQL.sameName(ws.shape?.target, target)
      else { return false }
      return true
    }
    previewLoading = true
    if table != nil {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
        guard current() else { return }
        self?.tableBar.showActivity()
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + (refresh ? 0 : 0.1)) { [weak self, weak ws] in
      guard current() else { return }
      guard let ws else { return }
      let complete: PreviewReadQueue.Completion = { [weak self] response in
        self?.previewLoading = false
        receive(response)
      }
      guard let table else {
        if self?.sampleChanged == true {
          ws.previewReads.enqueue(current: current, receive: complete) { done in
            ws.readSchema(sql, done)
          }
        } else {
          ws.previewReads.submit(request, current: current, receive: complete)
        }
        return
      }
      ws.previewReads.enqueue(current: current, receive: complete) { [weak self] done in
        guard let self else {
          done(.failure(PierError(L("row.stale"))))
          return
        }
        self.readTablePage(table, done: done)
      }
    }
  }

  func loadTablePreview(
    _ shape: TableShape, in ws: Workspace, refresh: Bool, offset: Int?,
    filter: TableFilter?, sort: TableSort?
  ) {
    let previous = tableBar.request.flatMap { tableBar.isCurrent($0) ? $0 : nil }
    let start = filter == nil && sort == nil ? (offset ?? previous?.offset ?? 0) : 0
    let request = TablePreviewRequest(
      shape: shape, revision: ws.profile.num("revision"),
      refresh: ws.refreshID, offset: start, limit: tableBar.limit,
      filter: filter ?? previous?.filter ?? .none, sort: sort ?? previous?.sort ?? .none)
    previewTarget = shape.target
    if !refresh, let cached = tableSnapshot, cached.request == request {
      presentTablePreview(cached)
      return
    }
    let keepingPage = previewActive && previous != nil
    if !keepingPage {
      tableSnapshot = nil
      tableBar.show(request)
      detail.string = L("ui.loading_2")
      summary.stringValue = request.sql
      summary.toolTip = request.sql
    }
    readPreview(request.sql, in: ws, refresh: refresh, table: request) { [weak self] reply in
      guard let self, self.tableBar.isCurrent(request) else { return }
      do {
        guard let values = try reply.get() as? Object else {
          throw PierError(L("ui.invalid_result"))
        }
        let page = try request.page(values)
        if refresh && offset == nil && filter == nil && sort == nil && request.filter.isEmpty,
          let ws = self.workspace, let node = ws.tableNode
        {
          ws.counts.resetPage(node)
        }
        self.presentTablePreview(page)
        self.workspace?.counts.observe(page)
      } catch {
        if keepingPage, let page = self.tableSnapshot, self.previewActive {
          self.tableBar.show(page.request, page: page)
          if page.fields.isEmpty { self.gridEditing.didLoad(page) }
          self.gridEditing.note(
            L("browse.refreshFailed", ["error": error.localizedDescription]), problem: true)
          return
        }
        self.tableBar.show(request, failed: true)
        self.detail.string = error.localizedDescription
        self.summary.stringValue = error.localizedDescription
        self.summary.textColor = .systemRed
        self.gridEditing.refreshFailed(error)
      }
    }
    if keepingPage { gridEditing.note() }
  }

  private func presentTablePreview(_ page: TablePreview) {
    let focused = window?.firstResponder === detail
    tableSnapshot = page
    tableBar.show(page.request, page: page)
    preview.table.deselectAll(nil)
    preview.table.setAccessibilityLabel(L("classic.table_data") + " " + page.request.shape.target)
    let fields = workspace?.tableNode?.children.first { $0.kind == "fields" }?.children ?? []
    let types =
      fields.map(\.title).elementsEqual(page.columns, by: SQL.sameName) ? fields.map(\.detail) : []
    preview.set(
      ["columns": page.columns, "rows": page.rows], types: types,
      target: page.request.shape.target)
    updateTableHeaders(page.request.sort)
    detailBox.isHidden = true
    preview.boxView.isHidden = false
    gridEditing.didLoad(page)
    previewFind.search.stringValue = ""
    previewFind.update()
    marks.needsDisplay = true
    summary.stringValue = ""
    summary.toolTip = page.request.sql
    summary.textColor = Design.muted
    layoutRegions()
    workspace?.updateRun()
    if focused { window?.makeFirstResponder(preview.table) }
  }
}
