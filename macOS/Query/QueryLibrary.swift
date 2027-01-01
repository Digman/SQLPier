import AppKit

struct SavedQuery: Equatable {
  let title: String
  let sql: String
  let group: String
  let record: QueryRecord?

  init(title: String, sql: String, group: String = "", record: QueryRecord? = nil) {
    self.title = title
    self.sql = sql
    self.group = group
    self.record = record
  }

  func contains(_ search: String) -> Bool {
    search.isEmpty || title.localizedCaseInsensitiveContains(search)
      || sql.localizedCaseInsensitiveContains(search) || group.localizedCaseInsensitiveContains(search)
  }

  static func == (a: Self, b: Self) -> Bool {
    a.title == b.title && a.group == b.group && a.record?.id == b.record?.id
      && a.sql.utf8.elementsEqual(b.sql.utf8)
  }
}

/// Keep named SQL and group membership separate. A group is optional and
/// cannot turn a history result into a saved favorite without a user action.
final class FavoriteStore {
  static let shared = FavoriteStore(previewFolder == nil ? Preferences.storage : nil)
  private let defaults: UserDefaults?
  private var memory = [String: String]()
  private var memoryGroups = [String: String]()
  private var assignments: [String: String] {
    get { defaults?.dictionary(forKey: "favoriteGroups") as? [String: String] ?? memoryGroups }
    set {
      if let defaults { defaults.set(newValue, forKey: "favoriteGroups") }
      else { memoryGroups = newValue }
    }
  }
  init(_ defaults: UserDefaults?) { self.defaults = defaults }

  private var entries: [String: String] {
    get { defaults?.dictionary(forKey: "favorites") as? [String: String] ?? memory }
    set {
      if let defaults { defaults.set(newValue, forKey: "favorites") } else { memory = newValue }
    }
  }

  var all: [SavedQuery] {
    let groups = assignments
    return entries.map { SavedQuery(title: $0.key, sql: $0.value, group: groups[$0.key] ?? "") }.sorted {
      $0.title.localizedStandardCompare($1.title) == .orderedAscending
    }
  }

  func change(_ old: SavedQuery?, to new: SavedQuery?) throws {
    var values = entries
    var groups = assignments
    if let old {
      guard let current = values[old.title], current.utf8.elementsEqual(old.sql.utf8),
        (groups[old.title] ?? "") == old.group
      else { throw PierError(L("library.changed")) }
      values[old.title] = nil
      groups[old.title] = nil
    }
    if let new {
      let title = new.title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty, !new.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw PierError(L("library.invalid")) }
      guard values[title] == nil else { throw PierError(L("library.exists")) }
      let group = new.group.trimmingCharacters(in: .whitespacesAndNewlines)
      guard group.count <= 64 && group.rangeOfCharacter(from: .controlCharacters) == nil
      else { throw PierError(L("library.groupHelp")) }
      groups[title] = group.isEmpty ? nil : group
      values[title] = new.sql
    }
    entries = values
    assignments = groups
  }
}

extension MainWindow {
  func favorites(history: Bool = false, preferInsert: Bool = false) {
    guard let window, let tab, window.attachedSheet == nil else { return }
    let library = QueryLibrary(tab, history: history, preferInsert: preferInsert)
    queryLibrary = library
    window.beginSheet(library.panel) { [weak self] _ in self?.queryLibrary = nil }
    library.panel.makeFirstResponder(library.search)
  }

  @discardableResult func addFavorite(_ sql: String? = nil) -> String? {
    guard let tab else { return nil }
    let range = tab.editor.selectedRange()
    let body =
      sql
      ?? (range.length == 0
        ? tab.editor.string : (tab.editor.string as NSString).substring(with: range))
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      notice(L("library.invalid"))
      return nil
    }
    guard let name = inputValue(L("library.pin"), detail: L("ui.stores_sql_text_locally_do_not"),
      placeholder: L("ui.title"), action: L("ui.save"), symbol: "star", initial: tab.caption)
    else { return nil }
    let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let previous = FavoriteStore.shared.all.first { $0.title == title }
    if previous != nil && !alert(L("ui.replace_favorite"), title, confirm: L("ui.replace")) {
      return nil
    }
    do {
      try FavoriteStore.shared.change(
        previous, to: SavedQuery(title: title, sql: body, group: previous?.group ?? ""))
      return title
    } catch {
      notice(L("ui.save_failed"), error.localizedDescription)
      return nil
    }
  }
}

