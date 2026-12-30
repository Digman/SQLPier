import AppKit

extension QueryPane {
  var completedReport: Bool {
    // A failed cache read cannot invalidate a completed claim about the query.
    !job.isEmpty && !lastSQL.isEmpty && !pendingStart && !running && !closedSession
      && !missingReceipt
      && (disconnect == .afterQuery || (!failed && !statusUnknown && !pageLoading))
  }
  var canToggleProfiling: Bool {
    !running && !pendingStart && !pageLoading && !closedSession && !sessionLost
  }
  var queryReport: QueryReport {
    let valid = completedReport
    return QueryReport(
      sql: valid ? lastSQL : "", rows: valid ? resultRows : 0, sets: valid ? resultCount : 0,
      serviceMS: valid ? executionMS : 0, totalMS: valid ? totalMS : 0,
      truncated: valid && resultTruncated,
      requested: valid && askedForAnalysis, analysis: valid ? analysis : nil,
      disconnect: disconnect)
  }
  func displayReport() {
    if profilerPane == nil {
      let pane = ProfilerPane(self)
      bottom.addSubview(pane)
      profilerPane = pane
    }
    detailBox.isHidden = true
    profilerPane?.isHidden = false
    profilerPane?.show(queryReport)
    layoutRegions()
  }
  func toggleProfiling() {
    guard canToggleProfiling else { return }
    profileQueries.toggle()
    profilerPane?.refreshToggle()
    tabSignature = ""
    let visible = mode
    if visible == "classic.profiler" {
      showSection(visible)
    } else if !previewActive && mode != "classic.info" {
      refreshOutput()
    }
  }
  func reportMenu(header: Bool = true) -> NSMenu {
    let menu = NSMenu()
    let idle = !running && !pendingStart && !pageLoading && !closedSession
    let source = job
    let request = requestNumber
    if header && mode != "classic.profiler" {
      menu.entry("menu.queryReport", "chart.bar", idle && canSwitchOutput) { [weak self] in
        self?.showSection("classic.profiler")
      }
      menu.requireTarget { [weak self] in self?.canSwitchOutput == true }
    }
    menu.entry("menu.autoProfile", "", canToggleProfiling) { [weak self] in self?.toggleProfiling() }
    menu.items.last?.toolTip = Shortcuts.shared.help(["menu.autoProfile"], title: L("perf.scope"))
    menu.items.last?.state = profileQueries ? .on : .off
    if profilerPane?.hasServiceWarning == true {
      menu.entry("perf.settings", "gearshape") {
        (NSApp.delegate as? App)?.presentSettings(3)
      }
    }
    menu.divide()
    menu.entry("perf.copy", "doc.on.doc", completedReport) { [weak self] in self?.copyReport() }
    menu.entry("ai.copyPlan", "doc.on.doc", completedReport) { [weak self] in
      self?.copyAIContext(report: true)
    }
    menu.entry("perf.save", "square.and.arrow.up", completedReport && !savingOutput) {
      [weak self] in
      self?.saveReport()
    }
    menu.requireTarget { [weak self] in
      guard let self, let ws = self.workspace else { return false }
      return ws.owner?.active === ws && ws.current === self && self.job == source
        && self.requestNumber == request && self.window?.attachedSheet == nil
        && !self.running && !self.pendingStart && !self.pageLoading
    }
    return menu
  }
  func copyReport() {
    guard completedReport else { return }
    Self.publishText(queryReport.plain, to: .general)
  }
  func saveReport() {
    guard completedReport else { return }
    let report = queryReport
    saveOutput(
      name: "SQLPier-Profile.html", type: .html, privacy: L("perf.privacy"),
      valid: { $0.completedReport }
    ) { report.html }
  }
}

final class ProfilerPane: NSView {
  weak var tab: QueryPane?
  private let bar = Panel(Design.chrome)
  private let control = NSSegmentedControl(
    labels: QueryReport.Section.allCases.map(\.title),
    trackingMode: .selectOne, target: nil, action: nil)
  private let narrow = popup(QueryReport.Section.allCases.map(\.title))
  private let automatic = NSButton(checkboxWithTitle: L("perf.automatic"), target: nil, action: nil)
  private let note = label("", 11)
  private static let minimumNoteHeight: CGFloat = 93

  // 使用未扣除底栏的高度计算，避免缩放时由上一帧的隐藏状态决定布局。
  func coversSummary(_ text: String, availableHeight: CGFloat) -> Bool {
    !isHidden && availableHeight >= Self.minimumNoteHeight && note.stringValue == text
  }

