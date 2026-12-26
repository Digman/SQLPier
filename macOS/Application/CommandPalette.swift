import AppKit

/// Rebuild dynamic editor actions against the key window only when its menu opens.
final class AssistCommands: NSObject, NSMenuDelegate {
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    guard let owner = (NSApp.delegate as? App)?.current, owner.permits("editor.assist") else { return }
    owner.tab?.editor.assistMenu(menu)
  }
}

final class CommandPalette: NSObject, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
  enum Target {
    case command(String)
    case page(Workspace, WorkPage)
  }
  struct Match {
    let target: Target
    let category: String, title: String, detail: String
    let enabled: Bool
    let rank: Int
  }

  let search = NSSearchField(), list = NSTableView()
  let scope = NSSegmentedControl(labels: [L("command.all"), L("command.commands"), L("command.tabs")],
    trackingMode: .selectOne, target: nil, action: nil)
  private let empty = label(L("command.none")), hint = label("", InterfaceType.body)
  private(set) var options: [Match] = []
  private var disabled = [String: String]()
  private var pages = [(Workspace, WorkPage)]()
  private let commands = Shortcuts.shared
  private weak var dialog: FormDialog?

  func present(in owner: MainWindow) {
    guard let window = owner.window, let ws = owner.active, let page = ws.selectedPage,
      window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
    let focus = window.firstResponder
    let selection = MarkdownSelection(page.tab)
    let chooser = makeDialog(in: owner)
    guard chooser.run(), options.indices.contains(list.selectedRow),
      owner.active === ws, ws.selectedPage === page, window.isVisible, window.attachedSheet == nil
    else { return }
    let chosen = options[list.selectedRow]
    window.makeKey()
    if let focus, !window.makeFirstResponder(focus) { return }
    guard chosen.enabled, (NSApp.delegate as? App)?.current === owner,
      owner.active === ws, ws.selectedPage === page else { return }
    switch chosen.target {
    case .command(let id):
      guard commands.isAvailable(id) else { return }
      if (id == "grid.copyMarkdown" || id == "grid.markdownReport"), selection != MarkdownSelection(page.tab) {
        notice(L("report.changed"))
        return
      }
      commands.rememberCommand(id)
      commands.invoke(id)
    case .page(let workspace, let target):
      guard owner.workspaces.contains(where: { $0 === workspace }),
        workspace.workPages.contains(where: { $0 === target }) else { return }
      if owner.active !== workspace && owner.peer !== workspace { owner.activate(workspace) }
      workspace.display(target)
    }
  }

  func makeDialog(in owner: MainWindow) -> FormDialog {
    // 模态面板会改变焦点；按打开前的状态展示，执行前再校验。
    for id in commands.ids where !commands.isAvailable(id) { disabled[id] = owner.commandHint(id) }
    pages = owner.workspaces.flatMap { ws in ws.workPages.map { (ws, $0) } }
    let body = Panel(Design.canvas)
    body.box(0, 0, 608, 398)
    search.placeholderString = L("command.filter")
    search.setAccessibilityLabel(search.placeholderString)
    search.delegate = self
    search.sendsSearchStringImmediately = true
    search.box(0, 370, 608, 27)
    scope.selectedSegment = 0
    scope.target = self
    scope.action = #selector(refresh)
    scope.setAccessibilityLabel(L("keys.filter"))
    scope.segmentDistribution = .fillEqually
    let settings = NSButton(title: L("menu.keys"), target: self, action: #selector(showKeys))
    settings.bezelStyle = .rounded
    let width = ceil(settings.intrinsicContentSize.width) + DialogActions.gap
    settings.box(search.frame.maxX - width, 332, width, 32)
    scope.box(0, settings.frame.midY - 14, settings.frame.minX - DialogActions.gap, 28)
    let column = NSTableColumn(identifier: .init("command"))
    column.width = 586
    column.resizingMask = .autoresizingMask
    list.addTableColumn(column)
    list.style = .plain
    list.intercellSpacing = .zero
    list.rowHeight = 36
    list.headerView = nil
    list.backgroundColor = Design.canvas
    list.delegate = self
    list.dataSource = self
    list.target = self
    list.doubleAction = #selector(choose)
    list.setAccessibilityLabel(L("command.heading"))
    let scroller = NSScrollView()
    scroller.hasVerticalScroller = true
    scroller.box(0, 30, 608, 296)
    scroller.documentView = list
    empty.textColor = Design.muted
    empty.alignment = .center
    empty.box(0, 164, 608, 20)
    hint.textColor = Design.muted
    hint.lineBreakMode = .byTruncatingTail
    hint.box(4, 0, 600, 22)
    body.add(search, scope, settings, scroller, empty, hint)
    let chooser = FormDialog(L("command.heading"), "", confirm: L("command.perform"),
      content: body, symbol: "command", defaultAction: true)
    dialog = chooser
    chooser.panel.initialFirstResponder = search
    refresh()
    return chooser
  }

  @objc private func showKeys() {
    dialog?.back()
    DispatchQueue.main.async { (NSApp.delegate as? App)?.settings.present(4) }
  }

  @objc func refresh() {
    let query = CommandSearch(search.stringValue)
    var matches = [Match]()
    if scope.selectedSegment != 2 {
      for id in commands.ids where id != "command.palette" {
        guard var rank = query.rank(id, in: commands) else { continue }
        let reason = disabled[id]
        let recent = query.empty ? commands.recentCommands.firstIndex(of: id) : nil
        if query.empty { rank = recent ?? 8 }
        let category = recent != nil ? L("command.recent") : commands.category(id)
        let keys = commands.label(id)
        let detail = (reason ?? commands.title(id)) + (keys == L("keys.none") ? "" : "    " + keys)
        matches.append(Match(target: .command(id), category: category, title: commands.command(id),
          detail: detail, enabled: reason == nil, rank: rank))
      }
    }
    if scope.selectedSegment != 1 {
      for (ws, page) in pages {
        let location = [ws.profile.str("name"), page.tab.dbName].filter { !$0.isEmpty }.joined(separator: " / ")
        guard let rank = query.rank([page.title, location, location + " " + page.title]) else { continue }
        matches.append(Match(target: .page(ws, page), category: L("command.tab"), title: page.title,
          detail: location, enabled: true, rank: query.empty ? 7 : rank))
      }
    }
    options = matches.sorted { $0.enabled == $1.enabled ? $0.rank < $1.rank : $0.enabled }
    list.reloadData()
    empty.isHidden = !options.isEmpty
    if !options.isEmpty { select(0) }
    updateSelection()
  }
  private func updateSelection() {
    guard let dialog else { return }
    let item = options.indices.contains(list.selectedRow) ? options[list.selectedRow] : nil
    dialog.apply.isEnabled = item?.enabled == true
    if case .page = item?.target { dialog.apply.title = L("ui.open") }
    else { dialog.apply.title = L("command.perform") }
    dialog.layoutActions()
    hint.stringValue = item?.detail ?? ""
    hint.toolTip = item?.detail
  }
  func tableViewSelectionDidChange(_ notification: Notification) { updateSelection() }
  private func select(_ index: Int) {
    guard options.indices.contains(index) else { return }
    list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
    list.scrollRowToVisible(index)
  }
  func controlTextDidChange(_ obj: Notification) {
    if (search.currentEditor() as? NSTextView)?.hasMarkedText() != true { refresh() }
  }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if textView.hasMarkedText() { return false }
    switch selector {
    case #selector(NSResponder.moveUp(_:)): select(list.selectedRow - 1)
    case #selector(NSResponder.moveDown(_:)): select(list.selectedRow + 1)
    case #selector(NSResponder.insertNewline(_:)): choose()
    case #selector(NSResponder.cancelOperation(_:)): dialog?.back()
    default: return false
    }
    return true
  }
  @objc private func choose() {
    if options.indices.contains(list.selectedRow), options[list.selectedRow].enabled { dialog?.accept() }
  }
  func numberOfRows(in tableView: NSTableView) -> Int { options.count }
  func tableView(_ table: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    CellRow.reuse(in: table, owner: self)
  }
  func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard options.indices.contains(row) else { return nil }
    let item = options[row], width = column?.width ?? 586
    let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: table.rowHeight))
    let category = label(item.category, InterfaceType.caption), title = label(item.title, 13, .medium)
    let trailing = label("", InterfaceType.body)
    let amount: CGFloat
    switch item.target {
    case .command(let id):
      trailing.stringValue = item.enabled ? commands.primary(id) : L("command.disabled")
      amount = 110
    case .page:
      trailing.stringValue = item.detail
      amount = 220
    }
    category.textColor = Design.muted
    title.textColor = item.enabled ? Design.text : Design.muted
    trailing.textColor = item.enabled ? Design.accent : Design.muted
    trailing.alignment = .right
    for field in [category, title, trailing] { field.lineBreakMode = .byTruncatingTail }
    view.toolTip = item.detail
    title.setAccessibilityHelp(item.detail)
    category.box(8, 9, 106, 17)
    title.box(118, 8, width - amount - 134, 20)
    trailing.box(width - amount - 8, 9, amount, 18)
    view.add(category, title, trailing)
    return view
  }
}
