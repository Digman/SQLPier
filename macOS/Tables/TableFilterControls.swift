import AppKit

/// Only submitting a search, applying the popover or picking a menu item reads the server.
final class TableFilterControls: NSObject, NSPopoverDelegate {
  private weak var bar: TableBrowseBar?
  private var columns = [String]()
  private(set) var popover: NSPopover?
  let search = NSSearchField()
  lazy var button = Button("", "line.3.horizontal.decrease.circle", tip: L("tableFilter.where")) {
    [weak self] in self?.openEditor()
  }
  lazy var matches = Button("", "xmark", tip: L("grid.clearAll")) {
    [weak self] in self?.clear()
  }

  init(_ bar: TableBrowseBar) {
    self.bar = bar
    super.init()
    search.placeholderString = L("tableFilter.title")
    search.toolTip = L("tableFilter.help")
    search.setAccessibilityLabel(L("tableFilter.title"))
    search.setAccessibilityHelp(search.toolTip)
    search.sendsWholeSearchString = true
    search.sendsSearchStringImmediately = false
    search.cell?.sendsActionOnEndEditing = false
    search.target = self
    search.action = #selector(submitSearch)
    button.iconSize = 15
    matches.iconSize = 11
    matches.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    matches.contentTintColor = Design.accent
    matches.selected = true
  }

  func update(_ request: TablePreviewRequest, page: TablePreview?, sameObject: Bool) {
    if !sameObject { columns.removeAll() }
    if let page { columns = page.columns }
    let filter = request.filter
    search.stringValue = filter.text
    button.selected = !filter.isEmpty
    let rules = filter.rules.map(\.label)
    var detail = rules.isEmpty ? [] : [L(filter.matchAny ? "tableFilter.any" : "tableFilter.all")]
    detail += rules
    if !filter.text.isEmpty {
      detail.insert(
        L("tableFilter.allColumns") + " · " + ColumnFilter.sample(.text(filter.text)), at: 0)
    }
    button.toolTip = ([L("tableFilter.where")] + detail).joined(separator: "\n")
    button.setAccessibilityHelp(button.toolTip)
    if let page, let count = TableCount.observed(page) {
      let key =
        page.more
        ? "tableFilter.minimum" : count.value == 1 ? "tableFilter.matchOne" : "tableFilter.matches"
      matches.title = L(key, ["n": count.value.formatted()])
    } else {
      matches.title = L("tableFilter.active")
    }
    matches.toolTip = ([L("grid.clearAll")] + detail).joined(separator: "\n")
    matches.setAccessibilityLabel(matches.title + " · " + L("grid.clearAll"))
    matches.needsDisplay = true
  }

  func setAvailable(_ available: Bool) {
    button.isEnabled = !columns.isEmpty && available
    search.isEnabled = button.isEnabled
    matches.isEnabled = available
  }

  private var current: TablePreviewRequest? { bar?.interactiveRequest }

  private func apply(_ next: TableFilter) {
    guard let request = current, let bar, let tab = bar.tab else { return }
    dismiss()
    tab.workspace?.owner?.selectFocus(bar)
    if request.filter == next && tab.previewActive {
      search.stringValue = next.text
      return
    }
    tab.showSection("classic.table_data", refresh: true, tableFilter: next)
  }

  func clear() { apply(.none) }

  @objc private func submitSearch() {
    guard let current, search.isEnabled else { return }
    if let input = search.currentEditor() as? NSTextView, input.hasMarkedText() { return }
    submit(search.stringValue, current.filter.rules, current)
  }

  private func submit(_ text: String, _ rules: [TableFilter.Rule], _ request: TablePreviewRequest) {
    do {
      try apply(
        TableFilter.make(
          text: text, rules: rules, matchAny: request.filter.matchAny,
          columns: columns, lite: request.shape.lite))
    } catch {
      openEditor(error.localizedDescription)
    }
  }

  func makeEditor() -> TableFilterEditor? {
    guard let current, let tab = bar?.tab, button.isEnabled else { return nil }
    let generation = tab.requestNumber
    return TableFilterEditor(
      columns: columns, filter: current.filter, text: search.stringValue,
      lite: current.shape.lite
    ) { [weak self] filter in
      guard let self, self.bar?.tab?.requestNumber == generation,
        self.current == current
      else { return }
      self.dismiss()
      if let filter { self.apply(filter) }
    }
  }

  func openEditor(_ issue: String? = nil) {
    if popover?.isShown == true {
      dismiss()
      return
    }
    guard let editor = makeEditor() else { return }
    let panel = NSPopover()
    panel.behavior = .transient
    panel.delegate = self
    panel.contentViewController = editor
    popover = panel
    panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    if let issue { editor.showError(issue) }
  }

  func dismiss() {
    popover?.close()
    popover = nil
  }

  func popoverDidClose(_ notification: Notification) {
    if let closing = notification.object as? NSPopover, popover === closing { popover = nil }
  }

  func addCommands(to menu: NSMenu, column: Int? = nil, value: FieldValue? = nil) {
    guard let request = current else { return }
    if let column, columns.indices.contains(column), let value {
      let name = columns[column]
      let options = menu.group("tableFilter.byValue")
      let summary = String(name.prefix(48)) + "  ·  " + ColumnFilter.sample(value)
      let label = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
      label.toolTip = L("tableFilter.replace")
      options.addItem(label)
      options.divide()
      for test in RowCondition.allCases
      where test.available(value) && (!test.usesValue || !value.binary) {
        if test == .prefix || test == .isNull { options.divide() }
        options.entry(test.rawValue) { [weak self] in
          guard let self, self.current == request else { return }
          var rules = request.filter.rules.filter { !SQL.sameName($0.column, name) }
          rules.append(.init(name, test, value.raw))
          self.submit(request.filter.text, rules, request)
        }
      }
    }
    menu.entry("tableFilter.where", "line.3.horizontal.decrease.circle", button.isEnabled) {
      [weak self] in self?.openEditor()
    }
    if !request.filter.isEmpty {
      menu.entry("grid.clearAll", "xmark.circle") { [weak self] in self?.clear() }
    }
  }
}
