import AppKit

final class ProfileList: NSOutlineView {
  weak var manager: Connections?
  override func keyDown(with event: NSEvent) {
    if [36, 76].contains(event.keyCode),
      event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    {
      manager?.activate()
      return
    }
    super.keyDown(with: event)
  }
  override func menu(for event: NSEvent) -> NSMenu? {
    let i = row(at: convert(event.locationInWindow, from: nil))
    if i >= 0 && !selectedRowIndexes.contains(i) {
      guard manager?.canSwitch() == true else { return nil }
      selectRowIndexes([i], byExtendingSelection: false)
    }
    return manager?.context(i >= 0)
  }
}

final class Connections: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate,
  NSSearchFieldDelegate, NSWindowDelegate
{
  enum Choice {
    case open(Object)
    case connected(Object)
    case quick(WorkspaceConnection)
    case forget(Object)
  }
  weak var owner: MainWindow?
  let embedded: Bool
  var hostWindow: NSWindow { root.window ?? panel }
  lazy var panel = NSPanel(
    contentRect: NSRect(x: 0, y: 0, width: 892, height: 536), styleMask: [.titled, .closable],
    backing: .buffered, defer: false)
  let root = Panel(Design.canvas), side = Panel(Design.surface), detail = Panel(Design.canvas)
  let search = NSSearchField(), table = ProfileList(), empty = label(L("ui.empty_search"), 13)
  private var appliedSearch = ""
  var profiles: [Object], shown: [Object]
  var library = FavoriteFolders()
  var savingFolders = false
  var refreshPending = false {
    didSet { if refreshPending { editor?.passwordField.refresh() } }
  }
  lazy var warning = Button("", "exclamationmark.triangle.fill") { [weak self] in self?.explainFileIssue() }
  lazy var transfer: Button = Button("", "arrow.down.doc", tip: L("transfer.manage")) { [weak self] in
    guard let self else { return }
    owner?.showTransferMenu(at: transfer)
  }
  var pendingFolder = "", rebuilding = false
  var roots = [FavoriteNode]()
  lazy var folderButton = Button("", "folder.badge.plus", tip: L("folder.new")) { [weak self] in
    self?.changeFolder()
  }
  lazy var copyButton = Button("", "plus.square.on.square", tip: L("profiles.copy")) {
    [weak self] in
    if let self, let selected = self.selected { self.duplicate(selected) }
  }
  var selection: Choice?, editor: ConnectionEditor?
  var busy: Bool { savingFolders || owner?.transferring == true || editor?.saving == true || editor?.pendingSave == true }
  lazy var open = NSButton(title: L("ui.connect"), target: self, action: #selector(activate))
  lazy var manage = Button("", "ellipsis.circle", tip: L("folder.manage")) { [weak self] in
    self?.more()
  }
  lazy var mysql = Button("MySQL / MariaDB", "plus") { [weak self] in self?.newMySQL() }
  lazy var lite = Button("SQLite", "folder") { [weak self] in self?.newFile() }
  lazy var demo = Button(L("start.openExample"), "play.fill") { [weak self] in
    self?.owner?.openSample()
  }
  init(
    _ profiles: [Object], owner: MainWindow? = nil, selectedID: String? = nil,
    embedded: Bool = false
  ) {
    self.owner = owner
    library = owner?.directory.folders ?? FavoriteFolders()
    self.embedded = embedded
    self.profiles = profiles
    shown = profiles
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(connectionSheetEnded(_:)),
      name: NSWindow.didEndSheetNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(refreshEditorUsage(_:)),
      name: NSWindow.didBecomeKeyNotification, object: nil)
    if !embedded {
      panel.delegate = self
      panel.isReleasedWhenClosed = false
      panel.title = L("ui.connections_files")
      panel.contentView = root
      panel.center()
    }
    side.box(0, 0, 303, 536)
    side.edges = .maxXEdge
    detail.box(303, 0, 589, 536)
    root.add(side, detail)
    let title = label(
      L(embedded ? "start.connections" : "ui.saved_connections"),
      embedded ? InterfaceType.pageTitle : InterfaceType.panelTitle, .semibold)
    title.textColor = Design.text
    let actions = embedded ? [warning, transfer, folderButton, mysql] : [warning, folderButton, copyButton, manage]
    let icon: CGFloat = embedded ? 32 : 30
    let step = icon + DialogActions.iconGap
    let actionWidth = CGFloat(actions.count) * step - DialogActions.iconGap + 10
    let headerPadding = DialogActions.inset + DialogActions.gap + actionWidth
    let fitting = title.frame.size
    let minimumWidth = max(248, ceil(fitting.width) + headerPadding)
    func layoutHeader(width: CGFloat, centerY: CGFloat) {
      title.box(DialogActions.inset, centerY - fitting.height / 2, width - headerPadding, fitting.height)
      for (index, button) in actions.enumerated() {
        button.box(width - actionWidth + CGFloat(index) * step, centerY - icon / 2, icon, icon)
      }
    }
    warning.contentTintColor = .systemOrange
    showFileIssue()
    copyButton.isEnabled = false
    folderButton.setAccessibilityLabel(L("folder.new"))
    copyButton.setAccessibilityLabel(L("profiles.copy"))
    copyButton.useLocalKey("d", .command)
    manage.setAccessibilityLabel(L("profiles.edit"))
    search.placeholderString = L(embedded ? "start.search" : "ui.search_profiles")
    search.setAccessibilityLabel(search.placeholderString)
    search.box(14, 451, 275, 27)
    search.delegate = self
    search.bezelStyle = .roundedBezel
    let col = NSTableColumn(identifier: .init("Profile"))
    col.width = 267
    table.addTableColumn(col)
    table.outlineTableColumn = col
    table.indentationPerLevel = 13
    table.registerForDraggedTypes([Self.favoriteType])
    table.setDraggingSourceOperationMask(.move, forLocal: true)
    table.headerView = nil
    table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
    table.rowHeight = 49
    table.style = .inset
    table.manager = self
    table.intercellSpacing = NSSize(width: 0, height: 3)
    table.setAccessibilityLabel(L("ui.saved_connections"))
    table.backgroundColor = .clear
    table.dataSource = self
    table.delegate = self
    table.target = self
    table.doubleAction = #selector(activate)
    table.allowsEmptySelection = false
    table.allowsMultipleSelection = false
    let list = scrollPane(table, horizontal: false)
    list.box(3, 63, 296, 379)
    list.drawsBackground = false
    list.borderType = .noBorder
    empty.box(10, 250, 278, 36)
    empty.alignment = .center
    empty.textColor = Design.muted
    let line = NSBox()
    line.boxType = .separator
    line.box(0, 59, 303, 1)
    mysql.contentTintColor = Design.accent
    Shortcuts.shared.hints.watch(mysql, title: L("profiles.add"), ids: ["profiles.add"])
    lite.contentTintColor = Design.accent
    side.add(title, warning, folderButton, search, list, empty, line, mysql, lite)
    if embedded {
      let windowTitle = label("SQLPier", 13, .medium)
      windowTitle.textColor = Design.glyph
      windowTitle.alignment = .center
      windowTitle.setAccessibilityElement(false)
      root.addSubview(windowTitle)
      mysql.title = ""
      mysql.setAccessibilityLabel(L("profiles.add"))
      lite.title = L("start.sqlite") + "…"
      lite.setAccessibilityLabel(lite.title)
      lite.toolTip = lite.title
      lite.alignsLeading = true
      demo.alignsLeading = true
      demo.contentTintColor = Design.positive
      demo.isEnabled = profiles.contains { $0.str("id") == "demo" }
      for button in [lite, demo] { button.font = .systemFont(ofSize: 13) }
      side.add(demo, transfer)
      transfer.setAccessibilityLabel(L("transfer.manage"))
      manage.symbol = "ellipsis"
      manage.setAccessibilityLabel(L("folder.manage"))
      copyButton.title = L("ui.copy")
      copyButton.symbol = "square.on.square"
      root.onResize = { [weak self, weak list, weak line, weak windowTitle] in
        guard let self else { return }
        let w = self.root.bounds.width
        let h = self.root.bounds.height
        let width = min(298, max(minimumWidth, round(w * 0.235)))
        windowTitle?.box(floor(w / 2) - 75, h - 27, 150, 20)
        self.side.box(0, 0, width, h)
        self.detail.box(width + floor((w - width - 589) / 2), floor((h - 536) / 2) - 4, 589, 536)
        layoutHeader(width: width, centerY: h - 66)
        self.search.box(12, h - 120, width - 24, 29)
        list?.box(2, 96, width - 5, h - 226)
        self.empty.box(12, floor(h / 2) - 16, width - 24, 32)
        line?.box(13, 92, width - 27, 1)
        self.lite.box(8, 49, width - 17, 36)
        self.demo.box(8, 10, width - 17, 36)
        self.table.sizeLastColumnToFit()
      }
    } else {
      side.add(copyButton, manage)
      layoutHeader(width: side.bounds.width, centerY: 502)
      DialogActions(width: side.bounds.width, centerY: 30).leading([(mysql, 157), (lite, 106)])
    }
    open.useLocalKey("\r")
    open.bezelStyle = .rounded
    refresh(selectedID)
  }
  var selected: Object? {
    currentNode?.profile
  }
  @objc private func refreshEditorUsage(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, window === root.window else { return }
    editor?.refreshUsage()
  }
  func present(_ window: NSWindow, completion: @escaping (Choice?) -> Void) {
    panel.initialFirstResponder = search
    panel.recalculateKeyViewLoop()
    #if SQLPIER_UI_TESTS
      if previewFolder != nil && (NSApp.delegate as? App)?.backgroundTests == true {
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
      }
    #endif
    window.beginSheet(panel) { [self] _ in
      let choice = selection
      selection = nil
      completion(choice)
    }
  }
  func finish(_ choice: Choice?) {
    guard !busy else { return }
    if embedded {
      if let choice {
        owner?.handleChoice(choice)
      } else if owner?.hasSavedProfiles == true {
        let selectedID = editor?.original?.str("id")
        search.stringValue = ""
        if refreshPending { clearEditor(); applyPendingRefresh() } else { refresh(selectedID) }
        root.window?.makeFirstResponder(table)
      } else {
        owner?.displayHome()
      }
      return
    }
    clearEditor()
    selection = choice
    panel.sheetParent?.endSheet(panel)
  }
  func clearEditor() {
    editor?.discardPassword()
    editor = nil
  }
  private func resetDetail() {
    clearEditor()
    for view in detail.subviews { view.removeFromSuperview() }
  }
  func canSwitch() -> Bool {
    guard !busy else {
      NSSound.beep()
      return false
    }
    return editor?.dirty != true
      || alert(L("profiles.discard"), confirm: L("profiles.discardAction"))
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if let editor { editor.dismiss() } else { finish(nil) }
    return false
  }
  @objc func activate() {
    if let node = currentNode, node.group {
      if table.isItemExpanded(node) { table.collapseItem(node) } else { table.expandItem(node) }
      return
    }
    guard let selected else { return }
    if let editor {
      guard editor.original?.str("id") == selected.str("id"), !editor.testing, !busy else { return }
      if editor.needsSave {
        editor.update(L("profiles.unsavedOpen"))
        return
      }
      editor.connect()
    } else {
      finish(.open(selected))
    }
  }
  @objc func cancel() { finish(nil) }
  func showEditor(_ profile: Object?, path: String, copy: Bool = false) {
    resetDetail()
    let form = ConnectionEditor(manager: self, path: path, source: profile, duplicate: copy)
    editor = form
    detail.add(form.root)
    form.root.frame = detail.bounds
    form.root.autoresizingMask = [.width, .height]
    if embedded, form.original != nil {
      copyButton.box(460, 481, 84, 32)
      manage.box(546, 481, 32, 32)
      detail.add(copyButton, manage)
    }
    root.window?.recalculateKeyViewLoop()
  }
  func preview() {
    defer { replayWhenReady() }
    copyButton.isEnabled = selected.map { $0.str("id") != "demo" } ?? false
    pendingFolder = currentNode.map { $0.group ? $0.id : library.parent($0.id) } ?? ""
    guard let p = selected else {
      open.isEnabled = false
      resetDetail()
      let section = label(
        currentNode == nil ? L("ui.empty_search") : library.name(pendingFolder),
        InterfaceType.pageTitle, .semibold)
      section.alignment = .center
      section.box(24, 292, 541, 36)
      let desc = NSTextField(
        wrappingLabelWithString: currentNode == nil ? L("folder.none") : L("folder.note"))
      desc.textColor = .secondaryLabelColor
      desc.alignment = .center
      desc.box(80, 214, 429, 64)
      let icon = NSImageView()
      icon.image = NSImage(
        systemSymbolName: currentNode == nil ? "magnifyingglass" : "folder.fill",
        accessibilityDescription: section.stringValue)
      icon.imageScaling = .scaleProportionallyUpOrDown
      icon.contentTintColor = Design.accent
      icon.box(266, 348, 57, 52)
      detail.add(icon, section, desc)
      if currentNode != nil {
        let rename = Button(L("folder.rename"), "pencil") { [weak self] in
          self?.changeFolder(self?.pendingFolder)
        }
        let create = Button(L("folder.child"), "folder.badge.plus") { [weak self] in
          self?.changeFolder()
        }
        rename.box(100, 162, 190, 32)
        create.box(295, 162, 198, 32)
        detail.add(rename, create)
      }
      let back = NSButton(title: L("ui.cancel"), target: self, action: #selector(cancel))
      back.useLocalKey("\u{1b}")
      DialogActions(width: detail.bounds.width, centerY: 31).trailing([(back, 126)])
      if !embedded { detail.add(back) }
      if embedded && currentNode != nil {
        manage.box(546, 481, 32, 32)
        detail.add(manage)
      }
      return
    }
    open.isEnabled = true
    if p.str("id") != "demo" {
      showEditor(p, path: p.str("sqlite"))
      return
    }
    resetDetail()
    let icon = NSImageView()
    icon.image = NSApp.applicationIconImage
    icon.box(251, 327, 86, 86)
    let title = label(L("profiles.demo"), InterfaceType.pageTitle, .semibold)
    title.alignment = .center
    title.box(24, 281, 541, 34)
    let desc = NSTextField(wrappingLabelWithString: L("profiles.demoNote"))
    desc.font = .systemFont(ofSize: 13)
    desc.textColor = .secondaryLabelColor
    desc.alignment = .center
    desc.box(97, 174, 395, 89)
    let cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(cancel))
    cancel.useLocalKey("\u{1b}")
    DialogActions(width: detail.bounds.width, centerY: 31).trailing([(cancel, 112), (open, 136)])
    let rule = NSBox()
    rule.boxType = .separator
    rule.box(0, 59, 589, 1)
    detail.add(icon, title, desc, rule, cancel, open)
  }
  func newMySQL() {
    guard editor?.testing != true, canSwitch() else { return }
    newProfile("")
  }
  func newProfile(_ path: String) {
    startDraft(in: destination)
    showEditor(nil, path: path)
    hostWindow.makeFirstResponder(path.isEmpty ? editor?.user : editor?.name)
  }
  func newFile() {
    guard canSwitch() else { return }
    Self.chooseSQLiteFile(in: hostWindow) { [weak self] url in self?.newProfile(url.path) }
  }
  static func chooseSQLiteFile(in window: NSWindow, selected: @escaping (URL) -> Void) {
    chooseFile(filePanel(), in: window, selected: selected)
  }
  static func filePanel(message: String? = nil) -> NSOpenPanel {
    let dialog = NSOpenPanel()
    if let message { dialog.message = message }
    dialog.canChooseFiles = true
    dialog.canChooseDirectories = false
    dialog.allowsMultipleSelection = false
    return dialog
  }
  static func chooseFile(
    _ dialog: NSOpenPanel, in window: NSWindow, selected: @escaping (URL) -> Void
  ) {
    dialog.beginSheetModal(for: window) { result in
      if result == .OK, let url = dialog.url { selected(url) }
    }
  }
  func startDraft(in folder: String) {
    pendingFolder = folder
    rebuilding = true
    table.allowsEmptySelection = true
    table.deselectAll(nil)
    rebuilding = false
    copyButton.isEnabled = false
    open.isEnabled = false
  }
  func more() {
    let menu = context(currentNode != nil)
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: manage)
  }
  func context(_ hasRow: Bool) -> NSMenu {
    let m = NSMenu()
    if hasRow, let node = currentNode, node.group {
      m.addItem(CommandItem(L("folder.rename")) { [weak self] in self?.changeFolder(node.id) })
      m.addItem(moveOptions(node.id))
      m.addItem(CommandItem(L("folder.remove")) { [weak self] in self?.removeFolder(node.id) })
      m.addItem(.separator())
    }
    if hasRow, let p = selected {
      m.addItem(CommandItem(L("ui.open"), { [weak self] in self?.activate() }, key: "\r", flags: []))
      if p.str("id") != "demo" {
        m.addItem(CommandItem(L("ui.test")) { [weak self] in self?.editor?.check() })
        m.addItem(
          CommandItem(L("profiles.edit")) { [weak self] in
            guard let self, let editor = self.editor else { return }
            editor.select(0)
            self.hostWindow.makeFirstResponder(editor.name)
          })
        m.addItem(CommandItem(L("profiles.copy"), { [weak self] in self?.duplicate(p) }, key: "d"))
        m.addItem(moveOptions(p.str("id")))
        m.addItem(.separator())
        m.entry("ui.forget_profile", "trash") { [weak self] in
          if self?.canSwitch() == true { self?.finish(.forget(p)) }
        }
      }
      m.addItem(.separator())
    }
    m.addItem(CommandItem(L("folder.new")) { [weak self] in self?.changeFolder() })
    let add = CommandItem("MySQL / MariaDB") { [weak self] in self?.newMySQL() }
    Shortcuts.shared.describe(add, as: "profiles.add", contextual: true)
    m.addItem(add)
    m.addItem(CommandItem("SQLite") { [weak self] in self?.newFile() })
    if let owner {
      m.addItem(.separator())
      owner.addTransferItems(to: hasRow ? m.group("ctx.connections") : m)
    }
    let id = currentNode?.id
    m.requireTarget { [weak self] in
      guard let self else { return false }
      return !self.busy && (!hasRow || self.currentNode?.id == id)
    }
    return m
  }
  func duplicate(_ p: Object) {
    guard canSwitch() else { return }
    startDraft(in: library.parent(p.str("id")))
    showEditor(p, path: p.str("sqlite"), copy: true)
    hostWindow.makeFirstResponder(editor?.name)
  }
  func saved(_ p: Object, connect: Bool, offline: Bool = false, probe: ConnectionProbe = ConnectionProbe(nil)) {
    var missingFolder = false
    if editor?.original == nil, !pendingFolder.isEmpty {
      let destination = pendingFolder
      missingFolder = !library.move(p.str("id"), into: destination)
      if missingFolder { notice(L("folder.missing")) }
    }
    if let i = profiles.firstIndex(where: { $0.str("id") == p.str("id") }) {
      profiles[i] = p
    } else {
      profiles.append(p)
    }
    if let owner {
      if let index = owner.profiles.firstIndex(where: { $0.str("id") == p.str("id") }) {
        owner.profiles[index] = p
      } else {
        owner.profiles.append(p)
      }
    }
    if connect {
      finish(.connected(probe.workspaceProfile(p)))
      return
    }
    search.stringValue = ""
    refresh(p.str("id"))
    editor?.update(L(offline ? "folder.offline" : "profiles.saved"))
  }
  func controlTextDidChange(_ n: Notification) {
    if (search.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
    if editor?.dirty == true || busy || editor?.testing == true {
      search.stringValue = appliedSearch
      if !busy, let editor, !editor.testing, !editor.uncertain {
        editor.update(L("transfer.unsaved"))
      }
      NSSound.beep()
      return
    }
    refresh(editor?.original?.str("id"))
  }
  func refresh(_ id: String? = nil) {
    appliedSearch = search.stringValue
    let q = appliedSearch.trimmingCharacters(in: .whitespacesAndNewlines)
    let filtered = !q.isEmpty
    var folders = library.folders
    shown = embedded ? profiles.filter { $0.str("id") != "demo" } : profiles
    if filtered {
      func matches(_ s: String) -> Bool { s.localizedCaseInsensitiveContains(q) }
      let names = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.name) })
      var visible = Set<String>()
      for folder in folders {
        let path = library.ancestors(folder.id) + [folder.id]
        if matches(path.compactMap { names[$0] }.joined(separator: "  /  ")) { visible.formUnion(path) }
      }
      shown = shown.filter { profile in
        let parents = library.ancestors(profile.str("id"))
        let hit = ["name", "host", "user", "database", "sqlite"].contains { matches(profile.str($0)) }
          || DatabaseScope.names(profile).contains(where: matches)
          || parents.contains { matches(names[$0] ?? "") }
        if hit { visible.formUnion(parents) }
        return hit
      }
      folders.removeAll { !visible.contains($0.id) }
    }
    let groups = folders.map { FavoriteNode($0.id) }
    let all = groups + shown.map { FavoriteNode($0.str("id"), profile: $0) }
    let nodes = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    rebuilding = true
    roots = []
    for node in all {
      if let folder = nodes[library.parent(node.id)], folder.group {
        folder.children.append(node)
      } else {
        roots.append(node)
      }
    }
    table.reloadData()
    let focus = id.flatMap { nodes[$0] } ?? (filtered ? all.first { !$0.group } : nil)
    let reveal = focus.map { library.ancestors($0.id) } ?? []
    func expand(_ list: [FavoriteNode]) {
      for entry in list
      where entry.group
        && (filtered || !library.collapsed.contains(entry.id) || reveal.contains(entry.id))
      {
        table.expandItem(entry)
        expand(entry.children)
      }
    }
    expand(roots)
    empty.isHidden = !roots.isEmpty
    empty.stringValue = L(filtered ? "ui.empty_search" : "start.noProfiles")
    table.sizeLastColumnToFit()
    if !roots.isEmpty {
      let first =
        embedded
        ? (0..<table.numberOfRows).first {
          (table.item(atRow: $0) as? FavoriteNode)?.profile != nil
        } : nil
      let row = focus.map { table.row(forItem: $0) } ?? first ?? 0
      table.selectRowIndexes([max(row, 0)], byExtendingSelection: false)
      table.scrollRowToVisible(max(0, row))
      table.allowsEmptySelection = false
    }
    rebuilding = false
    preview()
  }
  func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
    (item as? FavoriteNode)?.group == true ? 31 : 47
  }
  func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
    SidebarRow()
  }
  func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any)
    -> NSView?
  {
    guard let node = item as? FavoriteNode else { return nil }
    guard let p = node.profile else {
      let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: 244, height: 33))
      let icon = NSImageView()
      icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
      icon.imageScaling = .scaleProportionallyUpOrDown
      icon.contentTintColor = Design.accent
      icon.box(4, 8, 16, 16)
      let title = label(library.name(node.id), 13, .semibold)
      title.box(26, 6, 181, 21)
      title.textColor = Design.glyph
      title.autoresizingMask = [.width]
      let count = label(String(node.children.count), 11, .medium)
      count.box(211, 7, 27, 19)
      count.autoresizingMask = [.minXMargin]
      count.alignment = .right
      count.textColor = Design.muted
      cell.add(icon, title, count)
      cell.textField = title
      cell.toolTip = library.path(node.id)
      cell.setAccessibilityLabel(title.stringValue)
      return cell
    }
    let cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: 242, height: 49))
    let icon = NSImageView()
    icon.image = NSImage(
      systemSymbolName: p.lite ? "doc.text" : "cylinder",
      accessibilityDescription: p.lite ? "SQLite" : "MySQL / MariaDB")
    let environment = p.str("environment")
    icon.contentTintColor = Design.environmentColor(environment)
    icon.imageScaling = .scaleProportionallyUpOrDown
    icon.box(4, 15, 17, 18)
    let name = label(p.str("name"), 13, .medium)
    name.textColor = Design.text
    name.box(30, 24, 206, 19)
    name.autoresizingMask = [.width]
    let loc =
      p.lite
      ? (p.str("id") == "demo" ? L("ui.sqlite_in_memory_demo") : p.str("sqlite"))
      : p.str("host") + ":" + String(p.num("port"))
    let address = label(loc, 11)
    address.textColor = Design.muted
    address.box(30, 6, 206, 17)
    address.autoresizingMask = [.width]
    address.lineBreakMode = .byTruncatingMiddle
    cell.add(icon, name, address)
    cell.textField = name
    cell.imageView = icon
    let context = [profileLabel(environment), loc].filter { !$0.isEmpty }.joined(separator: " · ")
    cell.setAccessibilityLabel(name.stringValue + " " + context)
    cell.toolTip = context
    return cell
  }
}
