import AppKit

extension QueryPane {
  func findInOutputOrEditor(next: Bool) {
    let responder = window?.firstResponder
    if previewActive, let responder,
      responder === preview.table || responder === previewFind.search.currentEditor()
        || responder === tableBar.filtering.search.currentEditor()
    {
      findInPreview(next: next)
    } else if let infoPane, infoPane.current, let sql = infoPane.visibleSQL, responder === sql {
      let action = NSMenuItem()
      action.tag = (next ? NSTextFinder.Action.nextMatch : .showFindInterface).rawValue
      sql.performTextFinderAction(action)
    } else if let profilerPane, !profilerPane.isHidden, responder === profilerPane.responder,
      responder is NSTextView
    {
      profilerPane.find(next: next)
    } else if responder === detail, !detailBox.isHidden {
      let action = NSMenuItem()
      action.tag = (next ? NSTextFinder.Action.nextMatch : .showFindInterface).rawValue
      detail.performTextFinderAction(action)
    } else {
      editor.findAction(next ? .nextMatch : .showFindInterface)
    }
  }

  func findInPreview(next: Bool = false) {
    guard previewActive, gridEditing.canLeave() else { return }
    if previewFind.isHidden {
      previewFind.isHidden = false
      layoutRegions()
      previewFind.update()
    } else if next && !previewFind.search.stringValue.isEmpty {
      previewFind.step(1)
      return
    }
    window?.makeFirstResponder(previewFind.search)
    previewFind.search.currentEditor()?.selectAll(nil)
  }
}

/// Find in the already-loaded preview. Keep the query result and
/// preview selections independent. Revisit the first matching row after the last.
final class PreviewFind: NSView, NSSearchFieldDelegate {
  weak var tab: QueryPane?
  let search = NSSearchField()
  let count = label("", 11)
  private var hits = [Int]()
  private var position = 0
  override var isHidden: Bool {
    didSet { if isHidden { tab?.preview.table.layoutState.endFind() } }
  }
  private lazy var back = Button("", "chevron.up", tip: L("grid.previousMatch")) { [weak self] in
    self?.step(-1)
  }
  private lazy var next = Button("", "chevron.down", tip: L("menu.next")) { [weak self] in
    self?.step(1)
  }
  private lazy var done = Button("", "xmark", tip: L("ui.close")) { [weak self] in self?.dismiss() }

  init(_ owner: QueryPane) {
    tab = owner
    super.init(frame: .zero)
    isHidden = true
    search.delegate = self
    search.placeholderString = L("grid.findPreview")
    search.setAccessibilityLabel(L("grid.findPreview"))
    count.textColor = Design.muted
    count.alignment = .center
    back.localHint(Chord("\u{f700}", []), Chord("\r", .shift), title: L("grid.previousMatch"))
    Shortcuts.shared.hints.watch(next, title: L("menu.next"), ids: ["menu.next"],
      local: [Chord("\u{f701}", []), Chord("\r", [])])
    done.localHint(Chord("\u{1b}", []), title: L("ui.close"))
    add(search, count, back, next, done)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    let right = max(0, bounds.width - 8)
    done.box(right - 24, 4, 24, 24)
    next.box(right - 50, 4, 24, 24)
    back.box(right - 75, 4, 24, 24)
    count.box(right - 146, 6, 70, 19)
    let width = max(0, min(300, right - 158))
    search.box(right - 148 - width, 4, width, 24)
  }
  func update() {
    guard let tab else { return }
    let preview = tab.preview
    needsLayout = true
    let query = search.stringValue
    if query.isEmpty && !isHidden {
      let table = tab.mode == "classic.table_data"
      let deferred = table && tab.tableSnapshot?.cache != nil
      let title = L(deferred ? "large.filter" : table ? "browse.findPage" : "grid.findPreview")
      search.toolTip = deferred ? L("grid.searchDeferred") : nil
      search.placeholderString = title
      search.setAccessibilityLabel(title)
    }
    hits =
      query.isEmpty
      ? []
      : preview.rows.indices.filter { index in
        preview.rows[index].contains { !($0 is DeferredCell) && cellText($0).localizedCaseInsensitiveContains(query) }
      }
    position = 0
    displayCurrent()
  }
  func step(_ change: Int) {
    guard !hits.isEmpty, tab?.gridEditing.pending != true else { return }
    position = (position + hits.count + change) % hits.count
    displayCurrent()
  }
  private func displayCurrent() {
    back.isEnabled = hits.count > 1
    next.isEnabled = hits.count > 1
    guard let tab, tab.previewActive, hits.indices.contains(position) else {
      self.tab?.preview.table.layoutState.endFind()
      count.stringValue = search.stringValue.isEmpty ? "" : "0"
      if !search.stringValue.isEmpty { self.tab?.preview.table.deselectAll(nil) }
      return
    }
    let row = hits[position]
    guard tab.preview.rows.indices.contains(row) else { return }
    count.stringValue = "\(position + 1) / \(hits.count)"
    let table = tab.preview.table
    table.selectRowIndexes([row], byExtendingSelection: false)
    table.scrollRowToVisible(row)
    if tab.mode == "classic.info" { tab.infoPane?.reveal(.fields) }
    if let column = tab.preview.rows[row].firstIndex(where: {
      !($0 is DeferredCell) && cellText($0).localizedCaseInsensitiveContains(search.stringValue)
    }) {
      let visual = table.visualIndex(column)
      guard table.tableColumns.indices.contains(visual) else { return }
      table.layoutState.revealForFind(table.tableColumns[visual])
      table.fieldColumn = visual
      table.scrollColumnToVisible(visual)
    }
  }
  func controlTextDidChange(_ obj: Notification) {
    if (search.currentEditor() as? NSTextView)?.hasMarkedText() != true { update() }
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy action: Selector) -> Bool {
    guard !textView.hasMarkedText() else { return false }
    switch action {
    case #selector(NSResponder.moveDown(_:)): step(1)
    case #selector(NSResponder.insertNewline(_:)):
      step(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1)
    case #selector(NSResponder.moveUp(_:)): step(-1)
    case #selector(NSResponder.cancelOperation(_:)): dismiss()
    default: return false
    }
    return true
  }
  private func dismiss() {
    isHidden = true
    tab?.layoutRegions()
    if let table = tab?.preview.table { window?.makeFirstResponder(table) }
  }
}