  private var availability: ProfileAvailability?
  var hasServiceWarning: Bool { availability?.warning != nil }
  private var checkNumber = 0
  private lazy var settings = Button(L("perf.settings"), "gearshape") {
    (NSApp.delegate as? App)?.presentSettings(3)
  }
  private let grid = PreviewGrid()
  private let sql = SQLPreview()
  private lazy var box = scrollPane(sql, horizontal: false)
  private lazy var copyAction = Button(icon: "doc.on.doc", tip: L("perf.copy")) { [weak self] in
    self?.tab?.copyReport()
  }
  private lazy var saveAction = Button(icon: "square.and.arrow.up", tip: L("perf.save")) {
    [weak self] in self?.tab?.saveReport()
  }
  private var report: QueryReport?
  private var section = QueryReport.Section.overview
  var responder: NSView { section == .sql ? sql : grid.table }

  init(_ owner: QueryPane) {
    tab = owner
    super.init(frame: .zero)
    bar.edges = .minYEdge
    control.segmentStyle = .rounded
    control.controlSize = .small
    control.target = self
    control.action = #selector(selectSection(_:))
    control.setAccessibilityLabel(L("perf.section"))
    narrow.target = self
    narrow.action = #selector(selectSection(_:))
    narrow.controlSize = .small
    narrow.setAccessibilityLabel(L("perf.section"))
    automatic.target = self
    automatic.action = #selector(changeCapture)
    automatic.controlSize = .small
    // AppKit may keep a regular-size label when only controlSize changes.
    // These are sub-sections of the 12 pt output tabs, not result content.
    let secondary = NSFont.systemFont(ofSize: 11, weight: .regular)
    control.font = secondary
    narrow.font = secondary
    automatic.font = secondary
    settings.font = secondary
    automatic.toolTip = L("perf.scope")
    automatic.setAccessibilityLabel(L("perf.automatic"))
    note.textColor = Design.muted
    grid.table.profilePane = self
    grid.table.allowsMultipleSelection = true
    grid.table.allowsColumnReordering = false
    grid.table.usesAlternatingRowBackgroundColors = true
    grid.table.gridStyleMask = [.solidVerticalGridLineMask]
    grid.table.style = .plain
    sql.usesFindBar = true
    sql.textContainerInset = NSSize(width: 12, height: 10)
    sql.autoresizingMask = [.width, .height]
    sql.backgroundColor = Design.canvas
    sql.setAccessibilityLabel("SQL")
    bar.add(control, narrow, automatic, copyAction, saveAction)
    settings.isHidden = true
    add(bar, note, settings, grid.boxView, box)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    let barHeight: CGFloat = 30
    let top = h - barHeight
    bar.box(0, top, w, barHeight)
    let automaticWidth = automatic.intrinsicContentSize.width + 5
    let saveVisible = w > 260
    saveAction.isHidden = !saveVisible
    copyAction.isHidden = w <= 288
    let right = w - (saveVisible ? 34 : 4) - (copyAction.isHidden ? 0 : ToolbarGeometry.button)
    saveAction.iconBox(w - 32, 1)
    copyAction.iconBox(saveAction.frame.minX - ToolbarGeometry.button, 1)
    automatic.isHidden = right - automaticWidth < 96
    automatic.box(right - automaticWidth, 4, automaticWidth, 22)
    let available = max(0, right - (automatic.isHidden ? 0 : automaticWidth) - 18)
    control.isHidden = available < control.intrinsicContentSize.width
    narrow.isHidden = !control.isHidden
    control.box(8, 4, min(available, control.intrinsicContentSize.width), 22)
    narrow.box(8, 4, min(160, available), 22)
    let statusInFooter = tab?.statusUnknown == true && tab?.summary.stringValue == note.stringValue
    let banner: CGFloat = h < Self.minimumNoteHeight || statusInFooter ? 0 : 25
    note.isHidden = banner == 0
    settings.isHidden = availability?.warning == nil || banner == 0 || w < 256
    let serviceWidth: CGFloat =
      settings.isHidden ? 0 : min(158, settings.intrinsicContentSize.width + 20)
    settings.box(w - serviceWidth - 8, top - banner + 1, serviceWidth, banner - 2)
    note.box(11, top - banner + 3, w - 22 - serviceWidth, banner - 5)
    grid.boxView.box(0, 0, w, top - banner)
    box.box(0, 0, w, top - banner)
    sql.frame.size.width = box.contentView.bounds.width
  }
  #if SQLPIER_UI_TESTS
    func checkNoteLayout(_ capture: () -> Void) {
      guard let tab, let report else { preconditionFailure("Expected a visible report") }
      let initial = tab.bottom.frame, page = section, service = availability
      defer {
        tab.bottom.frame = initial
        section = page
        availability = service
        render()
        tab.layoutRegions()
      }
      func resize(_ height: CGFloat) {
        tab.bottom.setFrameSize(NSSize(width: initial.width, height: height + tab.resultTabs.itemHeight + 1))
        tab.layoutRegions()
        layoutSubtreeIfNeeded()
      }
      availability = .supported
      for item in QueryReport.Section.allCases {
        section = item
        render()
        resize(250)
        precondition(!note.isHidden && !note.stringValue.isEmpty)
        precondition(tab.summary.isHidden == (note.stringValue == tab.summary.stringValue))
        precondition(frame.minY == (tab.summary.isHidden ? 0 : 22))
      }
      section = .diagnostics
      render()
      precondition(report.shouldCheckProfiler && note.stringValue == L("perf.noProfile"))
      for h: CGFloat in [92, 93, 110, 92, 250] {
        resize(h)
        precondition(note.isHidden == (h < 93) && note.isHidden != tab.summary.isHidden)
        precondition(frame.height == h - (h < 93 ? 22 : 0))
      }
      capture()
      tab.summary.stringValue = L("perf.saved")
      tab.layoutSubtreeIfNeeded()
      precondition(!tab.summary.isHidden && frame.minY == 22)
      availability = .unsupported("test")
      renderNote(report, original: report.table(section).note)
      tab.layoutSubtreeIfNeeded()
      precondition(!note.isHidden && !tab.summary.isHidden && tab.summary.stringValue == L("perf.needRestart"))
      availability = .unknown
      renderNote(report, original: report.table(section).note)
      tab.layoutSubtreeIfNeeded()
      precondition(!note.isHidden && tab.summary.isHidden && note.stringValue == L("perf.checkFailed"))
      print("QA profiler: single note, height changes, distinct warnings and save feedback OK")
    }

