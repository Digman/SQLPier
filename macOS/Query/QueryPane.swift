import AppKit

final class ResultSummary: NSTextField {
  var textChanged: (_ emptyChanged: Bool) -> Void = { _ in }
  override var stringValue: String {
    didSet { textChanged(oldValue.isEmpty != stringValue.isEmpty) }
  }
}

final class QueryPane: NSView, NSTableViewDelegate, NSTableViewDataSource, NSTextViewDelegate,
  NSSearchFieldDelegate
{
  weak var workspace: Workspace?
  private(set) var profile: Object
  let session = UUID().uuidString
  var closeRisk = SessionCloseRisk()
  var sampleChanged = false
  var sampleReads: [(String, (Result<Any, Error>) -> Void)] = []
  var sampleWriting: Bool { profile.str("id") == "demo" && workspace?.tableWrite != nil }
  var canReadSample: Bool {
    !closedSession && !running && !lease.isEmpty && !sampleWriting && !pendingStart
      && !missingReceipt && !statusUnknown && !sessionLost && rowCheck == nil
      && gridEditing.borrowed == nil && !gridEditing.saving
  }
  private var delivery: StartDelivery?
  var missingReceipt: Bool { delivery?.missing == true || gridEditing.uncertain }
  #if SQLPIER_UI_TESTS
    var sendSubmission: StartDelivery.Sender?
    var sendCancellation: StartDelivery.Sender = RPC.send
    var sendTableRead: CatalogReader.Sender = RPC.catalog
    var resultLayoutCount = 0
  #endif
  private(set) var editRevision = 0
  func syncPresentation(_ source: Object) {
    for key in ["name", "mode", "environment", "viewRevision"] { profile[key] = source[key] }
  }
  var caption: String, tableName = "", dbName = "", job = ""
  var running = false { didSet { if oldValue != running { updateTabIcon() } } }
  var dedicatedObject: Node?
  var catalogObject: Node? {
    didSet {
      // An existing result never gains editability from a change of type.
      // Keep local drafts and require a newly opened table for future writes.
      if catalogObject?.kind == "view", !isView {
        isView = true
        gridEditing.note(L("catalog.objectChanged"), problem: true)
        workspace?.updateRun()
      }
    }
  }
  var fields: Cells = [], pk = [Int](), generation = 0, isView = false
  var resultKeys = TablePreview.Keys.current
  var fetchingFields: Bool {
    if case .reading = resultKeys { return true }
    return false
  }
  var lease = "", pendingStart = false, pendingCancel = false
  var page = 0, pages = 0, set = 0, resultCount = 0, rows: Cells = [], display: Cells = [],
    cols = [String]()
  // Only control geometry survives readback. No old job, rows or page
  // handles may become actionable while waiting for the replacement.
  var waitingNavigation: (pages: Int, hasSize: Bool, order: CacheOrder?)?
  var logicalPages = false, pageSize = 250, pageLimit = 1000
  let sizeChoice = popup(LogicalPage.sizes.map { L("browse.perPage", ["n": String($0)]) })
  var fieldSheet: FieldSheet?
  var rowSheet: RowEditor?
  var exportSheet: ExportSheet?
  var schemaExport: SchemaExportSheet?
  var resultTruncated = false
  var rowChange: RowChange?
  var rowCheck: CatalogReader?
  var typedPage = false
  let cellHover = CellHover()
  var gridVersion = 0 { didSet { cellHover.dismiss() } }
  var inlineLimit = Int.max
  var selectionRead: (progress: Progress, previous: String)?
  var timeline = QueryTimeline()
  var history: [String] {
    get { timeline.entries.map(\.sql) }
    set {
      timeline = QueryTimeline()
      for sql in newValue.reversed() {
        timeline.begin(sql, job: "", profile: profile, database: dbName, date: Date())
      }
    }
  }
  var tableResult = false, queryWasTable = false
  weak var tabButton: WorkPageButton?
  var changed = false { didSet { if changed != oldValue { updateTabIcon() } } }
  // 标签增删或重排可能重建按钮，延迟从任务开始而非新按钮创建时计算。
  private var activityDeadline: DispatchTime?
  func updateTabIcon() {
    let busy = !statusUnknown && !closedSession && (running || pageLoading || previewLoading)
    if busy != (activityDeadline != nil) { activityDeadline = busy ? .now() + 0.18 : nil }
    guard let button = tabButton else { return }
    let symbol = button.page?.symbol ?? "doc.text"
    if button.symbol != symbol {
      button.symbol = symbol
      button.needsDisplay = true
    }
    button.iconSize = symbol == "circle.fill" ? 8 : 13
    let activity = stopNotice ?? (statusUnknown ? L("query.readStatus") : busy ? L("ui.loading_2") : nil)
    button.toolTip = [button.title, changed ? L("result.unsaved") : nil, activity]
      .compactMap { $0 }.joined(separator: " · ")
    button.setAccessibilityHelp(button.toolTip)
    button.showActivity(at: activityDeadline)
  }
  private var savedLength = 0
  private let startedEmpty: Bool
  var document: SQLDocument? {
    didSet { savedLength = document?.sql.utf16.count ?? 0 }
  }
  let editor = Editor(), divider = NSSplitView(), top = Panel(Design.canvas),
    bottom = Panel(Design.canvas)
  let grid = CellGrid(), filter = NSSearchField(), summary = ResultSummary(labelWithString: ""),
    pager = label("", 11)
  var message = "", lastSQL = ""
  private(set) var reportSource: (job: String, database: String, sql: String)?
  private(set) var queryIssue: AIContext.Issue?
  var refreshedRows: (text: String, partial: Bool)?
  var pageLoading = false { didSet { if oldValue != pageLoading && !running { updateTabIcon() } } }
  var closedSession = false { didSet { if closedSession { updateTabIcon() } } }
  var statusUnknown = false { didSet { if oldValue != statusUnknown { updateTabIcon() } } }
  var stopRequest: QueryStop?
  weak var previewReader: CatalogReader?
  var previewStop: QueryStop?
  var stoppedPreview: TablePreviewRequest?
  lazy var checkStatus = Button(L("query.readStatus"), "arrow.clockwise", shortcut: "query.readStatus") { [weak self] in
    self?.checkExecutionStatus()
  }
  var canUseGrid: Bool {
    !running && !pageLoading && !failed && grid.waitingRows == nil && filterIssue == nil && !job.isEmpty && mode.isEmpty
      && !textMode
      && !cols.isEmpty
  }
  var executionMS = 0, totalMS = 0, resultRows = 0, failed = false, started = Date()
  let tip = EditorShortcutBar(), resultTabs = Strip(),
    resultBand = Panel(Design.tabBand), scope = label("", 11, .medium)
  let detail = OutputText(), preview = PreviewGrid()
  var messages = QueryMessages()
  var submissionRefused = false
  var previewTarget: String?
  var staleTableRequest: Int?
  var deferredGridWrites = [Data: GridWrite]()
  private var transactionEnd: SQLScript.TransactionEnd?
  // A same-page UPDATE replaces the rows, not the original page's count request.
  private var countSnapshot: UUID?
  var tableSnapshot: TablePreview? {
    didSet {
      if oldValue?.snapshotID != tableSnapshot?.snapshotID && (preview.table.waitingRows == nil || countSnapshot == nil) {
        countSnapshot = tableSnapshot?.request.filter.isEmpty == true ? tableSnapshot?.snapshotID : nil
      }
    }
  }
  var automaticCountID: UUID? {
    if preview.table.waitingRows != nil { return countSnapshot }
    return tableSnapshot != nil && !previewLoading ? countSnapshot : nil
  }
  func awaitTableReadback(_ kind: GridSave.Kind) {
    preview.table.waitForRows()
    tableSnapshot = nil
    preview.rows = []
    if kind != .update { countSnapshot = nil }
  }
  var isolatesCount: Bool {
    profile.str("id") == "demo" || (gridEditing.operation?.updateIsolation ?? closeRisk.mayRollback)
  }
  var localMeasurement: (node: Node, refresh: Int, generation: Int, value: TableMeasurement)?
  lazy var tableBar = TableBrowseBar(self)
  lazy var gridEditing = GridEditing(self)
  var profilerPane: ProfilerPane?
  var infoPane: InfoPane?
  var infoPosition: InfoPane.Position?
  private var invalidatesInfo = false
  var schemaMutationPending: Bool { invalidatesInfo }
  var schemaUncertain: Bool { invalidatesInfo || statusUnknown || missingReceipt }
  // 会话也可能因另一个借用任务失效，不改变原查询的结果和历史。
  private(set) var disconnect: QueryReport.Disconnect?
  private(set) var sessionLost = false
  func interruptSample() {
    closeRisk.willSend(confirmed: true)
    markDisconnected()
    workspace?.updateRun()
  }
  func markDisconnected() {
    sessionLost = true
    workspace?.invalidateInfo(from: self)
    lostMessage.stringValue = lostCaption
    layoutLossNotice()
  }
  var savingOutput = false
  var profileQueries = false
  var askedForAnalysis = false
  var analysis: QueryAnalysis?
  lazy var previewFind = PreviewFind(self)
  lazy var detailBox = scrollPane(detail)
  lazy var marks = RowChecks(self)
  var mode = "", tabSignature = "", textMode = false
  var previewPaging = false
  var previewLoading = false {
    didSet {
      guard previewLoading != oldValue else { return }
      if !previewLoading {
        previewPaging = false
        previewStop = nil
        previewReader = nil
        tableBar.stopActivity()
      }
      updateTabIcon()
      if workspace?.current === self { workspace?.updateRun() }
    }
  }
  var requestNumber = 0 {
    didSet {
      cellHover.dismiss()
      if preview.table.waitingRows != nil { preview.releaseRows() }
      previewLoading = false
      gridEditing.requestedCell = nil
      gridEditing.waitingFields = false
      if gridEditing.browsing { gridEditing.returnTo = nil }
    }
  }
  lazy var viewChoice: Button = Button(L("layout.grid"), "tablecells") { [weak self] in
    guard let self else { return }
    self.present(self.viewMenu(), under: self.viewChoice)
  }
  lazy var resultMore: Button = Button(icon: "ellipsis", tip: L("layout.resultOptions")) {
    [weak self] in
    guard let self else { return }
    self.present(self.outputActions(), under: self.resultMore)
  }
  let viewDivider = Panel(Design.rule)
  let lostBar = Panel(Design.number.withAlphaComponent(0.12))
  let lostIcon = NSImageView(), lostMessage = label("", 12)
  var reconnecting = false
  lazy var reconnect = Button(L("start.reconnect"), tip: L("start.reconnectHelp")) { [weak self] in
    self?.recoverSession()
  }
  lazy var textBox = scrollPane(editor, horizontal: false)
  lazy var gridBox = scrollPane(grid)
  lazy var back = Button(icon: "chevron.left", tip: L("ui.previous_page")) { [weak self] in
    self?.jump(-1)
  }
  lazy var next = Button(icon: "chevron.right", tip: L("ui.next_page")) { [weak self] in
    self?.jump(1)
  }
  init(_ ws: Workspace, _ title: String, sql: String) {
    startedEmpty = sql.isEmpty
    workspace = ws
    profile = ws.profile
    caption = title
    dbName = ws.database
    super.init(frame: NSRect(x: 0, y: 0, width: 850, height: 640))
    top.frame = NSRect(x: 0, y: 0, width: 850, height: 235)
    bottom.frame = NSRect(x: 0, y: 236, width: 850, height: 404)
    divider.isVertical = false
    divider.dividerStyle = .thin
    divider.frame = bounds
    divider.addArrangedSubview(top)
    divider.addArrangedSubview(bottom)
    add(divider)
    top.add(textBox, tip)
    Shortcuts.shared.hints.watch(tip)
    tip.onChange = { [weak self] in self?.layoutLossNotice() }
    editor.textContainer?.replaceLayoutManager(SQLLayoutManager())
    editor.configureLiteralInput()
    editor.usesFindPanel = true
    editor.usesFindBar = true
    editor.allowsUndo = true
    editor.font = TextRole.sql.font
    editor.backgroundColor = Design.canvas
    editor.textColor = Design.text
    editor.insertionPointColor = Design.accent
    textBox.frame = top.bounds
    editor.textContainerInset.height = Design.size("editor", "inset", 16)
    editor.isVerticallyResizable = true
    editor.frame.size = textBox.contentSize
    editor.string = sql
    editor.delegate = self
    editor.typingAttributes = [.font: TextRole.sql.font, .foregroundColor: Design.text]
    editor.applyEditorLayout()
    editor.setAccessibilityLabel(L("ui.sql_editor"))
    grid.pane = self
    preview.table.output = self
    preview.table.allowsMultipleSelection = true
    preview.table.allowsColumnReordering = false
    preview.table.configureResultGrid()
    preview.table.target = self
    preview.table.doubleAction = #selector(inspectPreviewClicked)
    preview.boxView.backgroundColor = Design.canvas
    preview.boxView.drawsBackground = true
    bottom.add(tableBar, previewFind)
    grid.delegate = self
    grid.dataSource = self
    grid.backgroundColor = Design.canvas
    grid.gridColor = Design.rule
    grid.configureResultGrid()
    grid.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
    gridBox.backgroundColor = Design.canvas
    gridBox.drawsBackground = true
    grid.allowsMultipleSelection = true
    grid.allowsColumnSelection = false
    grid.allowsColumnReordering = false
    grid.rowHeight = Design.size("row", "height", 25)
    grid.target = self
    grid.doubleAction = #selector(inspectClicked)
    grid.columnAutoresizingStyle = .noColumnAutoresizing
    grid.setAccessibilityLabel(L("ui.query_results"))
    cellHover.attach(to: self)
    filter.placeholderString = L("ui.filter_page")
    filter.delegate = self
    filter.isEnabled = false
    filter.toolTip = L("grid.searchHelp")
    filter.setAccessibilityLabel(filter.placeholderString)
    detail.tab = self
    detail.isEditable = false
    detail.isSelectable = true
    detail.usesFindBar = true
    detail.backgroundColor = Design.canvas
    detail.textColor = Design.text
    detail.textContainerInset = NSSize(width: 12, height: 9)
    detail.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    detail.autoresizingMask = [.width, .height]
    scope.textColor = Design.muted
    viewChoice.contentTintColor = Design.accent
    viewChoice.disclosure = true
    viewChoice.makeContext = { [weak self] in self?.viewMenu() }
    resultMore.makeContext = { [weak self] in self?.outputActions() }
    lostIcon.image = NSImage(
      systemSymbolName: "info.circle", accessibilityDescription: L("start.offline"))
    lostIcon.contentTintColor = Design.number
    lostMessage.textColor = Design.number
    reconnect.contentTintColor = Design.accent
    reconnect.setAccessibilityLabel(reconnect.title)
    reconnect.setAccessibilityHelp(L("start.reconnectHelp"))
    lostBar.add(lostIcon, lostMessage, reconnect)
    lostBar.isHidden = true
    top.addSubview(lostBar)
    summary.lineBreakMode = .byTruncatingTail
    summary.maximumNumberOfLines = 1
    summary.textChanged = { [weak self] emptyChanged in
      guard let self, emptyChanged || self.mode == "classic.profiler" else { return }
      self.needsLayout = true
    }
    summary.isSelectable = true
    bottom.add(
      gridBox, marks, filter, summary, scope, clearCondition, back, next, pager, detailBox,
      preview.boxView,
      resultBand, gridEditing, checkStatus)
    checkStatus.isHidden = true
    resultBand.add(resultTabs, resultMore)
    summary.textColor = Design.muted
    summary.font = .systemFont(ofSize: 11)
    resultBand.edges = .minYEdge
    refreshOutput()
    sizeChoice.target = self
    sizeChoice.action = #selector(choosePageSize)
    sizeChoice.setAccessibilityLabel(L("browse.size"))
    bottom.add(viewChoice, viewDivider, sizeChoice)
    applyPreferences()
    pager.alignment = .center
    pager.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    pager.textColor = Design.muted
    filter.bezelStyle = .roundedBezel
    top.onResize = { [weak self] in self?.layoutLossNotice() }
    bottom.onResize = { [weak self] in self?.layoutResults() }
  }
  required init?(coder: NSCoder) { fatalError() }
  override func viewDidHide() {
    cellHover.dismiss()
    super.viewDidHide()
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    cellHover.dismiss()
    super.viewWillMove(toWindow: newWindow)
  }
  override func layout() {
    super.layout()
    if divider.frame != bounds {
      divider.frame = bounds
      divider.adjustSubviews()
    }
    layoutRegions()
  }
  func layoutRegions() {
    layoutLossNotice()
    layoutResults()
    if gridEditing.visible { gridEditing.update() }
  }

  private func layoutResults() {
    #if SQLPIER_UI_TESTS
      resultLayoutCount += 1
    #endif
    let w = bottom.bounds.width
    let h = bottom.bounds.height
    resultBand.isHidden = isTablePage
    let bandHeight = isTablePage ? 0 : resultTabs.itemHeight + 1
    let controlsHeight: CGFloat = mode.isEmpty ? 35 : 0
    let y = h - bandHeight - controlsHeight
    resultBand.box(0, h - bandHeight, w, bandHeight)
    resultTabs.box(0, 1, w - 39, max(0, bandHeight - 1))
    resultMore.iconBox(w - 34, 2)
    let choiceWidth = max(84, viewChoice.intrinsicContentSize.width + 15)
    viewChoice.isHidden = !mode.isEmpty
    viewChoice.box(2, y + 3, choiceWidth, 29)
    viewDivider.box(choiceWidth + 6, y + 9, 1, 17)
    let start = choiceWidth + 17
    // 等宽数字按总页数预留左右两组，跨位数翻页不改变箭头位置。
    let waiting = grid.waitingRows == nil ? nil : waitingNavigation
    let total = waiting?.pages ?? visiblePages
    for control in [pager, back, next] { control.isHidden = !mode.isEmpty || total <= 1 }
    let digits = String(total).count
    let pagerWidth = max(65, CGFloat(digits * 16 + 24))
    let extra = pagerWidth - 65
    let right = total > 1 ? w - 135 - extra : w - 8
    let sizeWidth = max(96, sizeChoice.intrinsicContentSize.width + 4)
    sizeChoice.isHidden = !(waiting?.hasSize ?? (logicalPages && pages > 0)) || !mode.isEmpty || cols.isEmpty
      || right - start < sizeWidth + 196
    if requestedPage == nil && sizeChoice.isEnabled != canResizeResult {
      sizeChoice.isEnabled = canResizeResult
    }
    sizeChoice.box(right - sizeWidth, y + 5, sizeWidth, 25)
    let end = sizeChoice.isHidden ? right : sizeChoice.frame.minX - 6
    let filterWidth = max(115, min(190, end - start - 110))
    filter.isHidden = end - start < 165 || !mode.isEmpty
    filter.box(end - filterWidth, y + 5, filterWidth, 25)
    let room = (filter.isHidden ? end : filter.frame.minX) - start - 6
    scope.isHidden = room < 55 || !mode.isEmpty || hasActiveRule
    scope.box(start, y + 8, min(230, max(0, room)), 18)
    clearCondition.isHidden = !hasActiveRule || !mode.isEmpty || room < 24
    clearCondition.box(start, y + 4, min(245, room), 27)
    viewDivider.isHidden = scope.isHidden && clearCondition.isHidden
    back.iconBox(w - 125 - extra, y + 3)
    next.iconBox(w - 32, y + 3)
    pager.centerPageNumber(x: back.frame.maxX, width: next.frame.minX - back.frame.maxX, middle: back.frame.midY)
    let browsing = mode == "classic.table_data" && !preview.boxView.isHidden
    let gutter: CGFloat = 42
    let strip = gridEditing.visible
    let repeatedNote = mode == "classic.profiler"
      && profilerPane?.coversSummary(summary.stringValue, availableHeight: y) == true
    let showingInfo = mode == "classic.info" && infoPane?.isHidden == false
    let hideStatus = browsing || showingInfo || (mode.isEmpty && summary.stringValue.isEmpty) || repeatedNote
    let statusHeight: CGFloat = hideStatus && !statusUnknown ? 0 : 22
    let editHeight: CGFloat = strip ? 31 : 0
    let emptyFilter = mode.isEmpty && hasGridFilter && !pageLoading && grid.waitingRows == nil && display.isEmpty
    let footer = editHeight + (strip && !emptyFilter ? 0 : statusHeight)
    gridEditing.isHidden = !strip
    gridEditing.box(0, 0, w - (gridEditing.uncertain ? 198 : 0), editHeight)
    summary.isHidden = footer == editHeight
    gridBox.box(gutter, footer, w - gutter, y - footer)
    summary.box(10, editHeight + 2, w - (statusUnknown ? 208 : 20), 18)
    checkStatus.box(w - 192, strip ? 4 : 0, 190, 22)
    let sourceHeight: CGFloat = tableBar.isHidden ? 0 : 35
    tableBar.box(0, y - sourceHeight, w, sourceHeight)
    detailBox.box(0, footer, w, y - footer - sourceHeight)
    detail.frame = detailBox.contentView.bounds
    let bar: CGFloat = previewFind.isHidden ? 0 : 32
    previewFind.box(0, y - sourceHeight - bar, w, bar)
    let previewHeight = y - footer - sourceHeight - bar
    let previewGutter = browsing ? tableBar.gutter : 0
    if showingInfo { infoPane?.box(0, footer, w, previewHeight) }
    else { preview.boxView.box(previewGutter, footer, w - previewGutter, previewHeight) }
    marks.isHidden = !browsing && (!mode.isEmpty || textMode)
    marks.box(0, footer, browsing ? previewGutter : gutter, browsing ? previewHeight : y - footer)
    profilerPane?.box(0, footer, w, h - bandHeight - footer)
  }
  func textViewDidChangeSelection(_ notification: Notification) {
    editor.userSelectionChanged()
    if let owner = workspace?.owner, owner.tab === self, acceptsEditorCommands {
      owner.caret.stringValue = editor.position
    }
  }
  func textDidChange(_ notification: Notification) {
    if tip.isHidden == showsShortcutBar { layoutLossNotice() }
    editRevision += 1
    // Typing normally changes the length. Only compare exact text at a possible save point.
    if document == nil, startedEmpty {
      changed = editor.textStorage?.length != 0
    } else if let document, editor.textStorage?.length == savedLength {
      changed = !editor.string.utf8.elementsEqual(document.sql.utf8)
    } else {
      changed = true
    }
    editor.userEdited()
    if let owner = workspace?.owner, owner.tab === self, acceptsEditorCommands {
      owner.nativeBar.validateVisibleItems()
    }
  }
  func controlTextDidChange(_ obj: Notification) {
    guard obj.object as? NSSearchField === filter else { return }
    if let editor = filter.currentEditor() as? NSTextView, editor.hasMarkedText() { return }
    applyFilter(debounce: !filter.stringValue.isEmpty)
  }
  func tableView(_ view: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: view, owner: self)
  }
  func numberOfRows(in tableView: NSTableView) -> Int {
    gridEditing.rowCount(in: tableView, data: display.count)
  }
  func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection indexes: IndexSet)
    -> IndexSet
  {
    gridEditing.selection(in: tableView, proposed: indexes)
  }
  func tableViewColumnDidResize(_ notification: Notification) {
    grid.needsLayout = true
  }

  func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
    guard let col, grid.displays(col), let i = Int(col.identifier.rawValue) else { return nil }
    if let input = gridEditing.cell(tableView, row: row, column: i) { return input }
    guard display.indices.contains(row),
      display[row].indices.contains(i)
    else { return nil }
    let cell = GridField.reuse(in: tableView, owner: self)
    cell.show(display[row][i])
    return cell
  }
  var sortIndex: Int?, ascending = true
  var cacheOrder: CacheOrder?
  // page 始终对应当前显示的数据，目标页校验成功后才一起切换。
  var requestedPage: Int?
  var columnFilter: ColumnFilter?
  var filteredResult: ResultFilter?
  var filterRead: Progress?
  var filterIssue: String?
  lazy var clearCondition: Button = {
    let button = Button("", "xmark.circle.fill", tip: L("grid.clearColumn")) { [weak self] in
      guard let self, self.gridEditing.canLeave() else { return }
      if self.columnFilter != nil {
        self.columnFilter = nil
      } else {
        self.sortIndex = nil
        self.cacheOrder = nil
      }
      self.applyFilter()
    }
    button.selected = true
    button.iconSize = 13
    return button
  }()
  func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
    guard canUseGrid, gridEditing.canLeave(), let i = Int(tableColumn.identifier.rawValue) else {
      return
    }
    guard ColumnFilter.loaded(i, rows: rows) else {
      notice(L("large.sort"))
      return
    }
    sortPage(column: i, ascending: !(sortDirection(for: i) ?? false))
  }

  func run(all: Bool = false, explain: Bool = false) {
    guard !running, !editor.hasMarkedText() else { return }
    do {
      let script = SQLScript(editor.string, lite: profile.lite)
      let range = editor.selectedRange()
      let raw = try script.executable(range, all: all)
      guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
      if explain {
        runSQL(try SQLScript.plan(raw, dialect: editor.vocabulary.dialect, source: script))
      } else {
        runSQL(
          raw, origin: .editor, historySource: script.historySource(range, all: all),
          collect: profileQueries, source: script)
      }
    } catch {
      notice(L("script.notRun"), error.localizedDescription)
    }
  }
  func copyNormalized() {
    let script = SQLScript(editor.string, lite: profile.lite)
    guard let range = script.range(editor.selectedRange(), scope: .selection) else { return }
    clipboard(script.formatted(range, normalize: true))
  }
  /// Validate the actual serialized start frame before presenting a write
  /// or releasing its old page. A reviewed frame is bound to its original lease.
  func startRequest(_ sql: String, origin: QueryOrigin, collect: Bool = false, deferCells: Bool = true)
    throws -> RPC.Prepared
  {
    guard sql.utf8.count <= 8 << 20 else { throw PierError(L("server.sizeSQL")) }
    var request: Object = [
      "op": "start", "revision": profile.num("revision"), "session": session,
      "lease": lease, "requestID": UUID().uuidString,
      "database": dbName, "id": profile.executionID, "sql": sql,
    ]
    for (k, v) in origin.flags(readOnly: profile.flag("readonly"), profile: collect) {
      request[k] = v
    }
    if deferCells { request["deferCells"] = true }
    return try RPC.Prepared(request)
  }

  var canAdoptDatabase: Bool {
    dbName.isEmpty && !running && !pendingStart && !missingReceipt && !closedSession
      && lease.isEmpty && job.isEmpty
  }
  var canReadStatus: Bool {
    // A lost database connection still permits reading a cached job by ID.
    guard !pendingStart, !pageLoading, !closedSession, !reconnecting else { return false }
    if gridEditing.uncertain { return true }
    // 普通回读会切页、改变 generation，不能使尚未提交的网格草稿失效。
    guard !gridEditing.pending, gridEditing.borrowed == nil, rowCheck == nil else { return false }
    return (!sessionLost && missingReceipt)
      || (delivery == nil && !job.isEmpty && (!submissionRefused || statusUnknown))
  }
  func checkExecutionStatus() {
    guard canReadStatus else { return }
    if let action = gridEditing.operation {
      action.check()
      return
    }
    guard let delivery, delivery.missing else {
      if !mode.isEmpty { showResult(set) }
      reloadPage()
      return
    }
    pendingStart = true
    running = true
    checkStatus.isEnabled = false
    workspace?.updateRun()
    delivery.check()
  }

  func runSQL(
    _ input: String, table: Bool = false, origin: QueryOrigin = .reader,
    historySource: String? = nil, change: RowChange? = nil,
    collect: Bool = false, source: SQLScript? = nil, reviewed: RPC.Prepared? = nil
  ) {
    guard gridEditing.canLeave() else { return }
    let sql = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !sessionLost else {
      summary.stringValue = L("perf.transaction")
      return
    }
    guard !closedSession else {
      notice(L("ui.result_expired"), L("error.sessionClosed"))
      return
    }
    guard !running, !sampleWriting, sampleReads.isEmpty, delivery == nil, !sql.isEmpty else { return }
    let script = origin == .editor && (collect || !profile.flag("readonly"))
      ? source?.execution(sql) ?? SQLScript(sql, lite: profile.lite) : nil
    let packet: RPC.Prepared
    do {
      if let reviewed {
        let original = reviewed.request
        guard origin == .rowEditor, change != nil, !profile.flag("readonly"),
          original.str("id") == profile.executionID, original.num("revision") == profile.num("revision"),
          original.str("session") == session, original.str("lease") == lease,
          SQL.sameName(original.str("database"), dbName), original.str("sql").utf8.elementsEqual(sql.utf8)
        else { throw PierError(L("row.stale")) }
        packet = reviewed
      } else {
        packet = try startRequest(
          sql, origin: origin, collect: collect && !table && change == nil && script.map(QueryAnalysis.eligible) == true)
      }
    } catch {
      notice(L("query.notSent"), error.localizedDescription)
      return
    }
    let request = packet.request
    if let change, change.affected == nil, let source = GridSource(self) {
      gridEditing.returnPage = page
      gridEditing.returnTo = GridEditing.Destination(row: grid.selectedRow, column: gridEditing.column)
        .anchored(in: display, source: source.verification)
    }
    let invalidatesResult = request.flag("confirmed") || change != nil
    if !invalidatesResult { invalidateFilter() }
    tableSnapshot = nil
    if change == nil { gridEditing.returnTo = nil }
    requestNumber += 1
    filter.isEnabled = false
    rowChange = change
    statusUnknown = false
    checkStatus.isHidden = true
    if ["classic.profiler", "classic.table_data", "classic.info"].contains(mode) {
      mode = ""
      refreshOutput()
    }
    started = Date()
    failed = false
    pageLoading = false
    pendingStart = true
    pendingCancel = false
    stopRequest = nil
    running = true
    summary.stringValue = L("ui.running_2")
    workspace?.updateRun()
    cancelSelectionRead()
    generation += 1
    let g = generation
    let mayChange = origin.mayChangeSession(script, readOnly: profile.flag("readonly"))
    // A mutation may already have committed when its acknowledgement is lost.
    if invalidatesResult {
      invalidatePreview(keepCells: change?.keepRows == true && gridEditing.returnTo != nil)
      if change?.affected == nil { lastSQL = sql }
    } else if grid.waitingRows != nil {
      // This query supersedes the pending cached page even if submission is refused.
      reloadGridRows()
    }
    transactionEnd = mayChange && (script?.statements.count == 1 || !deferredGridWrites.isEmpty || localMeasurement != nil)
      ? script?.transactionEnd : nil
    // SQLite schema edits in a transaction become visible to other readers
    // only at COMMIT. Expire their pre-commit definitions on the receipt.
    let control = transactionEnd != nil && script?.statements.count == 1
    invalidatesInfo = mayChange && origin == .editor && (!control || profile.lite)
    if invalidatesInfo, !control { workspace?.invalidateInfo(from: self) }
    let previous = closeRisk
    closeRisk.willSend(confirmed: mayChange)
    #if SQLPIER_UI_TESTS
      let sender = sendSubmission
    #else
      let sender: StartDelivery.Sender? = nil
    #endif
    let archiveToken = origin == .editor && !table && change == nil ? QueryArchive.shared.token : nil
    // The RPC uses a short-lived execution handle. Capture the original favorite
    // and revision separately so a recovered receipt has the same history scope.
    let submission = StartDelivery(packet, send: sender) { [weak self, profile] res in
      guard let self, self.generation == g else { return }
      self.pendingStart = false
      switch res {
      case .unknown:
        self.running = false
        self.failed = true
        self.statusUnknown = true
        self.checkStatus.isHidden = false
        self.checkStatus.isEnabled = true
        self.invalidatePreview()
        // 回读时用户可能正在本标签查看信息；先退出运行态再协调显示。
        if self.invalidatesInfo {
          self.workspace?.invalidateInfo(from: self)
        } else if self.mode == "classic.info" {
          // 回读期间被拦截的分区回复不会再到达，只恢复本标签未完成的读取。
          if self.previewLoading { self.invalidateInfoPreview(keepLoaded: true) }
          else { self.reconcilePreview() }
        }
        if let change, change.affected != nil {
          self.message =
            change.outcome + " · " + L("row.noReload") + " · " + L("query.receiptMissing")
        } else {
          self.message = L("query.receiptMissing")
        }
        self.summary.stringValue = self.message
        self.summary.toolTip = self.message
        if self.mode == "ui.messages" {
          self.detail.showMessages(self.messages.output(transientFailure: self.message))
        }
        self.summary.textColor = .systemOrange
        self.layoutRegions()
        self.workspace?.updateRun()
      case .refused(let e):
        self.invalidatesInfo = false
        self.stopRequest = nil
        self.delivery = nil
        self.closeRisk = previous
        self.running = false
        self.failed = true
        if e.invalidLease { self.markDisconnected() }
        self.workspace?.updateRun()
        self.summary.stringValue = e.localizedDescription
        let text = e.localizedDescription
        self.message = text
        self.submissionRefused = true
        if let change {
          self.rowChangeFailed(change, text)
          notice(change.affected == nil ? L("row.unknown") : L("row.noReload"), text)
          return
        }
        self.messages.rejected(text)
        if self.bottom.isHidden {
          self.bottom.isHidden = false
          self.divider.adjustSubviews()
        }
        self.showSection("ui.messages")
        self.summary.stringValue = text
        self.summary.toolTip = text
        self.summary.textColor = .systemRed
      case .accepted(let j, let acceptedLease):
        self.logicalPages = true
        self.pageLimit = 1000
        self.resultRows = 0
        self.publishedPage = nil
        self.delivery = nil
        self.statusUnknown = false
        self.checkStatus.isHidden = true
        self.failed = false
        self.running = true
        if !self.job.isEmpty { RPC.send(["op": "release", "job": self.job]) { _ in } }
        self.lease = acceptedLease
        if self.profile.str("id") == "demo" && (origin == .rowEditor || (origin == .editor && mayChange)) {
          self.sampleChanged = true
        }
        self.job = j
        self.reportSource = (j, request.str("database"), sql)
        self.queryIssue = nil
        self.submissionRefused = false
        self.refreshedRows = nil
        self.closeRisk.accepted(job: j)
        self.lastSQL = sql
        self.analysis = nil
        self.askedForAnalysis = request.flag("profileQuery")
        self.timeline.begin(
          historySource ?? sql, job: j, profile: profile, database: request.str("database"),
          date: self.started, token: archiveToken)
        self.set = 0
        self.page = 0
        self.resultCount = 0
        self.mode = ""
        self.textMode = false
        self.requestNumber += 1
        self.totalMS = 0
        self.queryWasTable = table
        self.tableResult = false
        if self.grid.waitingRows == nil {
          self.sortIndex = nil
          self.cacheOrder = nil
          self.columnFilter = nil
          self.filter.stringValue = ""
          self.pager.stringValue = ""
        }
        self.messages.deliveryFailure = nil
        self.message = ""
        self.detail.string = ""
        self.rows.removeAll()
        self.pages = 0
        self.typedPage = false
        self.back.isEnabled = false
        self.next.isEnabled = false
        if self.grid.waitingRows == nil { self.reloadGridRows() }
        self.refreshOutput()
        self.sendStopIfNeeded()
        if !self.pageLoading { self.reloadPage() }
      }
    }
    delivery = submission
    submission.submit()
  }
  func reloadPage(observedRows: Int? = nil) {
    guard delivery == nil, !pendingStart, !job.isEmpty else { return }
    // A filtered display page may span several physical pages.
    if !running && !failed && hasGridFilter && needsProjection {
      reloadFilteredPage()
      return
    }
    pageLoading = true
    back.isEnabled = false
    next.isEnabled = false
    if pager.stringValue.isEmpty { pager.stringValue = "…" }
    checkStatus.isEnabled = false
    workspace?.updateRun()
    cancelSelectionRead()
    generation += 1
    let g = generation
    var request: Object = [
      "op": "resultPage", "job": job, "set": set, "page": page, "pageSize": pageSize, "typed": true,
    ]
    if running {
      request["waitMs"] = rows.isEmpty ? 500 : (rows.count < effectiveSize ? 160 : 750)
      request["observed"] = observedRows ?? 0
      if publishedPage == resultPage { request["offset"] = rows.count }
      if observedRows != nil {
        if rows.count < min(resultRows, effectiveSize) {
          // 已发布的段还没取完，无须等待新增行。
          request.removeValue(forKey: "waitMs")
        } else {
          request["skipUnchanged"] = true
        }
      }
    }
    if askedForAnalysis && analysis == nil { request["includeAnalysis"] = true }
    let source = resultPage
    let receive: (Result<LogicalPage, Error>) -> Void = { [weak self] res in
      guard let self, g == self.generation, self.resultPage == source, !self.closedSession else { return }
      do {
        let logical = try res.get()
        let r = logical.header
        self.pageLoading = false
        self.statusUnknown = false
        self.checkStatus.isHidden = true
        let total = r.num("total")
        // The first long poll can time out before a result set exists.
        // It has no schema yet and must not replace the page being refreshed.
        let awaitingSet = self.grid.waitingRows != nil && !r.flag("done") && r["sets"] as? Int == 0
          && r.str("error").isEmpty && !r.flag("sessionLost")
        if !r.flag("waiting") && !awaitingSet { self.showPage(r, segment: logical) }
        if self.running && !self.statusUnknown {
          let buffered = logical.hasBufferedRows
          DispatchQueue.main.asyncAfter(deadline: .now() + (buffered ? 0 : 0.12)) { [weak self] in
            guard let self, g == self.generation else { return }
            self.reloadPage(observedRows: total)
          }
        }
      } catch { self.pageFailure(error) }
    }
    let frame = request, lite = profile.lite
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result { try LogicalPage.read(frame, lite: lite, progress: Progress(totalUnitCount: 1)) }
      DispatchQueue.main.async { receive(result) }
    }
  }
  func pageFailure(_ error: Error) {
    let expired = (error as? PierError)?.expired == true
    if invalidatesInfo {
      workspace?.invalidateInfo(from: self)
      if expired { invalidatesInfo = false }
    }
    let pending = running || rowChange != nil
    if pending { timeline.markUnknown(job: job) }
    publishedPage = nil
    pageLoading = false
    invalidateFilter()
    filter.isEnabled = false
    rows = []
    renderGrid()
    back.isEnabled = false
    next.isEnabled = false
    pager.stringValue = "—"
    tableResult = false
    failed = true
    if expired {
      stopRequest = nil
      running = false
      if pending { closeRisk.completed(job: job, success: false) }
    }
    statusUnknown = pending && !expired
    checkStatus.isEnabled = !expired && canReadStatus
    checkStatus.isHidden = expired
    let unknown = L(stoppingQuery ? "query.stopUnknown" : "query.unknown")
    if pending {
      message = expired ? L("connection.lost") : unknown + " " + error.localizedDescription
    } else {
      message = expired ? L("query.cacheExpired") : error.localizedDescription
    }
    if let change = rowChange {
      if expired {
        rowChangeFailed(change, message)
        workspace?.updateRun()
        layoutRegions()
        return
      } else if change.affected != nil {
        message = change.outcome + " · " + message
      }
    }
    messages.deliveryFailure = message
    if !running { showSection("ui.messages") }
    summary.stringValue = message
    summary.toolTip = message
    summary.textColor = .systemRed
    workspace?.updateRun()
    layoutRegions()
  }
  // 缓存页发布后不可变。仅在同一次执行的连续轮询期间复用，不跨任务或结果集。
  private var publishedPage: ResultPage?

  func showPage(_ r: Object, segment: LogicalPage? = nil) {
    let legacy = segment == nil ? TypedRows(r, lite: profile.lite) : nil
    let incoming = segment?.rows ?? legacy?.rows ?? []
    let reliable = legacy?.reliable ?? !r.flag("nonFinite")
    let sameColumns = cols.elementsEqual(r.columns, by: SQL.sameName)
    let offset = segment?.offset ?? 0
    guard legacy?.validWidth != false, offset == 0 || (running && publishedPage == resultPage
      && sameColumns && (typedPage || r.flag("nonFinite")) && offset <= rows.count) else {
      pageFailure(PierError(L("ui.invalid_result")))
      return
    }
    let awaitingCompletion = running
    let previousPages = visiblePages
    let stopRequested = stopRequest?.job == job
    let ended = r.flag("done")
    if ended {
      stopRequest = nil
      if invalidatesInfo {
        invalidatesInfo = false
        workspace?.invalidateInfo(from: self)
      }
    }
    running = !ended
    if let loss = QueryReport.Disconnect(r) {
      disconnect = loss
      markDisconnected()
    }
    if askedForAnalysis && analysis == nil && !running {
      analysis = QueryAnalysis.decode(r, lite: profile.lite)
    }
    if totalMS == 0 || awaitingCompletion {
      totalMS = max(1, Int(Date().timeIntervalSince(started) * 1000))
    }
    executionMS = r.num("ms")
    resultRows = r.num("count")
    resultTruncated = r.flag("truncated")
    failed = !r.str("error").isEmpty
    if r["done"] as? Bool == true, r["error"] is NSNull || r["error"] is String {
      if disconnect == .duringQuery {
        timeline.markUnknown(job: job)
      } else {
        timeline.finish(
          job: job, state: failed ? .failed : (resultTruncated || disconnect != nil ? .partial : .success),
          milliseconds: totalMS)
      }
      if closeRisk.completed(job: job, page: r, lite: profile.lite), awaitingCompletion {
        finishGridTransaction(transactionEnd)
      }
      let selected = r.str("sessionDatabase")
      if awaitingCompletion, !failed, !sessionLost, !profile.lite, !selected.isEmpty,
        !SQL.sameName(dbName, selected) {
        tableName = ""
        isView = false
        fields = []
        pk = []
        dbName = selected
        workspace?.sessionDatabaseChanged(for: self)
      }
    }
    resultCount = r.num("sets")
    pages = r.num("pages")
    if segment != nil { pageLimit = r.num("pageLimit") }
    let reuse = grid.waitingRows == nil && awaitingCompletion && publishedPage == resultPage && sameColumns
      && !rows.isEmpty && typedPage == reliable
      && (segment == nil ? rows.count == incoming.count : offset == rows.count)
    publishedPage = running && (offset > 0 || !incoming.isEmpty) ? resultPage : nil
    // A reviewed row change first returns a DML receipt without columns.
    // Only its fixed readback can replace the displayed schema.
    let receipt = rowChange != nil && rowChange?.affected == nil && grid.waitingRows != nil && !failed
    if !sameColumns && !receipt {
      grid.endRowWait()
      cols = r.columns
      for col in grid.tableColumns.reversed() { grid.removeTableColumn(col) }
      for (i, c) in cols.enumerated() {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(i)))
        col.headerCell = ColumnTitle(textCell: c)
        col.title = c
        col.minWidth = 54
        let maxLen = incoming.prefix(20).map { cellText($0[i]).prefix(40).count }.max() ?? 0
        col.width = CGFloat(max(68, min(400, max(c.count, maxLen) * 8 + 35)))
        col.isEditable = false
        grid.addTableColumn(col)
      }
    }
    if offset == 0 { rows = incoming }
    else {
      if offset < rows.count { rows.removeLast(rows.count - offset) }
      if !incoming.isEmpty { rows.append(contentsOf: incoming) }
    }
    if reuse && offset > 0 && !incoming.isEmpty {
      display = rows
      grid.noteNumberOfRowsChanged()
      marks.needsDisplay = true
    }
    if reuse && running && segment != nil && tabSignature == "\(mode)/\(resultCount)/\(set)" {
      updateResultNavigation()
      if (previousPages <= 1) != (visiblePages <= 1) || String(previousPages).count != String(visiblePages).count {
        layoutRegions()
      }
      if textMode && !incoming.isEmpty { renderText() }
      return
    }
    let deferred = segment == nil ? r["deferredCells"] != nil : rows.contains { $0.contains { $0 is DeferredCell } }
    let limit = r.num("inlineLimit")
    inlineLimit = reliable && (1...(128 << 10)).contains(limit) ? limit : .max
    filter.placeholderString = L(deferred ? "large.filter" : "ui.filter_page")
    filter.isEnabled = !running && !failed && !cols.isEmpty
    filter.toolTip = L("grid.searchHelp") + (deferred ? "\n" + L("grid.searchDeferred") : "")
    filter.setAccessibilityLabel(filter.placeholderString)
    typedPage = reliable
    let err = r.str("error")
    queryIssue = ended && failed && disconnect == nil && rowChange == nil && !stopRequested
      ? AIContext.Issue(err, lite: profile.lite) : nil
    tableResult = queryWasTable && !failed && !running && !tableName.isEmpty && set == 0
    refreshResultKeys()
    if reuse {
      updateResultNavigation()
      if ended { gridEditing.resultLoaded() }
    } else if grid.waitingRows == nil || failed || rowChange == nil {
      // An update's final page is published once, with its original sort
      // and filter restored by finishRowChange below.
      reloadGridRows(resetScroll: true)
    }
    message = L(
      "result.summary",
      [
        "rows": String(r.num("count")), "affected": String(r.num("affected")),
        "ms": String(r.num("ms")),
      ])
    if r.num("affected") == 0 && !cols.isEmpty {
      message = L("result.read", ["rows": String(r.num("count")), "ms": String(r.num("ms"))])
    }
    if r.flag("truncated") { message += " · " + L("ui.truncated") }
    if !err.isEmpty {
      if stopRequested && ended && (err == "已停止" || err == "查询已中断，写入结果须回读") {
        message = displayError(err)
      } else {
        message = L("ui.verify_outcome") + displayError(err)
      }
    } else if stopRequested && ended {
      message = L("query.stopFinished") + " · " + message
    }
    if let disconnect { message = disconnect.message(truncated: resultTruncated) }
    if let refreshedRows { message = refreshedRows.text + " · " + message }
    if !running && rowChange == nil {
      messages.record(job: job, text: message, sql: lastSQL, failed: failed || disconnect != nil,
        warning: disconnect != nil || (!failed && resultTruncated) || err == "查询已中断，写入结果须回读")
    }
    scope.toolTip = profile.flag("readonly") ? L("ui.read_only_connection") : L("result.editHelp")
    scope.textColor = tableResult && !profile.flag("readonly") ? Design.positive : Design.muted
    if sessionLost {
      lostMessage.stringValue = lostCaption
      lostMessage.toolTip = message
      scope.stringValue = L("perf.lost")
      scope.toolTip = message
      scope.textColor = .systemOrange
    }
    if let notice = stopNotice {
      summary.stringValue = notice
      summary.toolTip = notice
      summary.textColor = stopRequest?.failure == nil ? Design.muted : .systemOrange
    } else {
      let showDetails = stopRequested || resultTruncated || failed || sessionLost || cols.isEmpty || refreshedRows != nil
      summary.stringValue = (running ? L("ui.loading") : "") + (showDetails ? message : "")
      summary.toolTip = message
      summary.textColor = failed ? .systemRed : (sessionLost ? .systemOrange : Design.accent)
    }
    refreshOutput()
    if !running && rowChange == nil && (failed || mode == "ui.messages") {
      if failed && bottom.isHidden {
        bottom.isHidden = false
        divider.adjustSubviews()
      }
      showSection("ui.messages")
      if failed { summary.stringValue = message }
    }
    if rowChange == nil && !failed && !running {
      if hasGridFilter && needsProjection {
        // Recovering an unknown receipt may have replaced an expired index.
        applyFilter()
      } else if refreshedRows != nil || hasGridFilter || (logicalPages && pageLimit < pageSize) {
        updateFilterSummary()
      }
    }
    finishRowChange(r)
  }
  func pickHistory() { workspace?.owner?.favorites(history: true) }
  func close() {
    if invalidatesInfo, let ws = workspace, profile.str("id") != "demo" {
      // 用户放弃未确认批次后，原标签不再有完成回调。共享窗口须继续实读。
      ws.infoNeedsVerification = true
      SchemaStore.shared.invalidate(in: ws, tab: self)
    }
    if profile.str("id") == "demo" { SchemaStore.shared.invalidate("demo", session: session) }
    discardInfo()
    stopRequest = nil
    tabButton?.showActivity(at: nil)
    tableSnapshot = nil
    invalidateFilter()
    cancelSelectionRead()
    generation += 1
    requestNumber += 1
    guard let target = DesktopSession(self) else { return }
    let app = NSApp.delegate as? App
    app?.pendingCloses += 1
    RPC.send(target.close) {
      result in
      if case .failure(let e) = result, app?.terminating != true {
        notice(L("ui.outcome_unknown_verify_state"), e.localizedDescription)
      }
      app?.finishedClose()
    }
  }
  var selectedRows: Cells {
    grid.selectedRowIndexes.compactMap { display.indices.contains($0) ? display[$0] : nil }
  }
  func copyRows() { copyBlock(headers: false) }
  @objc func inspectClicked() {
    if gridEditing.visible {
      gridEditing.begin(grid.clickedRow, grid.clickedColumn)
    } else {
      inspect(row: grid.clickedRow, column: grid.clickedColumn)
    }
  }
  @objc func inspect() {
    if previewActive {
      inspectPreview(row: preview.table.selectedRow, column: preview.table.fieldColumn)
      return
    }
    guard canUseGrid else { return }
    let row = grid.selectedRow >= 0 ? grid.selectedRow : grid.clickedRow
    let col = max(grid.cellColumns.first ?? grid.clickedColumn, 0)
    guard display.indices.contains(row), cols.indices.contains(col) else {
      notice(L("ui.select_a_cell"))
      return
    }
    inspect(row: row, column: col)
  }
}
func showText(_ title: String, _ detail: String, code: Bool = true) {
  let text = NSTextView()
  text.isEditable = false
  text.isSelectable = true
  text.isRichText = false
  text.font = code ? TextRole.sql.font : InterfaceType.actionFont
  text.textColor = Design.text
  text.backgroundColor = Design.chrome
  text.textContainerInset = NSSize(width: 9, height: 9)
  text.usesFindBar = true
  text.isVerticallyResizable = true
  text.textContainer?.widthTracksTextView = true
  text.string = detail
  text.setAccessibilityLabel(title)
  let scroll = scrollPane(text, horizontal: false)
  let width: CGFloat = code ? 580 : 430
  let lines = detail.prefix(4096).split(separator: "\n", omittingEmptySubsequences: false).count
  let height = min(350, max(106, CGFloat(lines + 2) * 18 + 20))
  scroll.box(0, 0, width, height)
  text.frame = scroll.contentView.bounds
  text.autoresizingMask = [.width]
  text.scrollToBeginningOfDocument(nil)
  let dialog = FormDialog(title, "", confirm: nil, content: scroll,
    symbol: code ? "doc.text" : "list.bullet")
  dialog.panel.initialFirstResponder = text
  _ = dialog.run()
}