final class LibraryPanel: NSPanel {
  weak var library: QueryLibrary?
  override func cancelOperation(_ sender: Any?) { library?.close() }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard let library, attachedSheet == nil else { return super.performKeyEquivalent(with: event) }
    switch Chord(event) {
    case Chord("w", .command): library.close()
    case Chord("f", .command): makeFirstResponder(library.search)
    case Chord("r", .command): library.refresh()
    case Chord("\r", .command): library.insert()
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }
}

final class LibraryRow: NSTableRowView {
  override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
  override func drawSelection(in dirtyRect: NSRect) {
    Design.active.setFill()
    bounds.intersection(dirtyRect).fill()
    Design.primary.setFill()
    NSRect(x: 0, y: 0, width: 3, height: bounds.height).intersection(dirtyRect).fill()
  }
}

final class LibraryCell: NSTableCellView {
  let mark = NSImageView()
  let name = label("", 12, .medium)
  let hint = label("", 11)
  let detail = label("", 11)
  init() {
    super.init(frame: .zero)
    add(mark, name, hint, detail)
    detail.textColor = Design.muted
    hint.textColor = Design.muted
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    mark.box(9, bounds.height - 21, 14, 14)
    name.box(30, bounds.height - 23, bounds.width - 38, 18)
    detail.box(30, bounds.height - 40, bounds.width - 38, 16)
    hint.box(30, 4, bounds.width - 38, 16)
  }
  override var backgroundStyle: NSView.BackgroundStyle {
    didSet {
      name.textColor =
        backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : Design.text
      hint.textColor =
        backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : Design.muted
    }
  }
}

