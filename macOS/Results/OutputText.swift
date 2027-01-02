import AppKit
import UniformTypeIdentifiers

/// One terminal message per job. Reading another result set or retrying a
/// cached page must not create a second history record.
struct QueryMessages {
  private struct Entry {
    let summary: String
    let sql: String?
    let failed: Bool
    let warning: Bool
  }
  struct Row {
    enum State { case success, failure, warning }
    let summary: NSRange
    let sql: NSRange?
    let state: State
  }
  private var lastJob: String?
  private var entries = [Entry]()
  var errorsOnly = false
  var deliveryFailure: String?
  var count: Int { entries.count }
  private static func limited(_ string: String, _ length: Int) -> String {
    if string.utf8.count <= length { return string }
    var bytes = string.utf8.prefix(length)
    while let last = bytes.last, last >= 0x80 {
      if let prefix = String(exactBytes: bytes) { return prefix + "…" }
      bytes = bytes.dropLast()
    }
    return String(decoding: bytes, as: UTF8.self) + "…"
  }
  private mutating func insert(_ summary: String, sql: String? = nil, failed: Bool, warning: Bool = false) {
    entries.insert(Entry(summary: Self.limited(summary, 4096), sql: sql.map { Self.limited($0, 1024) },
      failed: failed, warning: warning), at: 0)
    if entries.count > 100 { entries.removeLast() }
  }

  /// A refused request has no job to poll. Keep this error separate from a
  /// temporary failure reading a cached page of an earlier job.
  mutating func rejected(_ reason: String) {
    deliveryFailure = nil
    insert(reason, failed: true)
  }
  mutating func record(job: String, text: String, sql: String, failed: Bool, warning: Bool = false) {
    deliveryFailure = nil
    guard !job.isEmpty, job != lastJob else { return }
    lastJob = job
    insert(text, sql: sql, failed: failed, warning: warning)
  }
  mutating func clear(job: String = "") {
    if !job.isEmpty { lastJob = job }
    entries.removeAll()
    deliveryFailure = nil
    errorsOnly = false
  }
  /// 保留原文与 UTF-16 边界。错误和 SQL 都可能有空行，不能从展示文本反推记录。
  func output(transientFailure: String? = nil) -> (text: String, rows: [Row]) {
    var body = "", rows = [Row](), offset = 0
    func append(_ summary: String, _ sql: String?, _ state: Row.State) {
      if !rows.isEmpty { body += "\n\n"; offset += 2 }
      let title = NSRange(location: offset, length: summary.utf16.count)
      body += summary
      offset = NSMaxRange(title)
      let code = sql.map { NSRange(location: offset + 1, length: $0.utf16.count) }
      if let sql, let code {
        body += "\n" + sql
        offset = NSMaxRange(code)
      }
      rows.append(Row(summary: title, sql: code, state: state))
    }
    if let error = transientFailure ?? deliveryFailure, !error.isEmpty {
      append(Self.limited(error, 4096), nil, transientFailure == nil ? .failure : .warning)
    }
    for entry in entries where !errorsOnly || entry.failed {
      append(entry.summary, entry.sql, entry.warning ? .warning : (entry.failed ? .failure : .success))
    }
    if rows.isEmpty { body = L(errorsOnly ? "output.noErrors" : "classic.no_result") }
    return (body, rows)
  }

  func text(transientFailure: String? = nil) -> String {
    output(transientFailure: transientFailure).text
  }

  // 编号仅用于导出。历史页正文保留 SQL，时间和状态由视图单独绘制。
  static func historyText(_ statements: [String]) -> String {
    statements.enumerated().map { "-- \($0.offset + 1)\n" + $0.element }.joined(separator: "\n\n")
  }
}

final class OutputText: NSTextView {
  weak var tab: QueryPane?
  var messageRows = [QueryMessages.Row]()
  var historyRows = [HistoryLog.Row]()
  var historyIndent: CGFloat = 0
  // 与 Editor 一样，避免在 NSTextView 的两次初始化中重复分配状态。
  lazy var highlightedRows = IndexSet()

  // 历史、表格文本和消息复用此视图，不能让上一条消息的样式进入普通文本。
  override var string: String {
    get { super.string }
    set {
      if !messageRows.isEmpty || !historyRows.isEmpty {
        messageRows.removeAll()
        historyRows.removeAll()
        historyIndent = 0
        highlightedRows.removeAll()
        layoutManager?.removeTemporaryAttribute(.foregroundColor,
          forCharacterRange: NSRange(location: 0, length: textStorage?.length ?? 0))
        super.string = ""
        isRichText = true
        typingAttributes = [.font: TextRole.result.font, .foregroundColor: Design.text,
          .paragraphStyle: NSParagraphStyle.default]
      }
      super.string = newValue
    }
  }