    func checkSectionTypography() {
      let initial = frame
      defer {
        frame = initial
        layoutSubtreeIfNeeded()
      }
      for width: CGFloat in [360, 1100] {
        setFrameSize(NSSize(width: width, height: 250))
        layoutSubtreeIfNeeded()
        precondition(bar.frame.height == 30)
        precondition(control.isHidden == (width == 360) && narrow.isHidden != control.isHidden)
        for element: NSControl in [control, narrow, automatic] {
          precondition(element.font?.pointSize == 11 && element.frame.height <= 22)
        }
        let active: NSControl = control.isHidden ? narrow : control
        precondition(active.frame.maxX <= automatic.frame.minX)
      }
    }
  #endif

  @objc private func selectSection(_ sender: NSControl) {
    let index = sender === narrow ? narrow.indexOfSelectedItem : control.selectedSegment
    guard let section = QueryReport.Section(rawValue: index) else { return }
    self.section = section
    render()
    window?.makeFirstResponder(responder)
  }
  @objc private func changeCapture() {
    tab?.toggleProfiling()
    refreshToggle()
  }
  func refreshToggle() {
    automatic.state = tab?.profileQueries == true ? .on : .off
    automatic.isEnabled = tab?.canToggleProfiling == true
    copyAction.isEnabled = tab?.completedReport == true && report?.sql.isEmpty == false
    saveAction.isEnabled = copyAction.isEnabled && tab?.savingOutput == false
  }
  func show(_ report: QueryReport) {
    self.report = report
    availability = nil
    checkNumber += 1
    refreshToggle()
    if report.analysis == nil && section != .sql { section = .overview }
    render()
    guard report.shouldCheckProfiler, let tab, !tab.failed, !tab.missingReceipt,
      !tab.statusUnknown
    else { return }
    let ticket = checkNumber
    let generation = tab.generation
    let request = tab.requestNumber
    RPC.send(["op": "ping"]) { [weak self, weak tab] response in
      guard let self, let tab, self.checkNumber == ticket, tab.generation == generation,
        tab.requestNumber == request, !self.isHidden, tab.mode == "classic.profiler",
        !tab.pendingStart, !tab.running, !tab.failed, !tab.closedSession
      else { return }
      self.availability = ProfileAvailability(
        (try? response.get()) as? Object, writableEditor: !tab.profile.flag("readonly"))
      self.renderNote(report, original: report.table(self.section).note)
    }
  }
  func reset() {
    checkNumber += 1
    availability = nil
    isHidden = true
    report = nil
    sql.showSQL("", lite: false)
    grid.table.deselectAll(nil)
    grid.rows = []
    grid.table.reloadData()
  }
  private func render() {
    guard let report else { return }
    control.selectedSegment = section.rawValue
    narrow.selectItem(at: section.rawValue)
    let t = report.table(section)
    grid.boxView.isHidden = section == .sql
    box.isHidden = section != .sql
    renderNote(report, original: t.note)
    if section == .sql {
      sql.font = TextRole.sql.font
      sql.showSQL(report.sqlText, lite: tab?.profile.lite == true,
        version: tab?.workspace?.profile.str("serverVersion") ?? "")
      sql.scrollToBeginningOfDocument(nil)
    } else {
      grid.table.setAccessibilityLabel(section.title)
      grid.table.deselectAll(nil)
      grid.table.rowHeight = Preferences.gridHeight
      grid.shares = t.shares
      let widths: [CGFloat]
      switch section {
      case .overview: widths = [180, 130, 350]
      case .diagnostics: widths = [230, 96, 440]
      case .stages: widths = [228, 112, 125, 76, 124]
      case .timeline: widths = [246, 138, 185]
      case .counters: widths = [244, 156, 182]
      default: widths = []
      }
      grid.set(["columns": t.columns, "rows": t.rows], widths: widths)
      if section != .plan {
        grid.table.tableColumns.last?.resizingMask = [.autoresizingMask, .userResizingMask]
      }
    }
  }
  private func renderNote(_ report: QueryReport, original: String) {
    var message = original
    var hint = section == .overview ? L("perf.scope") : original
    if let tab, !report.sessionLost, tab.failed || tab.missingReceipt || tab.statusUnknown {
      message = tab.message.isEmpty ? tab.summary.stringValue : tab.message
      hint = message
    } else if report.shouldCheckProfiler {
      if let warning = availability?.warning {
        message = warning
        if case .unsupported = availability {
          hint = L("perf.needRestart")
        } else {
          hint = L("perf.checkFailed")
        }
      } else if section == .overview {
        if report.requested, availability == .supported {
          message = L("perf.notEligible")
        } else if !report.requested && tab?.profileQueries == true {
          message = L("perf.pending")
        }
      }
    } else if report.sessionLost || report.truncated {
      hint = report.summary
    }
    note.stringValue = message
    note.toolTip = message == hint ? message : message + "\n" + hint
    settings.toolTip = hint
    note.textColor =
      availability?.warning != nil || report.sessionLost || report.truncated
        || report.analysis?.interrupted == true ? .systemOrange : Design.muted
    tab?.summary.stringValue = hint
    tab?.summary.toolTip = hint
    needsLayout = true
  }

