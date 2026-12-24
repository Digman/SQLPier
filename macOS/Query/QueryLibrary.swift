import AppKit

struct SavedQuery: Equatable {
  let title: String
  let sql: String

  func contains(_ search: String) -> Bool {
    search.isEmpty || title.localizedCaseInsensitiveContains(search)
      || sql.localizedCaseInsensitiveContains(search)
  }

  static func == (a: Self, b: Self) -> Bool {
    a.title == b.title && a.sql.utf8.elementsEqual(b.sql.utf8)
  }
}

/// Preserve the existing favorites dictionary. Query history is never persisted.
final class FavoriteStore {
  static let shared = FavoriteStore(previewFolder == nil ? Preferences.storage : nil)
  private let defaults: UserDefaults?
  private var memory = [String: String]()
  init(_ defaults: UserDefaults?) { self.defaults = defaults }

  private var entries: [String: String] {
    get { defaults?.dictionary(forKey: "favorites") as? [String: String] ?? memory }
    set {
      if let defaults { defaults.set(newValue, forKey: "favorites") } else { memory = newValue }
    }
  }

  var all: [SavedQuery] {
    entries.map { SavedQuery(title: $0.key, sql: $0.value) }.sorted {
      $0.title.localizedStandardCompare($1.title) == .orderedAscending
    }
  }

  func change(_ old: SavedQuery?, to new: SavedQuery?) throws {
    var values = entries
    if let old {
      guard let current = values[old.title], current.utf8.elementsEqual(old.sql.utf8)
      else { throw PierError(L("library.changed")) }
      values[old.title] = nil
    }
    if let new {
      let title = new.title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !title.isEmpty, !new.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw PierError(L("library.invalid")) }
      guard values[title] == nil else { throw PierError(L("library.exists")) }
      values[title] = new.sql
    }
    entries = values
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
      try FavoriteStore.shared.change(previous, to: SavedQuery(title: title, sql: body))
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
  init() {
    super.init(frame: .zero)
    add(mark, name, hint)
    hint.textColor = Design.muted
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    mark.box(9, 23, 14, 14)
    name.box(30, 21, bounds.width - 38, 18)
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
  let section = NSSegmentedControl(
    labels: [L("library.favorites"), L("library.history")],
    trackingMode: .selectOne, target: nil, action: nil)
  let list = NSTableView()
  let sql = Editor()
  lazy var rows = scrollPane(list, horizontal: false)
  lazy var preview = scrollPane(sql, horizontal: false)
  lazy var add = Button("", "plus.circle", tip: L("library.add")) { [weak self] in
    self?.addCurrent()
  }
  lazy var rename = Button("", "pencil", tip: L("library.rename")) { [weak self] in
    self?.renameFavorite()
  }
  lazy var trash = Button("", "trash", tip: L("library.delete")) { [weak self] in
    self?.removeFavorite()
  }
  lazy var reload = Button("", "arrow.clockwise", tip: L("library.refresh")) { [weak self] in
    self?.refresh()
  }
  lazy var copy = Button("", "doc.on.doc", tip: L("ui.copy")) { [weak self] in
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
    done.keyEquivalent = "\u{1b}"
    (preferInsert ? insertButton : openButton).keyEquivalent = "\r"
    top.add(section, search, add, rename, trash, reload)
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
    top.box(0, height - 48, width, 48)
    section.box(12, 10, 212, 28)
    for (i, b) in [add, rename, trash, reload].enumerated() {
      b.box(width - 145 + CGFloat(i) * 33, 10, 30, 29)
    }
    search.box(238, 11, width - 395, 26)
    rows.box(0, 48, left, height - 96)
    list.tableColumns.first?.width = rows.contentSize.width
    divider.box(left, 48, 1, height - 96)
    let right = width - left - 1
    header.box(left + 1, height - 87, right, 39)
    caption.box(13, 10, right - 196, 19)
    summary.box(right - 182, 11, 142, 16)
    summary.alignment = .right
    copy.box(right - 37, 6, 29, 28)
    preview.box(left + 1, 48, right, height - 135)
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
    all =
      history
      ? tab.history.enumerated().map {
        SavedQuery(title: "\($0.offset+1)  ·  \(tab.caption)", sql: $0.element)
      }
      : FavoriteStore.shared.all
    note.stringValue = L(history ? "library.historyHint" : "ui.stores_sql_text_locally_do_not")
    note.toolTip = note.stringValue
    filter(prefer: preferred)
  }
  func controlTextDidChange(_ obj: Notification) { filter(prefer: selected?.title) }
  func filter(prefer: String? = nil) {
    let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    items = all.filter { $0.contains(query) }
    list.reloadData()
    if items.isEmpty {
      list.deselectAll(nil)
    } else {
      let index = items.firstIndex { $0.title == prefer } ?? 0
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
    view.name.stringValue = item.title
    view.hint.stringValue = String(item.sql.prefix(180)).split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    view.mark.image = NSImage(
      systemSymbolName: history ? "clock" : "star.fill", accessibilityDescription: nil)
    view.mark.contentTintColor = history ? Design.accent : .systemOrange
    view.toolTip = item.title
    return view
  }
  func tableViewSelectionDidChange(_ notification: Notification) { display() }
  private func display() {
    let entry = selected
    let enabled = entry != nil
    for b in [rename, trash] { b.isEnabled = enabled && !history }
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
    caption.stringValue = entry?.title ?? L("library.title")
    caption.toolTip = caption.stringValue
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
    search.stringValue = ""
    refresh(prefer: name)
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
          try FavoriteStore.shared.change(item, to: SavedQuery(title: name, sql: item.sql))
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
  weak var menu: NSMenu?
  private var dynamic = [NSMenuItem]()
  func menuNeedsUpdate(_ menu: NSMenu) { reload() }
  func reload() {
    guard let menu else { return }
    for item in dynamic where item.menu === menu { menu.removeItem(item) }
    dynamic = []
    let contents = FavoriteStore.shared.all
    guard !contents.isEmpty else { return }
    dynamic.append(.separator())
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
      dynamic.append(item)
    }
    for item in dynamic { menu.addItem(item) }
  }
}