  static func logParagraph(indent: CGFloat) -> NSMutableParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.headIndent = indent
    style.firstLineHeadIndent = indent
    style.lineBreakMode = .byWordWrapping
    style.lineSpacing = 1
    return style
  }

  func logCharacters(in rect: NSRect, layout: NSLayoutManager, container: NSTextContainer) -> NSRange {
    let area = rect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
    let glyphs = layout.glyphRange(forBoundingRect: area, in: container)
    return layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
  }

  override func viewWillDraw() {
    super.viewWillDraw()
    if !messageRows.isEmpty || !historyRows.isEmpty { highlightVisibleSQL() }
  }

  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    if !messageRows.isEmpty { drawMessageMarks(in: rect) }
    if !historyRows.isEmpty { drawHistoryMarks(in: rect) }
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    if !historyRows.isEmpty, historyIndent != historyColumnWidth { applyHistoryFont() }
  }

  // 文本结果的 ⌘C 和拖出选区由 AppKit 直接分发，不经过网格命令校验。
  override func copy(_ sender: Any?) {
    guard tab?.requestedPage == nil else { return }
    super.copy(sender)
  }

  override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
    guard tab?.requestedPage == nil else { return false }
    return super.writeSelection(to: board, types: types)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let tab, !tab.detailBox.isHidden,
      ["ui.history", "ui.messages"].contains(tab.mode) || (tab.mode.isEmpty && tab.textMode)
    else { return super.menu(for: event) }
    tab.workspace?.owner?.selectFocus(self)
    window?.makeFirstResponder(self)
    let point = convert(event.locationInWindow, from: nil)
    return tab.textOutputMenu(at: tab.mode == "ui.history" ? historyOffset(at: point) : nil)
  }
}

extension QueryPane {
  func textOutputMenu(at clicked: Int? = nil, to board: NSPasteboard = .general) -> NSMenu {
    let menu = NSMenu()
    let section = mode
    let request = requestNumber
    let source = job
    let selection = detail.selectedRange()
    if section == "ui.history", let clicked,
      let id = HistoryLog.record(at: clicked, in: detail.historyRows),
      let entry = timeline.entries.first(where: { $0.id == id })
    {
      let range = editor.selectedRange(), revision = editRevision
      menu.entry("ctx.copySQL", "doc.on.doc") { Self.publishText(entry.sql, to: board) }
      menu.entry("library.insert", "text.insert", canInsertHistory) { [weak self] in
        guard let self, self.canInsertHistory, self.editRevision == revision,
          self.editor.selectedRange() == range, self.window?.makeFirstResponder(self.editor) == true
        else { return }
        self.editor.breakUndoCoalescing()
        self.editor.insertText(entry.sql, replacementRange: range)
        self.editor.breakUndoCoalescing()
        self.editor.scrollRangeToVisible(self.editor.selectedRange())
      }
      menu.entry("history.openSQL", "plus.rectangle.on.rectangle") { [weak self] in
        self?.workspace?.newTab(sql: entry.sql, draft: true)
      }
      menu.entry("library.pin", "star") { [weak self] in self?.workspace?.owner?.addFavorite(entry.sql) }
      menu.requireTarget { [weak self] in self?.timeline.entries.contains { $0.id == entry.id } == true }
      menu.divide()
    }
    let available = !detail.string.isEmpty && (mode != "ui.history" || !timeline.entries.isEmpty)
    menu.entry("ui.copy", "doc.on.doc", selection.length > 0) { [weak self] in
      self?.detail.copy(nil)
    }
    menu.entry("output.copyAll", "doc.on.doc.fill", available) { [weak self] in
      if let self { Self.publishText(self.detail.string, to: board) }
    }
    menu.entry("ui.select_all", "checklist", available) { [weak self] in self?.detail.selectAll(nil)
    }
    menu.divide()
    menu.entry("ui.find", "magnifyingglass", available) { [weak self] in
      self?.findInOutputOrEditor()
    }
    menu.entry("menu.next", "", available) { [weak self] in self?.findInOutputOrEditor(.nextMatch) }
    menu.entry("grid.previousMatch", "", available) { [weak self] in self?.findInOutputOrEditor(.previousMatch) }
    addOutputActions(menu, key: section)
    menu.requireTarget { [weak self] in
      guard let self, self.mode == section, self.job == source, self.requestNumber == request,
        self.detail.selectedRange() == selection, !self.detailBox.isHidden, let ws = self.workspace
      else { return false }
      return ws.current === self && ws.owner?.active === ws && self.window?.attachedSheet == nil
        && !self.pendingStart && !self.running && !self.pageLoading
    }
    return menu
  }