final class QueryLibrary: NSObject, NSTableViewDataSource, NSTableViewDelegate,
  NSSearchFieldDelegate
{
  weak var tab: QueryPane?
  let panel = LibraryPanel(
    contentRect: NSRect(x: 0, y: 0, width: 878, height: 484), styleMask: [.titled, .resizable],
    backing: .buffered, defer: false)
  let root = Panel(Design.canvas)
  let top = Panel(Design.surface), bottom = Panel(.windowBackgroundColor),
    divider = Panel(Design.rule)
  let header = Panel(Design.chrome)
  let caption = label("", InterfaceType.panelTitle, .semibold),
    summary = label("", InterfaceType.caption), note = label("", 11),
    empty = label("", 13, .medium)
  let search = NSSearchField()
  private let filters = QueryLibraryFilters(frame: .zero)
  let section = NSSegmentedControl(
    labels: [L("library.favorites"), L("library.history")],
    trackingMode: .selectOne, target: nil, action: nil)
  let list = NSTableView()
  let sql = Editor()
  lazy var rows = scrollPane(list, horizontal: false)
  lazy var preview = scrollPane(sql, horizontal: false)
  lazy var add = Button(icon: "plus.circle", tip: L("library.add")) { [weak self] in
    self?.addCurrent()
  }
  lazy var rename = Button(icon: "pencil", tip: L("library.rename")) { [weak self] in
    self?.renameFavorite()
  }
  lazy var trash = Button(icon: "trash", tip: L("library.delete")) { [weak self] in
    self?.removeFavorite()
  }
  lazy var reload = Button(icon: "arrow.clockwise", tip: L("library.refresh")) { [weak self] in
    self?.refresh()
  }
  lazy var copy = Button(icon: "doc.on.doc", tip: L("ui.copy")) { [weak self] in
    if let body = self?.selected?.sql { clipboard(body) }
  }
  lazy var done = NSButton(title: L("ui.close"), target: self, action: #selector(close))
  lazy var insertButton = NSButton(
    title: L("library.insert"), target: self, action: #selector(insert))
  lazy var openButton = NSButton(title: L("library.open"), target: self, action: #selector(open))
  private(set) var items = [SavedQuery]()
  private var all = [SavedQuery]()
  var history: Bool { section.selectedSegment == 1 }
  var selected: SavedQuery? {
    items.indices.contains(list.selectedRow) ? items[list.selectedRow] : nil
  }

  init(_ tab: QueryPane, history: Bool, preferInsert: Bool) {
    self.tab = tab
    super.init()
    panel.library = self
    panel.contentMinSize = NSSize(width: 744, height: 360)
    panel.isReleasedWhenClosed = false
    panel.title = L("library.title")
    panel.titleVisibility = .hidden
    panel.contentView = root
    top.edges = .minYEdge
    header.edges = .minYEdge
    bottom.edges = .maxYEdge
    section.selectedSegment = history ? 1 : 0
    section.target = self
    section.action = #selector(changeSection)
    search.placeholderString = L("library.find")
    search.delegate = self
    search.setAccessibilityLabel(L("library.find"))
    search.sendsSearchStringImmediately = true
    list.headerView = nil
    list.style = .plain
    list.rowHeight = 44
    list.intercellSpacing = NSSize(width: 0, height: 1)
    list.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    list.backgroundColor = Design.canvas
    list.gridColor = Design.rule
    list.gridStyleMask = .solidHorizontalGridLineMask
    list.addTableColumn(NSTableColumn(identifier: .init("queries")))
    list.delegate = self
    list.dataSource = self
    list.target = self
    list.doubleAction = #selector(openRow)
    list.setAccessibilityLabel(L("library.title"))
    sql.isRichText = false
    sql.isEditable = false
    sql.isSelectable = true
    sql.usesFindBar = true
    sql.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    sql.backgroundColor = Design.canvas
    sql.textColor = Design.text
    sql.textContainerInset = NSSize(width: Preferences.numbers ? 44 : 12, height: 13)
    sql.textContainer?.widthTracksTextView = true
    sql.isHorizontallyResizable = false
    sql.isVerticallyResizable = true
    sql.autoresizingMask = [.width]
    sql.setAccessibilityLabel(L("ui.sql_editor"))
    empty.alignment = .center
    for value in [summary, note, empty] { value.textColor = Design.muted }
    for button in [done, insertButton, openButton] { button.bezelStyle = .rounded }
    done.useLocalKey("\u{1b}")
    done.refreshLocalHint(Chord("w", .command))
    reload.localHint(Chord("r", .command))
    (preferInsert ? insertButton : openButton).useLocalKey("\r")
    insertButton.refreshLocalHint(Chord("\r", .command))
    filters.changed = { [weak self] in self?.filter() }
    filters.moveTo = { [weak self] group in self?.moveFavorite(to: group) }
    top.add(section, search, add, rename, trash, reload, filters)
    NotificationCenter.default.addObserver(
      self, selector: #selector(archiveChanged(_:)), name: QueryArchive.changed, object: nil)
    header.add(caption, summary, copy)
    bottom.add(note, done, insertButton, openButton)
    root.add(rows, divider, preview, empty, top, header, bottom)
    root.onResize = { [weak self] in self?.layout() }
    layout()
    refresh()
  }

  func layout() {
    let width = root.bounds.width
    let height = root.bounds.height
    let left = min(370, max(255, (width * 0.335).rounded()))
    top.box(0, height - 84, width, 84)
    section.box(12, 46, 212, 28)
    filters.box(13, 8, width - 26, 28)
    rename.isHidden = history
    trash.isHidden = history
    let actions = history ? [add, reload] : [add, rename, trash, reload]
    let start = width - 13 - CGFloat(actions.count) * 33
    for (i, b) in actions.enumerated() {
      b.iconBox(start + CGFloat(i) * 33 + 1, 46)
    }
    search.box(238, 47, start - 250, 26)
    rows.box(0, 48, left, height - 132)
    list.tableColumns.first?.width = rows.contentSize.width
    divider.box(left, 48, 1, height - 132)
    let right = width - left - 1
    header.box(left + 1, height - 123, right, 39)
    caption.box(13, 10, right - 196, 19)
    summary.box(right - 182, 11, 142, 16)
    summary.alignment = .right
    copy.iconBox(right - 36, 6)
    preview.box(left + 1, 48, right, height - 171)
    sql.frame.size = NSSize(
      width: preview.contentSize.width, height: max(preview.contentSize.height, sql.frame.height))
    empty.box(left + 13, (height - 32) / 2, right - 26, 20)
    bottom.box(0, 0, width, 48)
    let buttons = [done, insertButton, openButton].map {
      ($0, max(ceil($0.intrinsicContentSize.width) + 8, 86))
    }
    let edge = DialogActions(width: width, centerY: 24).trailing(buttons)
    note.box(13, 15, edge - 13 - DialogActions.gap, 18)
  }

  @objc func changeSection() {
    search.stringValue = ""
    refresh()
  }
  func refresh(prefer: String? = nil) {
    guard let tab else { return close() }
    let preferred = prefer ?? selected?.title
    let archive = QueryArchive.shared
    if history {
      let records = tab.timeline.merged(
        with: archive.records, connection: tab.profile.str("id"), revision: tab.profile.num("revision"))
      all = records.map { SavedQuery(title: $0.title, sql: $0.sql, record: $0) }
      note.stringValue = L(archive.enabled ? "history.savedHint" : "library.historyHint")
      search.placeholderString = L("history.find")
    } else {
      all = FavoriteStore.shared.all
      note.stringValue = L("ui.stores_sql_text_locally_do_not")
      search.placeholderString = L("library.find")
    }
    search.setAccessibilityLabel(search.placeholderString)
    search.localHint(Chord("f", .command), title: search.placeholderString)
    list.rowHeight = history ? 61 : 44
    filters.configure(history: history, queries: all, canIncludeArchive: archive.enabled)
    layout()
    note.toolTip = note.stringValue
    filter(prefer: preferred)
  }
  @objc private func archiveChanged(_ notification: Notification) {
    if history { refresh() }
  }
  func controlTextDidChange(_ obj: Notification) {
    if let text = search.currentEditor() as? NSTextView, text.hasMarkedText() { return }
    filter(prefer: selected?.title)
  }
  func filter(prefer: String? = nil) {
    let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let now = Date()
    let previousID = selected?.record?.id
    let ids = Set(tab?.timeline.entries.map(\.id) ?? [])
    items = all.filter { filters.accepts($0, now: now, tab: ids) && $0.contains(query) }
    list.reloadData()
    if items.isEmpty {
      list.deselectAll(nil)
    } else {
      let index = items.firstIndex { history ? $0.record?.id == previousID : $0.title == prefer } ?? 0
      list.selectRowIndexes([index], byExtendingSelection: false)
      list.scrollRowToVisible(index)
    }
    display()
  }
  func numberOfRows(in tableView: NSTableView) -> Int { items.count }
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    let id = NSUserInterfaceItemIdentifier("LibraryRow")
    let view = tableView.makeView(withIdentifier: id, owner: self) as? LibraryRow ?? LibraryRow()
    view.identifier = id
    return view
  }
  func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
    guard items.indices.contains(row) else { return nil }
    let id = NSUserInterfaceItemIdentifier("Query")
    let view = tableView.makeView(withIdentifier: id, owner: self) as? LibraryCell ?? LibraryCell()
    view.identifier = id
    let item = items[row]
    view.detail.isHidden = item.record == nil
    if let record = item.record {
      view.name.stringValue = record.statusTitle
      let stamp = record.date.formatted(date: .numeric, time: .standard)
      view.detail.stringValue = record.database.isEmpty ? stamp : record.database + " · " + stamp
    } else {
      view.name.stringValue = item.group.isEmpty ? item.title : item.group + "  /  " + item.title
    }
    view.hint.stringValue = String(item.sql.prefix(180)).split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    view.mark.image = NSImage(
      systemSymbolName: history ? "clock" : "star.fill", accessibilityDescription: nil)
    switch item.record?.state {
    case .failed: view.mark.contentTintColor = .systemRed
    case .partial, .unknown: view.mark.contentTintColor = .systemOrange
    default: view.mark.contentTintColor = history ? Design.accent : .systemOrange
    }
    view.toolTip = item.title
    return view
  }
  func tableViewSelectionDidChange(_ notification: Notification) { display() }
  private func display() {
    let entry = selected
    let enabled = entry != nil
    for b in [rename, trash] { b.isEnabled = enabled && !history }
    filters.canMove = enabled && !history
    add.isEnabled = history ? enabled : tab?.editor.string.isEmpty == false
    add.toolTip = L(history ? "library.pin" : "library.add")
    add.setAccessibilityLabel(add.toolTip)
    openButton.isEnabled = enabled
    insertButton.isEnabled = enabled
    copy.isEnabled = enabled
    empty.isHidden = enabled
    empty.stringValue = L(
      !search.stringValue.isEmpty
        ? "library.empty" : (history ? "library.noHistory" : "library.noSaved"))
    preview.isHidden = !enabled
    caption.stringValue = entry?.record?.statusTitle ?? entry?.title ?? L("library.title")
    caption.toolTip = entry?.title
    let body = entry?.sql ?? ""
    if !sql.string.utf8.elementsEqual(body.utf8) {
      sql.string = body
      sql.highlight()
    }
    sql.scrollToBeginningOfDocument(nil)
    summary.stringValue =
      enabled
      ? L(
        "library.lineCount",
        [
          "lines": String(body.utf8.filter { $0 == 10 }.count + 1),
          "bytes": String(body.utf8.count),
        ]) : ""
  }
  private func addCurrent() {
    guard let name = tab?.workspace?.owner?.addFavorite(history ? selected?.sql : nil) else {
      return
    }
    section.selectedSegment = 0
    filters.selectGroup(nil)
    search.stringValue = ""
    refresh(prefer: name)
  }
  private func moveFavorite(to group: String) {
    guard !history, let item = currentItem(), item.group != group else { return }
    do {
      try FavoriteStore.shared.change(
        item, to: SavedQuery(title: item.title, sql: item.sql, group: group))
      filters.selectGroup(group)
      search.stringValue = ""
      refresh(prefer: item.title)
    } catch { notice(L("ui.save_failed"), error.localizedDescription) }
  }
  private func renameFavorite() {
    guard !history, let item = selected else { return }
    let row = list.selectedRow
    list.scrollRowToVisible(row)
    guard let cell = list.view(atColumn: 0, row: row, makeIfNecessary: true) as? LibraryCell else { return }
    InlineName.begin(in: cell, over: cell.name, value: item.title, title: L("library.rename"),
      validate: { value in
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean != item.title && FavoriteStore.shared.all.contains { $0.title == clean }
          ? L("library.exists") : nil
      }) { [weak self] value in
        guard let self, !self.history, self.selected == item else { return }
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != item.title else { return }
        do {
          try FavoriteStore.shared.change(
            item, to: SavedQuery(title: name, sql: item.sql, group: item.group))
          self.search.stringValue = ""
          self.refresh(prefer: name)
        } catch { notice(L("ui.save_failed"), error.localizedDescription) }
      }
  }
  private func removeFavorite() {
    guard !history, let item = selected,
      alert(L("library.confirmRemove", ["name": item.title]), confirm: L("menu.remove"))
    else { return }
    do {
      try FavoriteStore.shared.change(item, to: nil)
      refresh()
    } catch { notice(L("ui.save_failed"), error.localizedDescription) }
  }
  @objc private func openRow() {
    guard items.indices.contains(list.clickedRow) else { return }
    list.selectRowIndexes([list.clickedRow], byExtendingSelection: false)
    open()
  }
  private func currentItem() -> SavedQuery? {
    guard let item = selected else { return nil }
    if history, let record = item.record, let tab {
      guard tab.timeline.entries.contains(where: { $0.id == record.id })
        || (record.belongs(to: tab.profile.str("id"), revision: tab.profile.num("revision"))
          && QueryArchive.shared.records.contains(where: { $0.id == record.id }))
      else { refresh(); return nil }
    }
    guard history || FavoriteStore.shared.all.contains(item) else {
      refresh()
      notice(L("library.changed"))
      return nil
    }
    return item
  }
  @objc func open() {
    guard let item = currentItem(), let tab, let ws = tab.workspace, ws.current === tab else {
      return
    }
    close()
    ws.newTab(sql: item.sql, title: history ? nil : item.title, draft: true)
    ws.window?.makeFirstResponder(ws.current?.editor)
  }
  @objc func insert() {
    guard let item = currentItem(), let tab, tab.workspace?.current === tab else { return }
    let editor = tab.editor
    let range = editor.selectedRange()
    close()
    editor.insertText(item.sql, replacementRange: range)
    editor.window?.makeFirstResponder(editor)
  }
  @objc func close() { panel.sheetParent?.endSheet(panel) }
}

/// Dynamic titles are taken from the store only when the user opens the menu.
/// A stale item must not insert a different query after a rename or edit.
final class FavoriteCommands: NSObject, NSMenuDelegate {
  private var dynamic = [NSMenuItem]()

  func menuNeedsUpdate(_ menu: NSMenu) {
    for item in dynamic where item.menu === menu { menu.removeItem(item) }
    dynamic = []
    let contents = FavoriteStore.shared.all
    guard !contents.isEmpty else { return }
    dynamic.append(.separator())
    var groups = [String: NSMenu]()
    for value in contents {
      let item = CommandItem(value.title) {
        guard let ws = (NSApp.delegate as? App)?.current?.active else { return }
        guard FavoriteStore.shared.all.contains(value) else {
          notice(L("library.changed"))
          return
        }
        ws.newTab(sql: value.sql, title: value.title, draft: true)
      }
      item.image = NSImage(systemSymbolName: "star", accessibilityDescription: nil)
      item.available = { (NSApp.delegate as? App)?.current?.active != nil }
      if value.group.isEmpty {
        dynamic.append(item)
      } else {
        if groups[value.group] == nil {
          let header = NSMenuItem(title: value.group, action: nil, keyEquivalent: "")
          header.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
          let child = NSMenu(title: value.group)
          header.submenu = child
          groups[value.group] = child
          dynamic.append(header)
        }
        groups[value.group]?.addItem(item)
      }
    }
    for item in dynamic { menu.addItem(item) }
  }
}