/// AppKit's view-based table selects rows. Shift-click additionally defines
/// the rectangular range used by Copy without changing the underlying data.
final class CellGrid: EditableTable {
  weak var pane: QueryPane?
  override func selectAll(_ sender: Any?) {
    if pane?.gridEditing.selectAll(in: self) != true { super.selectAll(sender) }
  }
  override func keyDown(with event: NSEvent) {
    guard acceptsGridInput else { return }
    if pane?.gridEditing.key(event) == true { return }
    super.keyDown(with: event)
  }
  override func menu(for event: NSEvent) -> NSMenu? {
    guard acceptsGridInput else { return nil }
    let p = convert(event.locationInWindow, from: nil)
    let r = row(at: p)
    let c = column(at: p)
    pane?.workspace?.owner?.selectFocus(self)
    if pane?.gridEditing.move(to: r, column: c) == false { return nil }
    window?.makeFirstResponder(self)
    guard r >= 0, c >= 0 else { return pane?.pageMenu() }
    let wasSelected = selectedRowIndexes.contains(r)
    if !wasSelected { selectRowIndexes([r], byExtendingSelection: false) }
    if !wasSelected || (!cellColumns.isEmpty && !cellColumns.contains(c)) {
      anchor = (r, c)
      cellColumns = IndexSet(integer: c)
    }
    return pane?.rowMenu(r, c)
  }
  var anchor: (Int, Int)?
  private(set) var explicitRange = false
  var cellColumns = IndexSet() {
    didSet {
      explicitRange = cellColumns.count > 1
      guard oldValue != cellColumns else { return }
      invalidateSelection(from: oldValue)
      pane?.cancelSelectionRead()
      pane?.gridEditing.update()
    }
  }
  func clearBlock() {
    anchor = nil
    cellColumns.removeAll()
  }
  override func mouseDown(with event: NSEvent) {
    guard acceptsGridInput else { return }
    let p = convert(event.locationInWindow, from: nil)
    let r = row(at: p)
    let c = column(at: p)
    pane?.workspace?.owner?.selectFocus(self)
    if pane?.gridEditing.handleMouseDown(event, in: self, row: r, column: c) == true { return }
    if pane?.gridEditing.move(to: r, column: c) == false { return }
    if r >= 0 && c >= 0 {
      if event.modifierFlags.contains(.shift), let (start, from) = anchor,
        pane?.gridEditing.pending != true
      {
        cellColumns = IndexSet(integersIn: min(c, from)...max(c, from))
        explicitRange = true
        let range = IndexSet(integersIn: min(r, start)...max(r, start))
        selectRowIndexes(
          pane?.gridEditing.selection(in: self, proposed: range) ?? range,
          byExtendingSelection: false)
        return
      }
      anchor = (r, c)
      cellColumns = IndexSet(integer: c)
    } else {
      clearBlock()
    }
    super.mouseDown(with: event)
  }