  private var canInsertHistory: Bool {
    acceptsEditorCommands && editor.isEditable && !editor.hasMarkedText() && editor.selectedRanges.count == 1
  }

  func addOutputActions(_ menu: NSMenu, key: String) {
    if key == "ui.history" {
      menu.divide()
      menu.entry("ui.query_history", "clock", hasQueryHistory) { [weak self] in self?.pickHistory()
      }
      menu.entry("output.saveHistory", "square.and.arrow.down", canSaveHistory) {
        [weak self] in self?.saveHistory()
      }
      menu.divide()
      menu.entry("output.clearHistory", "trash", !history.isEmpty && !savingOutput) { [weak self] in
        self?.clearHistory()
      }
    } else if key == "ui.messages" {
      menu.divide()
      menu.entry("output.errorsOnly", "exclamationmark.triangle") { [weak self] in
        self?.messages.errorsOnly.toggle()
        self?.showSection("ui.messages")
      }
      menu.items.last?.state = messages.errorsOnly ? .on : .off
      menu.entry("history.clearMessages", "trash",
        messages.count > 0 && !statusUnknown && !missingReceipt
      ) { [weak self] in self?.clearMessages() }
    }
  }

  private func clearMessages() {
    let request = requestNumber
    let source = job
    guard let ws = workspace, messages.count > 0, !statusUnknown, !missingReceipt,
      CompactAlert(L("history.clearMessagesConfirm"), L("history.clearMessagesScope"),
        confirm: L("output.clear"), destructive: true).run(),
      ws.current === self, ws.owner?.active === ws, job == source, requestNumber == request,
      !running, !pendingStart, !pageLoading else { return }
    messages.clear(job: job)
    if mode == "ui.messages" { showSection(mode) }
  }

  private func clearHistory() {
    guard let ws = workspace, !history.isEmpty, !savingOutput else { return }
    let request = requestNumber
    let source = job
    let title = L("output.clearConfirm", ["n": String(history.count)])
    let scope = QueryArchive.shared.count > 0 ? L("history.clearWithSaved") : L("output.clearScope")
    guard
      CompactAlert(title, scope, confirm: L("output.clear"), destructive: true)
        .run(),
      ws.current === self, ws.owner?.active === ws, job == source, requestNumber == request,
      !running, !pendingStart, !pageLoading, !savingOutput
    else { return }
    let ids = Set(timeline.entries.map(\.id))
    timeline = QueryTimeline()
    QueryArchive.shared.remove(ids)
    messages.clear(job: job)
    if mode == "ui.history" || mode == "ui.messages" {
      showSection(mode)
    }
  }

  func saveOutput(
    name: String, type: UTType, privacy: String, valid: @escaping (QueryPane) -> Bool,
    render: @escaping () -> String
  ) {
    guard !savingOutput, let window, window.attachedSheet == nil else { return }
    let file = NSSavePanel()
    file.allowedContentTypes = [type]
    file.nameFieldStringValue = name
    file.message = privacy
    let source = job
    let number = requestNumber
    let pageVersion = generation
    file.beginSheetModal(for: window) { [weak self] choice in
      guard let self, choice == .OK, let url = file.url, valid(self), !self.savingOutput,
        self.job == source, self.requestNumber == number, self.generation == pageVersion,
        let ws = self.workspace,
        ws.current === self, ws.owner?.active === ws
      else { return }
      let output: AtomicOutput
      do { output = try AtomicOutput(url) } catch {
        notice(error.localizedDescription)
        return
      }
      self.savingOutput = true
      self.profilerPane?.refreshToggle()
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        let saved = Result {
          try output.save(progress: Progress(totalUnitCount: 1)) { handle in
            try handle.write(contentsOf: Data(render().utf8))
          }
        }
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.savingOutput = false
          self.profilerPane?.refreshToggle()
          switch saved {
          case .success:
            if self.job == source && self.requestNumber == number && self.generation == pageVersion
            {
              self.summary.stringValue = L("perf.saved")
              self.summary.toolTip = self.summary.stringValue
            }
          case .failure(let error):
            notice(L("perf.writeFailure"), error.localizedDescription)
          }
        }
      }
    }
  }

  var historyHasFocus: Bool {
    mode == "ui.history" && !detailBox.isHidden && window?.firstResponder === detail
  }

  var canSaveHistory: Bool {
    !history.isEmpty && !running && !pendingStart && !pageLoading && !savingOutput
  }

  func saveHistory() {
    guard canSaveHistory else { return }
    let statements = history
    saveOutput(
      name: "SQLPier-History.txt", type: .plainText, privacy: L("output.privacy"),
      valid: { !$0.history.isEmpty }
    ) {
      QueryMessages.historyText(statements)
    }
  }
}
