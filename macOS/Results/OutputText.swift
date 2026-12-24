import AppKit
import UniformTypeIdentifiers

/// One terminal message per job. Reading another result set or retrying a
/// cached page must not create a second history record.
struct QueryMessages {
  private struct Entry {
    let text: String
    let failed: Bool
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
      if let prefix = String(bytes: bytes, encoding: .utf8) { return prefix + "…" }
      bytes = bytes.dropLast()
    }
    return String(decoding: bytes, as: UTF8.self) + "…"
  }
  /// A refused request has no job to poll. Keep this error separate from a
  /// temporary failure reading a cached page of an earlier job.
  mutating func rejected(_ reason: String) {
    deliveryFailure = nil
    entries.insert(Entry(text: Self.limited(reason, 4096), failed: true), at: 0)
    if entries.count > 100 { entries.removeLast() }
  }
  mutating func record(job: String, text: String, sql: String, failed: Bool) {
    deliveryFailure = nil
    guard !job.isEmpty, job != lastJob else { return }
    lastJob = job
    let excerpt = Self.limited(sql, 1024)
    entries.insert(Entry(text: Self.limited(text, 4096) + "\n" + excerpt, failed: failed), at: 0)
    if entries.count > 100 { entries.removeLast() }
  }
  mutating func clear(job: String = "") {
    if !job.isEmpty { lastJob = job }
    entries.removeAll()
    deliveryFailure = nil
    errorsOnly = false
  }
  func text(transientFailure: String? = nil) -> String {
    var lines = entries.filter { !errorsOnly || $0.failed }.map(\.text)
    if let error = transientFailure ?? deliveryFailure, !error.isEmpty {
      lines.insert(Self.limited(error, 4096), at: 0)
    }
    if lines.isEmpty { return L(errorsOnly ? "output.noErrors" : "classic.no_result") }
    return lines.joined(separator: "\n\n")
  }

  static func historyText(_ statements: [String]) -> String {
    statements.enumerated().map { "-- \($0.offset + 1)\n" + $0.element }.joined(separator: "\n\n")
  }
}

final class OutputText: NSTextView {
  weak var tab: QueryPane?
  override func menu(for event: NSEvent) -> NSMenu? {
    guard let tab, !tab.detailBox.isHidden,
      ["ui.history", "ui.messages"].contains(tab.mode) || (tab.mode.isEmpty && tab.textMode)
    else { return super.menu(for: event) }
    tab.workspace?.owner?.selectFocus(self)
    window?.makeFirstResponder(self)
    return tab.textOutputMenu()
  }
}

extension QueryPane {
  func textOutputMenu() -> NSMenu {
    let menu = NSMenu()
    let section = mode
    let request = requestNumber
    let source = job
    let selection = detail.selectedRange()
    let available = !detail.string.isEmpty && (mode != "ui.history" || !history.isEmpty)
    menu.entry("ui.copy", "doc.on.doc", selection.length > 0) { [weak self] in
      self?.detail.copy(nil)
    }
    menu.entry("output.copyAll", "doc.on.doc.fill", available) { [weak self] in
      if let self { Self.publishText(self.detail.string, to: .general) }
    }
    menu.entry("ui.select_all", "checklist", available) { [weak self] in self?.detail.selectAll(nil)
    }
    menu.divide()
    menu.entry("ui.find", "magnifyingglass", available) { [weak self] in
      self?.findInOutputOrEditor(next: false)
    }
    menu.entry("menu.next", "", available) { [weak self] in self?.findInOutputOrEditor(next: true) }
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

  func addOutputActions(_ menu: NSMenu, key: String) {
    if key == "ui.history" {
      menu.divide()
      menu.entry("ui.query_history", "clock", !history.isEmpty) { [weak self] in self?.pickHistory()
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
    }
  }

  private func clearHistory() {
    guard let ws = workspace, !history.isEmpty, !savingOutput else { return }
    let request = requestNumber
    let source = job
    let title = L("output.clearConfirm", ["n": String(history.count)])
    guard
      CompactAlert(title, L("output.clearScope"), confirm: L("output.clear"), destructive: true)
        .run(),
      ws.current === self, ws.owner?.active === ws, job == source, requestNumber == request,
      !running, !pendingStart, !pageLoading, !savingOutput
    else { return }
    history.removeAll()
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