  func selectionRect(_ columns: IndexSet) -> NSRect? {
    guard let first = columns.first, let last = columns.last, last < numberOfColumns else { return nil }
    return rect(ofColumn: first).union(rect(ofColumn: last))
  }

  // AppKit invalidates rows that enter or leave the selection. A column
  // change also affects selected rows that stay in place, including Shift.
  private func invalidateSelection(from old: IndexSet) {
    // Empty means whole-row selection, which uses a different fill.
    var bands = [NSRect]()
    if let before = old.last, let after = cellColumns.last, max(before, after) < numberOfColumns {
      for range in old.symmetricDifference(cellColumns).rangeView {
        bands.append(rect(ofColumn: range.lowerBound).union(rect(ofColumn: range.upperBound - 1)))
      }
    }
    enumerateAvailableRowViews { row, index in
      guard self.isRowSelected(index) else { return }
      guard !bands.isEmpty else { row.needsDisplay = true; return }
      for rect in bands {
        row.setNeedsDisplay(NSRect(x: rect.minX, y: 0, width: rect.width, height: row.bounds.height))
      }
    }
  }
}

final class GridField: NSTextField {
  #if SQLPIER_UI_TESTS
    private(set) var paintCount = 0
  #endif
  static func reuse(in table: NSTableView, owner: AnyObject) -> GridField {
    let identifier = NSUserInterfaceItemIdentifier("GridField")
    let field = table.makeView(withIdentifier: identifier, owner: owner) as? GridField
      ?? GridField(labelWithString: "")
    field.identifier = identifier
    return field
  }

