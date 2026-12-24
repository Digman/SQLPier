import AppKit

final class ResultSummary: NSTextField {
  var visibilityChanged: (() -> Void)?
  override var stringValue: String {
    didSet {
      if oldValue.isEmpty != stringValue.isEmpty { visibilityChanged?() }
    }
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
    var sendSubmission: StartDelivery.Sender = RPC.send
  #endif
  private(set) var editRevision = 0
  func syncPresentation(_ source: Object) {
    for key in ["name", "mode", "viewRevision"] { profile[key] = source[key] }
  }
  var caption: String, tableName = "", dbName = "", job = "", running = false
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
  var fields: Cells = [], pk = [Int](), generation = 0, fetchingFields = false, isView = false
  var lease = "", pendingStart = false, pendingCancel = false
  var page = 0, pages = 0, set = 0, resultCount = 0, rows: Cells = [], display: Cells = [],
    cols = [String]()
  var fieldSheet: FieldSheet?
  var rowSheet: RowEditor?
  var exportSheet: ExportSheet?
  var schemaExport: SchemaExportSheet?
  var definitionSheet: ObjectDefinitionSheet?
  var resultTruncated = false
  var rowChange: RowChange?
  var rowCheck: CatalogReader?
  var typedPage = false
  var gridVersion = 0, inlineLimit = Int.max
  var selectionRead: (progress: Progress, previous: String)?
  var history = [String](), tableResult = false, queryWasTable = false
  weak var tabButton: Button?
  var changed = false { didSet { if changed != oldValue { updateTabIcon() } } }
  func updateTabIcon() {
    tabButton?.symbol = changed ? "circle.fill" : tableName.isEmpty ? "doc.text" : "tablecells"
    tabButton?.iconSize = changed ? 8 : 13
    tabButton?.toolTip = changed ? caption + " · " + L("result.unsaved") : caption
    tabButton?.needsDisplay = true
  }
  var document: SQLDocument?
  let editor = Editor(), divider = NSSplitView(), top = Panel(Design.canvas),
    bottom = Panel(Design.canvas)
  let grid = CellGrid(), filter = NSSearchField(), summary = ResultSummary(labelWithString: ""),
    pager = label("", 11)
  var message = "", lastSQL = ""
  var refreshedRows: (text: String, partial: Bool)?
  var pageLoading = false, closedSession = false, statusUnknown = false
  lazy var checkStatus = Button(L("query.readStatus"), "arrow.clockwise") { [weak self] in
    self?.checkExecutionStatus()
  }
  var canUseGrid: Bool {
    !running && !pageLoading && !failed && filterIssue == nil && !job.isEmpty && mode.isEmpty
      && !textMode
      && !cols.isEmpty
  }
  var executionMS = 0, totalMS = 0, resultRows = 0, failed = false, started = Date()
  let tip = label(Shortcuts.shared.tips, 11), resultTabs = Strip(),
    resultBand = Panel(Design.tabBand), scope = label("", 11, .medium)
  let detail = OutputText(), preview = PreviewGrid()
  var messages = QueryMessages()
  var submissionRefused = false
  var previewTarget: String?
  var tableSnapshot: TablePreview?
  lazy var tableBar = TableBrowseBar(self)
  lazy var gridEditing = GridEditing(self)
  var profilerPane: ProfilerPane?
  enum Disconnect { case beforeQuery, afterQuery }
  private(set) var disconnect: Disconnect?
  var sessionLost: Bool { disconnect != nil }
  func interruptSample() {
    closeRisk.willSend(confirmed: true)
    recordGridDisconnect(before: false)
    workspace?.updateRun()
  }
  func recordGridDisconnect(before: Bool) {
    disconnect = before ? .beforeQuery : .afterQuery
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
  var previewLoading = false {
    didSet { if oldValue && !previewLoading { tableBar.stopActivity() } }
  }
  var requestNumber = 0 {
    didSet {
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
  lazy var resultMore: Button = Button("", "ellipsis", tip: L("layout.resultOptions")) {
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
  lazy var back = Button("", "chevron.left", tip: L("ui.previous_page")) { [weak self] in
    self?.jump(-1)
  }
  lazy var next = Button("", "chevron.right", tip: L("ui.next_page")) { [weak self] in self?.jump(1)
  }
  init(_ ws: Workspace, _ title: String, sql: String) {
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
    tip.textColor = Design.muted
    tip.toolTip = tip.stringValue
    tip.maximumNumberOfLines = 1
    editor.isRichText = false
    editor.isAutomaticQuoteSubstitutionEnabled = false
    editor.isAutomaticDashSubstitutionEnabled = false
    editor.isAutomaticTextReplacementEnabled = false
    editor.isAutomaticSpellingCorrectionEnabled = false
    editor.isContinuousSpellCheckingEnabled = false
    editor.usesFindPanel = true
    editor.usesFindBar = true
    editor.allowsUndo = true
    editor.font = TextRole.sql.font
    editor.backgroundColor = Design.canvas
    editor.textColor = Design.text
    editor.insertionPointColor = Design.accent
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 2
    editor.defaultParagraphStyle = paragraph
    editor.textContainerInset = NSSize(
      width: Design.size("editor", "gutter", 54), height: Design.size("editor", "inset", 16))
    editor.isVerticallyResizable = true
    editor.isHorizontallyResizable = false
    editor.textContainer?.widthTracksTextView = true
    editor.autoresizingMask = [.width]
    editor.frame = NSRect(x: 0, y: 0, width: 820, height: 200)
    editor.string = sql
    editor.delegate = self
    editor.textStorage?.addAttribute(
      .paragraphStyle, value: paragraph,
      range: NSRange(location: 0, length: (sql as NSString).length))
    editor.typingAttributes = [
      .paragraphStyle: paragraph, .font: editor.font!, .foregroundColor: Design.text,
    ]
    editor.highlight()
    editor.setAccessibilityLabel(L("ui.sql_editor"))
    grid.pane = self
    preview.table.output = self
    preview.table.allowsMultipleSelection = true
    preview.table.allowsColumnReordering = false
    preview.table.style = .plain
    preview.table.rowSizeStyle = .custom
    preview.table.usesAutomaticRowHeights = false
    preview.table.intercellSpacing = NSSize(width: 1, height: 1)
    preview.table.target = self
    preview.table.doubleAction = #selector(inspectPreviewClicked)
    preview.boxView.backgroundColor = Design.canvas
    preview.boxView.drawsBackground = true
    bottom.add(tableBar, previewFind)
    grid.delegate = self
    grid.dataSource = self
    grid.backgroundColor = Design.canvas
    grid.gridColor = Design.rule
    grid.intercellSpacing = NSSize(width: 1, height: 1)
    grid.style = .plain
    grid.rowSizeStyle = .custom
    grid.usesAutomaticRowHeights = false
    grid.headerView = GridHeader(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
    gridBox.backgroundColor = Design.canvas
    gridBox.drawsBackground = true
    grid.allowsMultipleSelection = true
    grid.allowsColumnSelection = false
    grid.allowsColumnReordering = false
    grid.rowHeight = Design.size("row", "height", 25)
    grid.gridStyleMask = [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
    grid.target = self
    grid.doubleAction = #selector(inspectClicked)
    grid.columnAutoresizingStyle = .noColumnAutoresizing
    grid.setAccessibilityLabel(L("ui.query_results"))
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
    summary.visibilityChanged = { [weak self] in self?.needsLayout = true }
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
    bottom.add(viewChoice, viewDivider)
    applyPreferences()
    pager.alignment = .center
    pager.textColor = Design.muted
    filter.bezelStyle = .roundedBezel
    top.onResize = { [weak self] in self?.layoutLossNotice() }
    bottom.onResize = { [weak self] in self?.layoutResults() }
  }
  required init?(coder: NSCoder) { fatalError() }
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
    let w = bottom.bounds.width
    let h = bottom.bounds.height
    let bandHeight = resultTabs.itemHeight + 1
    let controlsHeight: CGFloat = mode.isEmpty ? 35 : 0
    let y = h - bandHeight - controlsHeight
    resultBand.box(0, h - bandHeight, w, bandHeight)
    resultTabs.box(0, 1, w - 39, bandHeight - 1)
    resultMore.box(w - 35, 2, 30, 28)
    let choiceWidth = max(84, viewChoice.intrinsicContentSize.width + 15)
    viewChoice.isHidden = !mode.isEmpty
    viewChoice.box(2, y + 3, choiceWidth, 29)
    viewDivider.box(choiceWidth + 6, y + 9, 1, 17)
    let start = choiceWidth + 17
    let filterWidth = max(115, min(190, w - 380))
    filter.isHidden = w < 470 || !mode.isEmpty
    filter.box(w - filterWidth - 135, y + 5, filterWidth, 25)
    let room = (filter.isHidden ? w - 128 : filter.frame.minX) - start - 6
    scope.isHidden = room < 55 || !mode.isEmpty || columnFilter != nil
    scope.box(start, y + 8, min(230, max(0, room)), 18)
    clearCondition.isHidden = columnFilter == nil || !mode.isEmpty || room < 24
    clearCondition.box(start, y + 4, min(245, room), 27)
    viewDivider.isHidden = scope.isHidden && clearCondition.isHidden
    back.box(w - 125, y + 3, 28, 28)
    pager.box(w - 98, y + 8, 64, 18)
    next.box(w - 32, y + 3, 28, 28)
    let browsing = mode == "classic.table_data" && !preview.boxView.isHidden
    let gutter: CGFloat = 42
    let strip = gridEditing.visible
    let statusHeight: CGFloat =
      (browsing || mode.isEmpty && summary.stringValue.isEmpty) && !statusUnknown ? 0 : 22
    let footer: CGFloat = strip ? 31 : statusHeight
    gridEditing.isHidden = !strip
    gridEditing.box(0, 0, w - (gridEditing.uncertain ? 198 : 0), strip ? 31 : 0)
    summary.isHidden = strip || footer == 0
    gridBox.box(gutter, footer, w - gutter, y - footer)
    summary.box(10, 2, w - (statusUnknown ? 208 : 20), 18)
    checkStatus.box(w - 192, strip ? 4 : 0, 190, 22)
    let sourceHeight: CGFloat = tableBar.isHidden ? 0 : 35
    tableBar.box(0, y - sourceHeight, w, sourceHeight)
    detailBox.box(0, footer, w, y - footer - sourceHeight)
    detail.frame = detailBox.contentView.bounds
    let bar: CGFloat = previewFind.isHidden ? 0 : 32
    previewFind.box(0, y - sourceHeight - bar, w, bar)
    let previewHeight = y - footer - sourceHeight - bar
    let previewGutter = browsing ? tableBar.gutter : 0
    preview.boxView.box(previewGutter, footer, w - previewGutter, previewHeight)
    marks.isHidden = !browsing && (!mode.isEmpty || textMode)
    marks.box(0, footer, browsing ? previewGutter : gutter, browsing ? previewHeight : y - footer)
    profilerPane?.box(0, 22, w, h - bandHeight - 22)
  }
  func textViewDidChangeSelection(_ notification: Notification) {
    editor.needsDisplay = true
    if workspace?.current === self { workspace?.updateRun() }
  }
  func textDidChange(_ notification: Notification) {
    if Preferences.hints && !sessionLost && tip.isHidden != (editor.textStorage?.length != 0) {
      layoutLossNotice()
    }
    editRevision += 1
    changed = true
    editor.highlight()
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
  func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
    guard let col, let i = Int(col.identifier.rawValue) else { return nil }
    if let input = gridEditing.cell(tableView, row: row, column: i) { return input }
    guard display.indices.contains(row),
      display[row].indices.contains(i)
    else { return nil }
    let id = NSUserInterfaceItemIdentifier("Cell")
    let cell =
      tableView.makeView(withIdentifier: id, owner: self) as? GridField
      ?? GridField(labelWithString: "")
    cell.identifier = id
    cell.show(display[row][i])
    return cell
  }
  var sortIndex: Int?, ascending = true
  var columnFilter: ColumnFilter?
  var filteredResult: ResultFilter?
  var filterRead: Progress?
  var filterIssue: String?
  lazy var clearCondition: Button = {
    let button = Button("", "xmark.circle.fill", tip: L("grid.clearColumn")) { [weak self] in
      self?.columnFilter = nil
      self?.applyFilter()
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
    ascending = sortIndex == i ? !ascending : true
    sortIndex = i
    renderGrid()
  }
  func run(all: Bool = false, explain: Bool = false, extended: Bool = false) {
    guard !running else { return }
    do {
      let script = SQLScript(editor.string, lite: profile.lite)
      let range = editor.selectedRange()
      let raw = try script.executable(range, all: all)
      guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
      if explain || extended {
        runSQL(try SQLScript.plan(raw, lite: profile.lite, extended: extended))
      } else {
        let collect = profileQueries && QueryAnalysis.eligible(raw, lite: profile.lite)
        runSQL(
          raw, origin: .editor, historySource: script.historySource(range, all: all),
          collect: collect)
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
  /// or releasing its old page. Recreate it after a metadata round trip.
  func startRequest(_ sql: String, origin: QueryOrigin, collect: Bool = false) throws -> Object {
    guard sql.utf8.count <= 8 << 20 else { throw PierError(L("server.sizeSQL")) }
    var request: Object = [
      "op": "start", "deferCells": true, "revision": profile.num("revision"), "session": session,
      "lease": lease, "requestID": UUID().uuidString,
      "database": dbName, "id": profile.str("id"), "sql": sql,
    ]
    for (k, v) in origin.flags(readOnly: profile.flag("readonly"), profile: collect) {
      request[k] = v
    }
    _ = try RPC.frame(request)
    return request
  }

  var canAdoptDatabase: Bool {
    dbName.isEmpty && !running && !pendingStart && !missingReceipt && !closedSession
      && lease.isEmpty && job.isEmpty
  }
  var canReadStatus: Bool {
    // A lost database connection still permits reading a cached job by ID.
    !pendingStart && !pageLoading && !closedSession
      && ((!sessionLost && missingReceipt)
        || (delivery == nil && !job.isEmpty && (!submissionRefused || statusUnknown)))
  }
  func checkExecutionStatus() {
    if let action = gridEditing.operation {
      action.check()
      return
    }
    guard canReadStatus else { return }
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
    collect: Bool = false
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
    let request: Object
    do {
      request = try startRequest(
        sql, origin: origin, collect: collect && !table && change == nil)
    } catch {
      notice(L("query.notSent"), error.localizedDescription)
      return
    }
    invalidateFilter()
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
    running = true
    summary.stringValue = L("ui.running_2")
    workspace?.updateRun()
    cancelSelectionRead()
    generation += 1
    let g = generation
    let mayChange = origin.mayChangeSession(
      sql, readOnly: profile.flag("readonly"), lite: profile.lite)
    // A mutation may already have committed when its acknowledgement is lost.
    if request.flag("confirmed") || change != nil {
      invalidatePreview()
      if change?.affected == nil { lastSQL = sql }
    }
    let previous = closeRisk
    closeRisk.willSend(confirmed: mayChange)
    #if SQLPIER_UI_TESTS
      let sender = sendSubmission
    #else
      let sender = RPC.send
    #endif
    let submission = StartDelivery(request, send: sender) { [weak self] res in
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
        if let change, change.affected != nil {
          self.message =
            change.outcome + "  ·  " + L("row.noReload") + "  ·  " + L("query.receiptMissing")
        } else {
          self.message = L("query.receiptMissing")
        }
        self.summary.stringValue = self.message
        self.summary.toolTip = self.message
        self.summary.textColor = .systemOrange
        self.layoutRegions()
        self.workspace?.updateRun()
      case .refused(let e):
        self.delivery = nil
        self.closeRisk = previous
        self.running = false
        self.failed = true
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
        self.delivery = nil
        self.statusUnknown = false
        self.checkStatus.isHidden = true
        self.failed = false
        self.running = true
        if !self.job.isEmpty { RPC.send(["op": "release", "job": self.job]) { _ in } }
        self.lease = acceptedLease
        if self.profile.str("id") == "demo" && origin == .editor && mayChange {
          self.sampleChanged = true
        }
        self.job = j
        self.submissionRefused = false
        self.refreshedRows = nil
        self.closeRisk.accepted(job: j, sql: sql, confirmed: mayChange)
        self.lastSQL = sql
        self.analysis = nil
        self.askedForAnalysis = request.flag("profileQuery")
        self.history.insert(historySource ?? sql, at: 0)
        if self.history.count > 100 { self.history.removeLast() }
        self.set = 0
        self.page = 0
        self.resultCount = 0
        self.mode = ""
        self.textMode = false
        self.requestNumber += 1
        self.totalMS = 0
        self.queryWasTable = table
        self.tableResult = false
        self.sortIndex = nil
        self.columnFilter = nil
        self.filter.stringValue = ""
        self.messages.deliveryFailure = nil
        self.message = ""
        self.detail.string = ""
        self.rows.removeAll()
        self.pages = 0
        self.typedPage = false
        self.back.isEnabled = false
        self.next.isEnabled = false
        self.renderGrid()
        self.pager.stringValue = ""
        self.refreshOutput()
        if self.pendingCancel { self.stop() }
        self.reloadPage()
      }
    }
    delivery = submission
    submission.submit()
  }
  func reloadPage() {
    guard delivery == nil, !pendingStart, !job.isEmpty else { return }
    // A filtered display page may span several physical pages.
    if !running && !failed && hasGridFilter && pages > 1 {
      reloadFilteredPage()
      return
    }
    pageLoading = true
    back.isEnabled = false
    next.isEnabled = false
    pager.stringValue = "…"
    checkStatus.isEnabled = false
    workspace?.updateRun()
    cancelSelectionRead()
    generation += 1
    let g = generation
    var request: Object = ["op": "page", "job": job, "set": set, "page": page, "typed": true]
    if askedForAnalysis && analysis == nil { request["includeAnalysis"] = true }
    RPC.send(request) {
      [weak self] res in
      guard let self, g == self.generation else { return }
      do {
        guard let r = try res.get() as? Object else { throw PierError(L("ui.invalid_result")) }
        self.pageLoading = false
        self.statusUnknown = false
        self.checkStatus.isHidden = true
        self.showPage(r)
        self.layoutRegions()
        if self.running && !self.statusUnknown {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, g == self.generation else { return }
            self.reloadPage()
          }
        }
      } catch { self.pageFailure(error) }
    }
  }
  func pageFailure(_ error: Error) {
    let expired = (error as? PierError)?.expired == true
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
    if expired { running = false }
    statusUnknown = !expired
    checkStatus.isEnabled = !expired && canReadStatus
    checkStatus.isHidden = expired
    message = expired ? L("connection.lost") : L("query.unknown") + " " + error.localizedDescription
    if let change = rowChange {
      if expired {
        rowChangeFailed(change, message)
        workspace?.updateRun()
        layoutRegions()
        return
      } else if change.affected != nil {
        message = change.outcome + "  ·  " + message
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
  func showPage(_ r: Object) {
    let result = TypedRows(r, lite: profile.lite)
    guard result.validWidth else {
      pageFailure(PierError(L("ui.invalid_result")))
      return
    }
    let awaitingCompletion = running
    running = !r.flag("done")
    if !running && r.flag("sessionLost") {
      disconnect = r.str("error").isEmpty ? .afterQuery : .beforeQuery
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
      closeRisk.completed(
        job: job, success: !failed && !resultTruncated,
        transactionActive: profile.lite ? r["transactionActive"] as? Bool : nil,
        manualCommit: !profile.lite && r.flag("manualCommit"))
    }
    workspace?.updateRun()
    resultCount = r.num("sets")
    pages = r.num("pages")
    if !cols.elementsEqual(r.columns, by: SQL.sameName) {
      cols = r.columns
      for col in grid.tableColumns { grid.removeTableColumn(col) }
      for (i, c) in cols.enumerated() {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(i)))
        col.headerCell = ColumnTitle(textCell: c)
        col.title = c
        col.minWidth = 54
        let maxLen = result.rows.prefix(20).map { cellText($0[i]).prefix(40).count }.max() ?? 0
        col.width = CGFloat(max(68, min(400, max(c.count, maxLen) * 8 + 35)))
        col.isEditable = false
        grid.addTableColumn(col)
      }
    }
    rows = result.rows
    let deferred = r["deferredCells"] != nil
    let limit = r.num("inlineLimit")
    inlineLimit = result.reliable && (1...(128 << 10)).contains(limit) ? limit : .max
    filter.placeholderString = L(deferred ? "large.filter" : "ui.filter_page")
    filter.isEnabled = !running && !failed && !cols.isEmpty
    filter.toolTip = L("grid.searchHelp") + (deferred ? "\n" + L("grid.searchDeferred") : "")
    filter.setAccessibilityLabel(filter.placeholderString)
    typedPage = result.reliable
    let err = r.str("error")
    failed = !err.isEmpty
    tableResult = queryWasTable && err.isEmpty && !running && !tableName.isEmpty && set == 0
    renderGrid(resetScroll: true)
    message = L(
      "result.summary",
      [
        "rows": String(r.num("count")), "affected": String(r.num("affected")),
        "ms": String(r.num("ms")),
      ])
    if r.num("affected") == 0 && !cols.isEmpty {
      message = L("result.read", ["rows": String(r.num("count")), "ms": String(r.num("ms"))])
    }
    if r.flag("truncated") { message += "  ·  " + L("ui.truncated") }
    if !err.isEmpty { message = L("ui.verify_outcome") + displayError(err) }
    if let disconnect {
      message = QueryReport.disconnectMessage(
        before: disconnect == .beforeQuery, truncated: resultTruncated)
    }
    if let refreshedRows { message = refreshedRows.text + "  ·  " + message }
    if !running && rowChange == nil {
      messages.record(job: job, text: message, sql: lastSQL, failed: failed || sessionLost)
    }
    refreshResultCount()
    scope.toolTip = profile.flag("readonly") ? L("ui.read_only_connection") : L("result.editHelp")
    scope.textColor = tableResult && !profile.flag("readonly") ? Design.positive : Design.muted
    if sessionLost {
      lostMessage.stringValue = lostCaption
      lostMessage.toolTip = message
      scope.stringValue = L("perf.lost")
      scope.toolTip = message
      scope.textColor = .systemOrange
    }
    summary.stringValue =
      (running ? L("ui.loading") : "")
      + (r.flag("truncated") || !err.isEmpty || sessionLost || cols.isEmpty || refreshedRows != nil
        ? message : "")
    refreshOutput()
    summary.toolTip = message
    summary.textColor = err.isEmpty ? (sessionLost ? .systemOrange : Design.accent) : .systemRed
    if !running && rowChange == nil && (failed || mode == "ui.messages") {
      if failed && bottom.isHidden {
        bottom.isHidden = false
        divider.adjustSubviews()
      }
      showSection("ui.messages")
      if failed { summary.stringValue = message }
    }
    if rowChange == nil && !failed && !running {
      if hasGridFilter && pages > 1 {
        // Recovering an unknown receipt may have replaced an expired index.
        applyFilter()
      } else if refreshedRows != nil || hasGridFilter {
        updateFilterSummary()
      }
    }
    finishRowChange(r)
  }
  func pickHistory() { workspace?.owner?.favorites(history: true) }
  func stop() {
    if let action = gridEditing.operation {
      action.stop()
      return
    }
    if let rowCheck {
      pendingCancel = true
      rowCheck.cancel()
      return
    }
    if pendingStart {
      pendingCancel = true
      return
    }
    guard running, !job.isEmpty else { return }
    let token = job
    RPC.send(["op": "cancel", "job": token]) { [weak self] result in
      guard let self, self.job == token, self.running else { return }
      if case .failure(let error) = result { self.summary.toolTip = error.localizedDescription }
      if self.statusUnknown && !self.pageLoading { self.reloadPage() }
    }
  }
  func close() {
    invalidateFilter()
    cancelSelectionRead()
    generation += 1
    requestNumber += 1
    guard !lease.isEmpty, !closedSession else { return }
    let app = NSApp.delegate as? App
    app?.pendingCloses += 1
    RPC.send(["op": "close", "id": profile.str("id"), "session": session, "lease": lease]) {
      result in
      if case .failure(let e) = result {
        app?.pendingCloseFailure = true
        notice(L("ui.outcome_unknown_verify_state"), e.localizedDescription)
      }
      app?.pendingCloses -= 1
      if let app, app.pendingCloses == 0 {
        app.drain?()
        app.drain = nil
      }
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
final class CellGrid: NSTableView {
  weak var pane: QueryPane?
  override func selectAll(_ sender: Any?) {
    if pane?.gridEditing.selectAll(in: self) != true { super.selectAll(sender) }
  }
  override func keyDown(with event: NSEvent) {
    if pane?.gridEditing.key(event) == true { return }
    super.keyDown(with: event)
  }
  override func menu(for event: NSEvent) -> NSMenu? {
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
    refreshSelection()
    return pane?.rowMenu(r, c)
  }
  var anchor: (Int, Int)?
  var cellColumns = IndexSet() {
    didSet {
      guard oldValue != cellColumns else { return }
      pane?.cancelSelectionRead()
      pane?.gridEditing.update()
    }
  }
  func clearBlock() {
    anchor = nil
    cellColumns.removeAll()
  }
  override func mouseDown(with event: NSEvent) {
    let p = convert(event.locationInWindow, from: nil)
    let r = row(at: p)
    let c = column(at: p)
    pane?.workspace?.owner?.selectFocus(self)
    if pane?.gridEditing.handleDoubleClick(event, in: self, row: r, column: c) == true { return }
    if pane?.gridEditing.move(to: r, column: c) == false { return }
    if r >= 0 && c >= 0 {
      if event.modifierFlags.contains(.shift), let (start, from) = anchor,
        pane?.gridEditing.pending != true
      {
        cellColumns = IndexSet(integersIn: min(c, from)...max(c, from))
        let range = IndexSet(integersIn: min(r, start)...max(r, start))
        selectRowIndexes(
          pane?.gridEditing.selection(in: self, proposed: range) ?? range,
          byExtendingSelection: false)
        refreshSelection()
        return
      }
      anchor = (r, c)
      cellColumns = IndexSet(integer: c)
    } else {
      clearBlock()
    }
    super.mouseDown(with: event)
    refreshSelection()
  }
  func refreshSelection() {
    enumerateAvailableRowViews { row, _ in row.needsDisplay = true }
  }
}

final class GridField: NSTextField {
  func show(_ value: Any) {
    font = TextRole.result.font
    alignment = value is SQLiteNumber || value is NSNumber ? .right : .left
    let deferred = value is DeferredCell
    textColor = value is NSNull ? .tertiaryLabelColor : (deferred ? Design.accent : Design.text)
    toolTip = deferred ? L("large.open") : nil
    lineBreakMode = .byTruncatingTail
    stringValue = String(cellText(value).prefix(512)).replacingOccurrences(of: "\n", with: " ↵ ")
  }
  override func draw(_ dirtyRect: NSRect) {
    let rect = bounds.insetBy(dx: 7, dy: 0)
    let height = font.map { ceil($0.ascender - $0.descender + $0.leading) } ?? 16
    let line = NSMutableParagraphStyle()
    line.lineBreakMode = .byTruncatingTail
    line.alignment = alignment
    (stringValue as NSString).draw(
      in: NSRect(
        x: rect.minX, y: round(rect.midY - height / 2), width: max(1, rect.width),
        height: height + 2),
      withAttributes: [
        .font: font ?? NSFont.systemFont(ofSize: 12),
        .foregroundColor: cell?.backgroundStyle == .emphasized
          ? NSColor.selectedMenuItemTextColor : textColor ?? Design.text, .paragraphStyle: line,
      ])
  }
}
final class GridHeader: NSTableHeaderView {
  private(set) var extendingSort = false

  override func mouseDown(with event: NSEvent) {
    (tableView as? PreviewTable)?.output?.workspace?.owner?.selectFocus(self)
    extendingSort = event.modifierFlags.contains(.command)
    defer { extendingSort = false }
    super.mouseDown(with: event)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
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
    Design.chrome.setFill()
    dirtyRect.intersection(bounds).fill()
    guard let table = tableView else { return }
    for (i, column) in table.tableColumns.enumerated() {
      let rect = headerRect(ofColumn: i)
      if rect.intersects(dirtyRect) {
        column.headerCell.draw(withFrame: rect, in: self)
        if let t = table.delegate as? QueryPane, t.sortIndex == i {
          ((t.ascending ? "↑" : "↓") as NSString).draw(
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
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    (stringValue as NSString).draw(
      in: NSRect(
        x: rect.minX + 7, y: round(rect.midY - 8),
        width: max(1, rect.width - (sortMark == nil ? 22 : 35)), height: 17),
      withAttributes: [
        .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: Design.text,
        .paragraphStyle: style,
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