  func find(next: Bool) {
    guard section == .sql else { return }
    let action = NSMenuItem()
    action.tag = (next ? NSTextFinder.Action.nextMatch : .showFindInterface).rawValue
    sql.performTextFinderAction(action)
  }
  func copyRows() {
    guard tab?.completedReport == true, !isHidden, section != .sql else { return }
    grid.copy(.rows(false), column: nil)
  }
  func rowMenu(row: Int, column: Int) -> NSMenu? {
    guard let tab, !isHidden, section != .sql else { return nil }
    let menu = NSMenu()
    if grid.rows.indices.contains(row) {
      if !grid.table.isRowSelected(row) {
        grid.table.selectRowIndexes([row], byExtendingSelection: false)
      }
      let selected = grid.table.selectedRowIndexes
      let source = tab.job
      let mode = section
      _ = menu.addGridCopies(
        selected: selected.count, visible: grid.rows.count, block: false,
        cell: grid.table.tableColumns.indices.contains(column)
      ) { [weak self] action in
        self?.grid.copy(action, row: row, column: column)
      }
      menu.requireTarget { [weak self] in
        guard let self, !self.isHidden, self.section == mode, let tab = self.tab,
          let ws = tab.workspace
        else { return false }
        return tab.completedReport && ws.current === tab && ws.owner?.active === ws
          && tab.job == source && self.grid.table.selectedRowIndexes == selected
          && tab.window?.attachedSheet == nil
      }
      menu.divide()
    }
    let reportMenu = tab.reportMenu(header: false)
    for item in reportMenu.items {
      item.menu?.removeItem(item)
      menu.addItem(item)
    }
    return menu
  }
}

/// A bounded share of the measured stages, never a share of wall time.
final class StageShare: NSTextField {
  var share: CGFloat = 0
  override func draw(_ dirtyRect: NSRect) {
    let strip = bounds.insetBy(dx: 1, dy: 3)
    Design.accent.withAlphaComponent(0.18).setFill()
    NSBezierPath(
      roundedRect: NSRect(
        x: strip.minX, y: strip.minY, width: strip.width * share, height: strip.height),
      xRadius: 3, yRadius: 3
    ).fill()
    super.draw(dirtyRect)
  }
}