  private static func paragraph(_ alignment: NSTextAlignment) -> NSParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    style.alignment = alignment
    return style
  }
  fileprivate static let left = paragraph(.left), centered = paragraph(.center)
  private static let right = paragraph(.right), natural = paragraph(.natural)

  static func presentation(_ value: Any, numeric: Bool) -> (String, NSTextAlignment, NSColor) {
    let align: NSTextAlignment = numeric || value is SQLiteNumber || value is NSNumber ? .right : .left
    let deferred = value is DeferredCell
    let color: NSColor = value is NSNull ? .tertiaryLabelColor : (deferred ? Design.accent : Design.text)
    let text = String(cellText(value).prefix(512)).replacingOccurrences(of: "\n", with: " ↵ ")
    return (text, align, color)
  }

  func show(_ value: Any, numeric: Bool = false, ifChanged: Bool = false) {
    let face = TextRole.result.font
    let (text, align, color) = Self.presentation(value, numeric: numeric)
    if ifChanged, font == face, alignment == align, textColor == color,
      stringValue.utf8.elementsEqual(text.utf8) { return }
    font = face
    alignment = align
    textColor = color
    setAccessibilityHelp(value is DeferredCell ? L("large.open") : nil)
    lineBreakMode = .byTruncatingTail
    stringValue = text
  }

  // This label paints its own contents. On a shared row layer, invalidating
  // the view by flag also dirties its siblings. Request the cell rectangle.
  override func updateCell(_ cell: NSCell) {
    if superview is NSTableRowView, layer == nil {
      setNeedsDisplay(bounds)
    } else {
      super.updateCell(cell)
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    guard needsToDraw(bounds) else { return }
    #if SQLPIER_UI_TESTS
      paintCount += 1
    #endif
    let color = cell?.backgroundStyle == .emphasized ? NSColor.selectedMenuItemTextColor : textColor ?? Design.text
    Self.drawText(stringValue, in: bounds, font: font ?? TextRole.result.font, alignment: alignment, color: color)
  }

  static func drawText(_ text: String, in bounds: NSRect, font: NSFont, alignment: NSTextAlignment, color: NSColor) {
    let rect = bounds.insetBy(dx: 7, dy: 0)
    let height = ceil(font.ascender - font.descender + font.leading)
    let line: NSParagraphStyle
    switch alignment {
    case .left: line = Self.left
    case .right: line = Self.right
    case .center: line = Self.centered
    default: line = Self.natural
    }
    (text as NSString).draw(
      in: NSRect(
        x: rect.minX, y: round(rect.midY - height / 2), width: max(1, rect.width),
        height: height + 2),
      withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: line])
  }
}
final class GridHeader: NSTableHeaderView {
  private(set) var extendingSort = false

