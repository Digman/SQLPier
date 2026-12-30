import AppKit

private final class SnippetCell: NSTableCellView {
  let title = label("", InterfaceType.body, .medium), detail = label("", InterfaceType.caption)
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    title.textColor = Design.text
    detail.textColor = Design.muted
    add(title, detail)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    title.box(13, 21, bounds.width - 24, 17)
    detail.box(13, 4, bounds.width - 24, 16)
  }
}

final class SQLSnippetController: NSViewController, NSTableViewDataSource, NSTableViewDelegate,
  NSSearchFieldDelegate, NSTextViewDelegate
{
  private enum Row {
    case heading(String)
    case snippet(SQLSnippet)
    var item: SQLSnippet? {
      if case .snippet(let value) = self { return value }
      return nil
    }
  }

  private let words: SQLVocabulary
  private let undo = UndoManager()
  private var original = SQLSnippet.custom
  private var rows = [Row]()
  private var selected: SQLSnippet?
  private enum Pending { case add, delete }
  private var pending: Pending?
  private var refreshing = false
  private(set) var insertion: SQLSnippet?
  let minimumSize = NSSize(width: 760, height: 438)
  let search = NSSearchField(), list = NSTableView()
  let group = popup([L("snippet.allGroups")] + SQLSnippet.Group.allCases.map(\.title))
  let name = field("", L("snippet.optionalName")), trigger = field("", "my_query")
  let scope = popup(SQLSnippet.Scope.allCases.map(\.title))
  let code = NSTextView()
  let message = label(""), empty = label(L("snippet.empty"), InterfaceType.body, .medium)
  private let nameLabel = label(L("ui.name")), triggerLabel = label(L("editor.trigger"))
  private let scopeLabel = label(L("snippet.scope")), hint = label(L("editor.syntax"), InterfaceType.caption)
  private let root = Panel(.windowBackgroundColor), detail = Panel(.windowBackgroundColor)
  private let divider = Panel(Design.rule), rule = Panel(Design.rule)
  private lazy var tableScroll = scrollPane(list, horizontal: false)
  private lazy var codeScroll = scrollPane(code, horizontal: false)
  lazy var create = NSButton(title: L("editor.newTemplate"), target: self, action: #selector(begin(_:)))
  lazy var duplicate = NSButton(title: L("snippet.duplicate"), target: self, action: #selector(begin(_:)))
  lazy var remove = NSButton(title: L("snippet.delete"), target: self, action: #selector(markDeleted))
  lazy var cancel = NSButton(title: L("ui.close"), target: self, action: #selector(cancelEdit))
  lazy var primary = NSButton(title: L("snippet.insert"), target: self, action: #selector(apply))

  init(words: SQLVocabulary) {
    self.words = words
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func loadView() {
    root.frame.size = NSSize(width: 840, height: 498)
    view = root
    search.placeholderString = L("snippet.find")
    search.setAccessibilityLabel(L("snippet.find"))
    search.delegate = self
    search.sendsSearchStringImmediately = true
    group.target = self
    group.action = #selector(filter)
    group.setAccessibilityLabel(L("snippet.allGroups"))
    list.headerView = nil
    list.style = .plain
    list.backgroundColor = Design.canvas
    list.intercellSpacing = .zero
    list.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    list.addTableColumn(NSTableColumn(identifier: .init("snippet")))
    list.delegate = self
    list.dataSource = self
    list.setAccessibilityLabel(L("editor.templates"))
    for (input, caption) in [(name, nameLabel), (trigger, triggerLabel)] {
      input.setAccessibilityLabel(caption.stringValue)
      input.delegate = self
    }
    scope.setAccessibilityLabel(scopeLabel.stringValue)
    scope.target = self
    scope.action = #selector(update)
    code.configureLiteralInput()
    code.font = TextRole.sql.font
    code.allowsUndo = true
    code.textContainerInset = NSSize(width: 8, height: 8)
    code.isVerticallyResizable = true
    code.autoresizingMask = [.width]
    code.textContainer?.widthTracksTextView = true
    code.delegate = self
    // AppKit can undo typing without sending textDidChange to the text view delegate.
    for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
      NotificationCenter.default.addObserver(self, selector: #selector(update), name: name, object: undo)
    }
    code.setAccessibilityLabel("SQL")
    codeScroll.borderType = .lineBorder
    hint.textColor = Design.muted
    empty.alignment = .center
    empty.textColor = Design.muted
    cancel.useLocalKey("\u{1b}")
    detail.add(nameLabel, name, triggerLabel, trigger, scopeLabel, scope, codeScroll, hint)
    root.add(search, group, tableScroll, divider, detail, empty, message, rule,
      create, duplicate, remove, cancel, primary)
    root.onResize = { [weak self] in self?.layoutSheet() }
    layoutSheet()
    reload()
  }

  private func layoutSheet() {
    let w = root.bounds.width, h = root.bounds.height
    let left = min(335, (w * 0.32).rounded())
    search.box(12, h - 40, left - 24, 26)
    group.box(10, h - 74, left - 20, 28)
    tableScroll.box(0, 52, left, h - 137)
    list.tableColumns.first?.width = tableScroll.contentSize.width
    divider.box(left, 52, 1, h - 52)
    let right = w - left - 1, content = right - 32
    detail.box(left + 1, 52, right, h - 52)
    empty.box(left + 16, h / 2, content, 22)
    let top = detail.bounds.height
    let keyWidth = min(220, (content * 0.39).rounded())
    nameLabel.box(16, top - 32, content - keyWidth - 12, 18)
    triggerLabel.box(right - 16 - keyWidth, top - 32, keyWidth, 18)
    name.box(16, top - 62, content - keyWidth - 12, 26)
    trigger.box(right - 16 - keyWidth, top - 62, keyWidth, 26)
    scopeLabel.box(16, top - 94, 84, 18)
    scope.box(102, top - 100, 172, 28)
    codeScroll.box(16, 64, content, top - 174)
    code.frame.size = NSSize(width: codeScroll.contentSize.width,
      height: max(codeScroll.contentSize.height, code.frame.height))
    hint.box(16, 38, content, 18)
    message.box(left + 17, 63, content, 19)
    rule.box(0, 51, w, 1)
    let actions = DialogActions(width: w, centerY: 25)
    actions.leading([(create, 114), (duplicate, 106), (remove, 110)])
    actions.trailing([(cancel, 100), (primary, 112)])
  }

  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
  func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { rows[row].item == nil }
  func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { rows[row].item == nil ? 26 : 43 }
  func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
    rows[row].item != nil && !dirty
  }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    rows[row].item == nil ? nil : LibraryRow()
  }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    switch rows[row] {
    case .heading(let title):
      let header = NSView(frame: NSRect(x: 0, y: 0, width: tableView.bounds.width, height: 26))
      let caption = label(title, InterfaceType.caption, .semibold)
      caption.box(13, 4, header.bounds.width - 24, 18)
      caption.autoresizingMask = [.width]
      header.addSubview(caption)
      return header
    case .snippet(let item):
      let cell = SnippetCell(frame: .zero)
      cell.title.stringValue = item.title
      cell.detail.stringValue = item.trigger + "  ·  " + item.engine.title
      cell.toolTip = item.label
      cell.setAccessibilityLabel(item.label)
      return cell
    }
  }

  private var draft: SQLSnippet {
    let title = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let engine = SQLSnippet.Scope.allCases[scope.indexOfSelectedItem]
    return SQLSnippet(trigger: trigger.stringValue, body: code.string,
      name: title.isEmpty ? nil : title, scope: engine == .all ? nil : engine)
  }
  private var dirty: Bool {
    pending != nil || (selected?.group == .mine && draft != selected)
  }
  private var insertableSelection: SQLSnippet? {
    guard let selected, SQLSnippet.available(in: words, personal: original).contains(selected) else { return nil }
    return selected
  }

  private func reload(prefer item: SQLSnippet? = nil) {
    refreshing = true
    rows.removeAll(keepingCapacity: true)
    let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let groups = Dictionary(grouping: original + SQLSnippet.builtIn, by: \.group)
    let filter = group.indexOfSelectedItem
    for (i, category) in SQLSnippet.Group.allCases.enumerated() where filter == 0 || filter == i + 1 {
      guard let items = groups[category] else { continue }
      let title = category.title
      let matches = query.isEmpty || title.localizedCaseInsensitiveContains(query) ? items : items.filter {
        $0.label.localizedCaseInsensitiveContains(query) || $0.body.localizedCaseInsensitiveContains(query)
      }
      guard !matches.isEmpty else { continue }
      rows.append(.heading(title + "  ·  " + String(matches.count)))
      rows.append(contentsOf: matches.map(Row.snippet))
    }
    list.reloadData()
    let index = rows.firstIndex { $0.item != nil && $0.item == item } ?? rows.firstIndex { $0.item != nil }
    if let index {
      list.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
      list.scrollRowToVisible(index)
    } else { list.deselectAll(nil) }
    refreshing = false
    selectRow()
  }

  @objc private func filter() {
    guard !dirty else { return }
    reload(prefer: selected)
  }
  func tableViewSelectionDidChange(_ notification: Notification) {
    if !refreshing && !dirty { selectRow() }
  }
  private func selectRow() {
    selected = rows.indices.contains(list.selectedRow) ? rows[list.selectedRow].item : nil
    show(selected)
  }
  private func show(_ value: SQLSnippet?) {
    detail.isHidden = value == nil
    empty.isHidden = value != nil
    name.stringValue = value?.name ?? ""
    trigger.stringValue = value?.trigger ?? ""
    scope.selectItem(at: SQLSnippet.Scope.allCases.firstIndex(of: value?.engine ?? .all)!)
    code.string = value?.body ?? ""
    undo.removeAllActions()
    code.setSelectedRange(NSRange(location: 0, length: 0))
    code.scrollToBeginningOfDocument(nil)
    update()
  }

  func undoManager(for view: NSTextView) -> UndoManager? { undo }
  func textDidChange(_ notification: Notification) { update() }
  func controlTextDidChange(_ obj: Notification) {
    if obj.object as? NSSearchField === search {
      if (search.currentEditor() as? NSTextView)?.hasMarkedText() != true { filter() }
    } else { update() }
  }
  @objc private func update() {
    let changed = dirty, personal = selected?.group == .mine
    let writable = pending == .add || (personal && pending != .delete)
    code.isEditable = writable
    code.isSelectable = true
    for field in [name, trigger] {
      field.isEditable = writable
      field.isSelectable = true
    }
    scope.isEnabled = writable
    search.isEnabled = !changed
    group.isEnabled = !changed
    list.isEnabled = !changed
    create.isEnabled = !changed && original.count < SQLSnippet.limit
    duplicate.isEnabled = create.isEnabled && selected != nil
    remove.isEnabled = !changed && personal
    cancel.title = L(changed ? "ui.cancel" : "ui.close")
    cancel.refreshLocalHint()
    primary.title = L(changed ? "ui.save" : "snippet.insert")
    primary.useLocalKey(changed ? "s" : "\r", .command)
    primary.isEnabled = changed || insertableSelection != nil
    message.textColor = pending == .delete ? .systemRed : Design.muted
    if pending == .delete { message.stringValue = L("snippet.removing") }
    else if pending == .add { message.stringValue = L("snippet.adding") }
    else if changed { message.stringValue = L("snippet.editing") }
    else if original.count >= SQLSnippet.limit { message.stringValue = L("snippet.limit") }
    else if selected == nil { message.stringValue = "" }
    else if !primary.isEnabled { message.stringValue = L("snippet.unavailable") }
    else { message.stringValue = L(personal ? "snippet.personal" : "snippet.readOnly") }
    message.toolTip = message.stringValue
  }

  @objc private func begin(_ sender: NSButton) {
    guard sender.isEnabled else { return }
    let snippet = sender === duplicate ? selected?.duplicate(in: original) : SQLSnippet(trigger: "", body: "")
    guard let snippet else { return }
    pending = .add
    list.deselectAll(nil)
    show(snippet)
    view.window?.makeFirstResponder(trigger)
    trigger.selectText(nil)
  }
  @objc private func markDeleted() {
    guard remove.isEnabled else { return }
    pending = .delete
    update()
    view.window?.makeFirstResponder(cancel)
  }
  @objc private func cancelEdit() {
    if dirty { finishEdit(prefer: selected) } else { closeSheet() }
  }
  private func finishEdit(prefer item: SQLSnippet?) {
    pending = nil
    reload(prefer: item)
    view.window?.makeFirstResponder(list)
  }

  @objc private func apply() {
    guard primary.isEnabled else { return }
    if !dirty {
      guard original == SQLSnippet.custom else { return problem("editor.changed") }
      guard let item = insertableSelection else { return }
      insertion = item
      closeSheet()
      return
    }
    var next = original
    let item = draft
    if pending == .add {
      next.append(item)
    } else if let selected, let index = next.firstIndex(of: selected) {
      if pending == .delete { next.remove(at: index) } else { next[index] = item }
    } else { return }
    if let error = SQLSnippet.save(next, replacing: original) { return problem(error) }
    original = next
    if pending != .delete {
      group.selectItem(at: 0)
      search.stringValue = ""
    }
    finishEdit(prefer: pending == .delete ? nil : item)
  }
  private func problem(_ key: String) {
    message.stringValue = L(key)
    message.toolTip = message.stringValue
    message.textColor = .systemRed
  }
  private func closeSheet() {
    if let sheet = view.window { sheet.sheetParent?.endSheet(sheet) }
  }
}
