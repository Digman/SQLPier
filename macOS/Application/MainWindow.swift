import AppKit

final class MainWindow: NSWindowController, NSWindowDelegate {
  var profiles = [Object](), workspaces = [Workspace](), active: Workspace?, peer: Workspace?
  var tab: QueryPane? { active?.current }
  var toolsOpen = [ToolPanel]()
  var comparison: ComparisonSheet?
  var resultsComparison: ResultComparison?
  var importSheet: ImportSheet?
  var queryLibrary: QueryLibrary?
  let root = Panel(Design.canvas), strip = Strip(), content = NSSplitView()
  let workbench = Panel(Design.surface)
  let titleTabs = NSTitlebarAccessoryViewController()
  let settingsAccessory = NSTitlebarAccessoryViewController()
  lazy var directory = ConnectionLibrary(self)
  var transferring = false
  var startPage: StartPage?
  var embedded: Connections?
  var previousFrame: NSRect?
  var loadingStart = false
  enum ConnectionRequest {
    case browse
    case create(String)
    case transfer(TransferAction)
    case revealLibrary
  }
  var pendingConnection: ConnectionRequest?
  let lamp = label("●", 10, .semibold), status = label("", 11.5, .medium)
  let times = label("", 11), rowCount = label("", 11), caret = label("", 11),
    connectionsCount = label("", 11)
  let tabBand = Panel(Design.tabBand), toolbarDB = Panel(.clear)
  let nativeBar = NSToolbar(identifier: "SQLPier.Main")
  lazy var pickerWidth = toolbarDB.widthAnchor.constraint(equalToConstant: 204)
  lazy var tools = Button("", "ellipsis.circle", tip: L("ui.tools")) { [weak self] in
    self?.actions()
  }
  convenience init() {
    let w = NSWindow(
      contentRect: NSRect(origin: .zero, size: WindowPlacement.initialSize),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false
    )
    w.isReleasedWhenClosed = false
    w.title = "SQLPier"
    self.init(window: w)
    shouldCascadeWindows = false
    w.delegate = self
    w.contentView = root
    // With a full-size content view, a transparent title bar passes empty-space
    // clicks through to the content instead of using the system double-click action.
    w.titlebarAppearsTransparent = false
    w.titleVisibility = .hidden
    w.tabbingMode = .disallowed
    workbench.isHidden = true
    workbench.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(workbench)
    let guide = w.contentLayoutGuide as! NSLayoutGuide
    NSLayoutConstraint.activate([
      workbench.topAnchor.constraint(equalTo: guide.topAnchor),
      workbench.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
      workbench.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
      workbench.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
    ])
    content.isVertical = true
    content.dividerStyle = .thin
    status.textColor = Design.muted
    lamp.textColor = Design.positive
    if #available(macOS 27, *) {
      tabBand.fill = .clear
      titleTabs.layoutAttribute = .leading
      titleTabs.view = tabBand
    } else {
      tabBand.edges = .minYEdge
      workbench.addSubview(tabBand)
    }
    strip.connections = true
    strip.closeConnection = { [weak self] index in
      guard let self, self.workspaces.indices.contains(index) else { return }
      self.disconnect(self.workspaces[index])
    }
    workbench.add(content, status, lamp, times, rowCount, caret, connectionsCount)
    tabBand.add(strip)
    tabBand.onResize = { [weak self] in self?.layoutTitleTabs() }
    workbench.onResize = { [weak self] in self?.resize() }
    for item in [times, rowCount, caret, connectionsCount] {
      item.textColor = Design.muted
      item.alignment = .center
      item.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    }
    buildToolbar()
    installStartControls()
    loadStart()
  }
  func transaction(_ statement: String) {
    guard let t = tab, !t.running, !t.profile.flag("readonly") else { return }
    t.runSQL(statement, origin: .editor)
  }
  func resize() {
    guard !workbench.isHidden else { return }
    let w = workbench.bounds.width
    let h = workbench.bounds.height
    let bar = layoutConnectionBand()
    content.box(0, 22, w, h - bar - 22)
    lamp.box(10, 3, 14, 16)
    let fields = [(connectionsCount, 92), (caret, 132), (rowCount, 112)]
    var edge = w - 4
    for (field, width) in fields {
      edge -= CGFloat(width)
      field.box(edge, 2, CGFloat(width), 18)
    }
    let boundary = min(max(active?.side.frame.width ?? 264, 240), edge - 200)
    status.box(26, 2, boundary - 35, 18)
    times.box(boundary + 12, 2, edge - boundary - 16, 18)
    times.alignment = .left
    content.adjustSubviews()
  }
  func windowDidResize(_ n: Notification) { resize() }
  func windowDidResignKey(_ n: Notification) {
    for ws in workspaces { ws.pendingSearchActivation = nil }
  }
  func windowDidBecomeKey(_ n: Notification) {
    (NSApp.delegate as? App)?.lastWorkspace = self
  }
  func reloadProfiles(_ after: (() -> Void)? = nil) {
    reloadProfiles(onError: nil, after)
  }
  func reloadProfiles(onError: ((Error) -> Void)?, _ after: (() -> Void)?) {
    directory.load { result in
      switch result {
      case .success: after?()
      case .failure(let error):
        if let onError { onError(error) }
        else { notice(L("ui.request_failed"), error.localizedDescription) }
      }
    }
  }
  func applyPresentation(_ profile: Object) {
    if let index = profiles.firstIndex(where: { $0.str("id") == profile.str("id") }),
      profiles[index].num("revision") == profile.num("revision"),
      profiles[index].num("viewRevision") < profile.num("viewRevision")
    {
      profiles[index] = profile
    }
    var changed = false
    for ws in workspaces where ws.applyPresentation(profile) { changed = true }
    if changed {
      tabs()
      updateToolbar()
    }
  }

  func open(_ p: Object) {
    if p.flag("locked") {
      reopen(p)
      return
    }
    let ws = Workspace(p, owner: self)
    workspaces.append(ws)
    activate(ws)
  }
  func activate(_ selected: Workspace) {
    displayWorkspace()
    if peer != nil {
      for w in workspaces {
        w.side.isHidden = false
        w.split.adjustSubviews()
      }
    }
    if active !== selected {
      active?.current?.cancelSelectionRead()
      active?.counts.cancel()
    }
    if peer !== selected { peer?.counts.cancel() }
    peer = nil
    active = selected
    for w in content.arrangedSubviews {
      content.removeArrangedSubview(w)
      w.removeFromSuperview()
    }
    selected.frame = content.bounds
    content.addArrangedSubview(selected)
    content.adjustSubviews()
    tabs()
    updateToolbar()
    if let q = tab {
      q.reconcilePreview()
      window?.makeFirstResponder(q.editor)
    }
  }
  func tabs() {
    if workspaces.isEmpty {
      strip.populate([], selected: -1)
      displayHome()
      return
    }
    let views = workspaces.map { ws in
      let p = ws.profile
      let b = Button(p.str("name"), p.flag("readonly") ? "lock" : "cylinder") {
        [weak self, weak ws] in if let ws { self?.activate(ws) }
      }
      b.makeContext = { [weak self, weak ws] in
        guard let ws else { return nil }
        return self?.connectionMenu(ws)
      }
      return b
    }
    strip.populate(
      views + [
        Button("", "plus", tip: L("ui.open_connection")) { [weak self] in self?.connections() }
      ], selected: workspaces.firstIndex(where: { $0 === active }) ?? -1)
    _ = layoutConnectionBand()
  }
  func updateToolbar() {
    if let active, !active.side.isHidden {
      fitDatabasePicker(sidebar: active.side.frame.width)
    }
    if let db = active?.databases, db.superview !== toolbarDB {
      toolbarDB.subviews.forEach { $0.removeFromSuperview() }
      toolbarDB.add(db)
      db.frame = toolbarDB.bounds
      db.autoresizingMask = [.width, .height]
    }
    connectionsCount.stringValue = L("classic.connections", ["n": String(workspaces.count)])
    let stats = tab
    times.stringValue = L(
      "classic.query_time",
      ["exec": String(stats?.executionMS ?? 0), "total": String(stats?.totalMS ?? 0)])
    if let ws = active, let stats, ["classic.table_data", "classic.info"].contains(stats.mode) {
      if stats.mode == "classic.table_data", stats.previewActive {
        let source = GridSource(stats)
        rowCount.stringValue = L(
          source.map { $0.keys.isEmpty ? "gridEdit.insertOnly" : "gridEdit.editable" }
            ?? (stats.gridEditing.waitingFields ? "row.checkFields" : "browse.preview"))
        rowCount.toolTip = stats.gridEditing.reason(source)
      } else if let node = ws.tableNode, node.measurement != nil || ws.counts.counting(node) {
        rowCount.stringValue = ws.counts.summary(node)
        rowCount.toolTip = node.measurement?.detail ?? rowCount.stringValue
      } else {
        rowCount.stringValue = ""
        rowCount.toolTip = nil
      }
    } else {
      rowCount.stringValue = L(
        stats?.sessionLost == true ? "layout.disconnectedRows" : "classic.rows",
        ["n": String(stats?.resultRows ?? 0)])
      rowCount.toolTip = rowCount.stringValue
    }
    caret.stringValue = stats?.editor.position ?? ""
    if let stats, stats.gridEditing.visible { stats.gridEditing.update() }
    nativeBar.validateVisibleItems()
    let idle = tab?.running != true
    guard let p = active?.profile else {
      toolbarDB.subviews.forEach { $0.removeFromSuperview() }
      if embedded == nil { window?.title = "SQLPier" }
      lamp.textColor = Design.muted
      status.stringValue = L("ui.disconnected")
      return
    }
    let engine =
      p.lite
      ? (p.str("id") == "demo" ? L("ui.sqlite_in_memory_demo") : "SQLite")
      : (p.str("host") + ":" + String(p.num("port")) + " · "
        + (p.flag("tls") ? "TLS" : p.str("ssh").isEmpty ? "TCP" : "SSH"))
    let failed = tab?.failed == true || tab?.statusUnknown == true
    lamp.textColor =
      failed ? .systemRed : idle && tab?.sessionLost != true ? Design.positive : .systemOrange
    status.stringValue = [
      idle
        ? (tab?.sessionLost == true
          ? L("perf.lost")
          : failed
            ? L("ui.execution_details")
            : L("layout.connected"))
        : L("ui.running"), profileLabel(p.str("environment")),
      p.flag("readonly") ? L("ui.read_only") : L("ui.read_write"),
    ].filter { !$0.isEmpty }.joined(separator: "   ·   ")
    status.toolTip = status.stringValue
    window?.title = [p.str("name"), tab?.dbName ?? "", engine, "SQLPier"].filter { !$0.isEmpty }
      .joined(separator: "  ·  ")
  }
  func splitCompare() {
    if let active, peer != nil {
      activate(active)
      return
    }
    guard let left = active, workspaces.count > 1, window?.attachedSheet == nil else { return }
    let others = workspaces.filter { $0 !== left }
    if others.count == 1 {
      showPair(left, others[0])
      return
    }
    let menu = splitMenu(left)
    let anchor = nativeBar.visibleItems?.first { $0.itemIdentifier.rawValue == "ui.compare" }?.view
    let view: NSView = anchor ?? strip
    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.height + 2 : -2),
      in: view)
  }

  func splitMenu(_ left: Workspace) -> NSMenu {
    let menu = NSMenu(title: L("ui.right_hand_connection"))
    var titles = Set<String>()
    for other in workspaces where other !== left {
      let base = [other.profile.str("name"), other.database].filter { !$0.isEmpty }
        .joined(separator: "  ·  ")
      var title = base
      var n = 1
      while !titles.insert(title).inserted {
        n += 1
        title = base + " (\(n))"
      }
      let item = CommandItem(title) { [weak self, weak left, weak other] in
        guard let left, let other else { return }
        self?.showPair(left, other)
      }
      item.image = NSImage(systemSymbolName: other.profile.lite ? "doc" : "cylinder", accessibilityDescription: nil)
      menu.addItem(item)
    }
    return menu
  }

  func showPair(_ left: Workspace, _ other: Workspace) {
    guard left === active, left !== other, peer == nil, window?.attachedSheet == nil,
      workspaces.contains(where: { $0 === other }), workspaces.contains(where: { $0 === left })
    else { return }
    peer = other
    for w in [left, other] {
      w.side.isHidden = true
      w.split.adjustSubviews()
    }
    content.addArrangedSubview(other)
    content.setPosition(content.bounds.width / 2, ofDividerAt: 0)
    content.adjustSubviews()
  }
  func selectFocus(_ view: NSView) {
    guard let peer, let active else { return }
    if view === peer || view.isDescendant(of: peer) {
      active.current?.cancelSelectionRead()
      self.active = peer
      self.peer = active
      tabs()
      updateToolbar()
    }
  }
  func formatSQL(_ scope: SQLScript.Scope = .automatic) {
    guard let tab else { return }
    let editor = tab.editor
    let script = SQLScript(editor.string, lite: tab.profile.lite)
    let selected = editor.selectedRange()
    guard let range = script.range(selected, scope: scope), range.length > 0 else { return }
    let formatted = script.formatted(range)
    guard formatted != script.text.substring(with: range) else { return }
    editor.insertText(formatted, replacementRange: range)
    let length = formatted.utf16.count
    let position = min(max(0, selected.location - range.location), length)
    let caret = NSRange(location: range.location + position, length: 0)
    let selection = NSRange(location: range.location, length: length)
    editor.setSelectedRange(selected.length > 0 && scope != .all ? selection : caret)
  }
  var connectionManager: Connections? {
    if let chooser, window?.attachedSheet === chooser.panel { return chooser }
    return embedded
  }
  var canManageConnections: Bool {
    guard let window, !reopening, !transferring else { return false }
    if let sheet = window.attachedSheet {
      guard chooser?.panel === sheet, sheet.attachedSheet == nil else { return false }
    }
    return connectionManager?.busy != true && connectionManager?.editor?.testing != true
  }
  func connections() {
    guard canManageConnections else { return }
    if loadingStart {
      pendingConnection = .browse
      return
    }
    if let manager = connectionManager {
      manager.hostWindow.makeFirstResponder(manager.search)
      return
    }
    reloadProfiles { [weak self] in self?.chooseConnection() }
  }
  weak var chooser: Connections?
  var reopening = false
  func chooseConnection(_ selectedID: String? = nil) {
    guard let window, window.attachedSheet == nil, !reopening else { return }
    if workspaces.isEmpty {
      if let embedded {
        window.makeFirstResponder(embedded.search)
      } else {
        displayConnections(selectedID)
        if !hasSavedProfiles { embedded?.newProfile("") }
      }
      return
    }
    let list = Connections(profiles, owner: self, selectedID: selectedID)
    chooser = list
    list.present(window) { [weak self] choice in
      guard let choice else { return }
      DispatchQueue.main.async { [weak self] in self?.handleChoice(choice) }
    }
  }
  func handleChoice(_ pick: Connections.Choice) {
    switch pick {
    case .forget(let p):
      guard
        !((NSApp.delegate as? App)?.windows.flatMap(\.workspaces) ?? workspaces).contains(where: {
          $0.profile.str("id") == p.str("id")
        })
      else {
        notice(L("ui.disconnect_this_profile_first"))
        return
      }
      if CompactAlert(
        L("ui.forget_profile_and_its_credentials"), p.str("name") + "\n" + L("profiles.forgot"),
        confirm: L("ui.forget"), destructive: true
      ).run() {
        // The embedded manager survives the menu. Drop only the draft the user
        // agreed to discard so later edits still block an asynchronous refresh.
        if let list = embedded, let editor = list.editor, editor.dirty,
          editor.original?.str("id") == p.str("id")
        {
          list.preview()
        }
        RPC.doCall([
          "op": "remove", "id": p.str("id"), "revision": p.num("revision"),
          "viewRevision": p.num("viewRevision"),
        ]) {
          [weak self] _ in
          self?.reloadProfiles { [weak self] in
            guard let self, self.workspaces.isEmpty, self.embedded?.editor?.dirty != true else {
              return
            }
            self.displayHome()
          }
        }
      }
    case .connected(let profile): open(profile)
    case .open(let profile): reopen(profile)
    }
  }
  func reopen(_ profile: Object) {
    guard !reopening, let window, window.attachedSheet == nil else { return }
    if profile.str("id") == "demo" {
      open(profile)
      return
    }
    let locked = profile.flag("locked")
    var password = ""
    if locked {
      let target = [profile.str("name"), profile.str("host")].filter { !$0.isEmpty }
        .joined(separator: "  ·  ")
      guard let value = inputValue(L("ui.password"), detail: target, placeholder: L("ui.password"),
        action: L("ui.connect"), symbol: "lock", secure: true) else {
        return
      }
      password = value
    }
    let panel = NSAlert()
    panel.messageText = L("connection.reopening", ["name": profile.str("name")])
    panel.informativeText =
      profile.lite ? profile.str("sqlite") : profile.str("host") + ":" + String(profile.num("port"))
    panel.addButton(withTitle: L("ui.cancel"))
    let progress = NSProgressIndicator()
    progress.style = .bar
    progress.isIndeterminate = true
    progress.box(0, 0, 300, 16)
    progress.startAnimation(nil)
    panel.accessoryView = progress
    reopening = true
    var completed = false
    panel.beginSheetModal(for: window) { [weak self] _ in if !completed { self?.reopening = false }
    }
    let request: Object =
      locked
      ? [
        "op": "test", "id": profile.str("id"), "revision": profile.num("revision"),
        "profile": profile, "password": password, "viewRevision": profile.num("viewRevision"),
      ]
      : [
        "op": "query", "id": profile.str("id"), "revision": profile.num("revision"),
        "sql": "SELECT 1",
      ]
    RPC.send(request) { [weak self, weak window] result in
      guard let self, let window, panel.window.sheetParent === window else { return }
      completed = true
      self.reopening = false
      window.endSheet(panel.window)
      switch result {
      case .failure(let e):
        let failure = NSAlert()
        failure.messageText = L("ui.connection_failed")
        failure.informativeText = connectionError(e)
        failure.addButton(withTitle: L("connection.retry"))
        failure.addButton(withTitle: L("ui.cancel"))
        failure.beginSheetModal(for: window) { [weak self] result in
          if result == .alertFirstButtonReturn {
            DispatchQueue.main.async { [weak self] in self?.reopen(profile) }
          }
        }
      case .success:
        if !locked {
          self.open(profile)
          return
        }
        RPC.doCall([
          "op": "unlock", "id": profile.str("id"), "revision": profile.num("revision"),
          "viewRevision": profile.num("viewRevision"),
          "password": password,
        ]) { [weak self] _ in
          var unlocked = profile
          unlocked["locked"] = false
          self?.open(unlocked)
          self?.reloadProfiles()
        }
      }
    }
  }
  var editorSheet: ConnectionEditor? { connectionManager?.editor }
  func connectionForm(_ path: String) {
    guard canManageConnections else { return }
    if loadingStart {
      pendingConnection = .create(path)
      return
    }
    if connectionManager == nil {
      if workspaces.isEmpty { displayConnections() } else { chooseConnection() }
    }
    guard let manager = connectionManager else { return }
    if path.isEmpty {
      manager.newMySQL()
    } else if manager.canSwitch() {
      manager.newProfile(path)
    }
  }
  func disconnect() {
    if let active { disconnect(active) }
  }
  private func disconnect(_ w: Workspace) {
    guard canClose([w]), workspaces.contains(where: { $0 === w }) else { return }
    w.stopBrowser()
    w.tabs.forEach { $0.close() }
    w.removeFromSuperview()
    workspaces.removeAll { $0 === w }
    if let first = workspaces.first(where: { $0 === active }) ?? workspaces.first {
      activate(first)
    } else {
      active = nil
      peer = nil
      tabs()
      updateToolbar()
    }
  }
  func canClose(_ items: [Workspace], only: [QueryPane]? = nil) -> Bool {
    guard mayReleaseTools(for: items, only: only) else { return false }
    if items.contains(where: { $0.tableWrite != nil }) {
      notice(L("tableChange.running"))
      return false
    }
    if window?.attachedSheet != nil && chooser == nil {
      window?.makeKeyAndOrderFront(nil)
      notice(L("design.finish"))
      return false
    }
    if (chooser ?? embedded)?.busy == true {
      notice(L("connection.saveBusy"))
      return false
    }
    let before = WindowCloseTarget(self)
    if transferring { return false }
    if let manager = chooser ?? embedded, !manager.canSwitch() { return false }
    guard before == WindowCloseTarget(self) else { return false }
    let affected = only ?? items.flatMap(\.tabs)
    for tab in affected where tab.gridEditing.pending && !tab.gridEditing.saving {
      tab.gridEditing.finishEditor()
      if tab.gridEditing.hasEdits {
        guard
          CompactAlert(
            L("gridEdit.discard"), L("gridEdit.discardNote"),
            confirm: L("close.discard"), destructive: true
          ).run(),
          before == WindowCloseTarget(self)
        else { return false }
      }
    }
    if affected.contains(where: \.savingOutput) {
      notice(L("perf.saving"))
      return false
    }
    if affected.contains(where: { $0.running || $0.gridEditing.borrowed != nil || !$0.sampleReads.isEmpty }) {
      notice(L("ui.stop_running_queries_before_closing"))
      return false
    }
    let connection = items.count == 1 ? items.first?.profile.str("name") : nil
    guard
      let review = SessionCloseReview(
        tabs: affected, subset: only != nil, connection: connection
      )
    else { return true }
    return review.dialog().run() && before == WindowCloseTarget(self)
      && (window?.attachedSheet == nil || chooser != nil)
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool { canClose(workspaces) }
  func windowWillClose(_ n: Notification) {
    embedded?.clearEditor()
    for w in workspaces {
      w.stopBrowser()
      w.tabs.forEach { $0.close() }
    }
    (NSApp.delegate as? App)?.closed(self)
  }
}