  override func mouseDown(with event: NSEvent) {
    guard (tableView as? EditableTable)?.waitingRows == nil else { return }
    (tableView as? PreviewTable)?.output?.workspace?.owner?.selectFocus(self)
    extendingSort = !event.modifierFlags.intersection([.command, .shift]).isEmpty
    defer { extendingSort = false }
    super.mouseDown(with: event)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard (tableView as? EditableTable)?.waitingRows == nil else { return nil }
    (tableView as? PreviewTable)?.output?.workspace?.owner?.selectFocus(self)
    let index = column(at: convert(event.locationInWindow, from: nil))
    if let table = tableView as? PreviewTable, table.tableColumns.indices.contains(index),
      let menu = table.output?.tableSortMenu(for: table.tableColumns[index])
    {
      return menu
    }
    return super.menu(for: event)
  }

  override func draw(_ dirtyRect: NSRect) {
    let clip = dirtyRect.intersection(bounds)
    guard !clip.isEmpty else { return }
    Design.chrome.setFill()
    clip.fill()
    guard let table = tableView else { return }
    let columns = table.tableColumns
    for i in table.columnsAcross(clip) {
      let rect = headerRect(ofColumn: i)
      if rect.intersects(clip) {
        let column = columns[i]
        column.headerCell.draw(withFrame: rect, in: self)
        if let forward = (table.delegate as? QueryPane)?.sortDirection(for: i) {
          ((forward ? "↑" : "↓") as NSString).draw(
            at: NSPoint(x: rect.maxX - 18, y: rect.midY - 8),
            withAttributes: [.foregroundColor: Design.accent])
        }
      }
    }
    Design.rule.setFill()
    NSRect(x: dirtyRect.minX, y: 0, width: dirtyRect.width, height: 1).fill()
    NSRect(x: dirtyRect.minX, y: bounds.height - 1, width: dirtyRect.width, height: 1).fill()
  }
}
final class ColumnTitle: NSTableHeaderCell {
  var sortMark: String?
  override func draw(withFrame rect: NSRect, in view: NSView) {
    let centered = alignment == .center && sortMark == nil
    let reserve: CGFloat = centered ? 14 : sortMark == nil ? 22 : 35
    (stringValue as NSString).draw(
      in: NSRect(
        x: rect.minX + 7, y: round(rect.midY - 8),
        width: max(1, rect.width - reserve), height: 17),
      withAttributes: [
        .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: Design.text,
        .paragraphStyle: centered ? GridField.centered : GridField.left,
      ])
    if let sortMark {
      let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
        .foregroundColor: Design.accent,
      ]
      let mark = sortMark as NSString
      let size = mark.size(withAttributes: attributes)
      mark.draw(
        at: NSPoint(x: rect.maxX - 7 - ceil(size.width), y: round(rect.midY - size.height / 2)),
        withAttributes: attributes)
    }
    Design.rule.setFill()
    NSRect(x: rect.maxX - 1, y: rect.minY + 6, width: 1, height: rect.height - 12).fill()
  }
}
