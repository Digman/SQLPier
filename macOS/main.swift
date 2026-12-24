import AppKit
import UniformTypeIdentifiers

extension MainWindow {
  func actions() {
    let menu = NSMenu()
    func item(_ name: String, _ perform: @escaping () -> Void) {
      let button = CommandItem(name, perform)
      menu.addItem(button)
    }
    item(L("ui.new_query")) { self.active?.newTab() }
    item(L("ui.open_sql")) { self.openSQL() }
    item(L("ui.save_sql")) { self.saveSQL() }
    item(L("ui.import_csv")) { self.importCSV() }
    item(L("ui.export_results_2")) { self.tab?.exportRows() }
    item(L("ui.query_history_2")) { self.tab?.pickHistory() }
    item(L("ui.query_favorites")) { self.favorites() }
    item(L("ui.table_tools_2")) { self.active?.tableTools() }
    item(L("ui.compare_both_results")) { self.compare() }
    menu.addItem(.separator())
    item(L("ui.move_connection_left")) {
      if let w = self.active, let i = self.workspaces.firstIndex(where: { $0 === w }), i > 0 {
        self.workspaces.swapAt(i, i - 1)
        self.tabs()
      }
    }
    item(L("ui.open_connection_in_new_window")) {
      if let p = self.active?.profile { (NSApp.delegate as? App)?.makeWindow()?.open(p) }
    }
    item(L("ui.disconnect")) { self.disconnect() }
    menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
  }

}
final class CommandItem: NSMenuItem, NSMenuItemValidation {
  var available: (() -> Bool)?
  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { available?() ?? true }
  var handler: () -> Void
  init(
    _ name: String, _ run: @escaping () -> Void, key: String = "",
    flags: NSEvent.ModifierFlags = [.command]
  ) {
    handler = run
    super.init(title: name, action: #selector(invoke), keyEquivalent: key)
    target = self
    keyEquivalentModifierMask = flags
  }
  required init(coder: NSCoder) { fatalError() }
  @objc func invoke() { if available?() != false { handler() } }
}
/// NSApp runs a nested modal loop during termination. Complete at most once,
/// even if a delayed service reply arrives after the user has regained control.
final class QuitWait {
  private var timer: Timer?
  private(set) var finished = false
  func arm(seconds: TimeInterval = 15, expired: @escaping () -> Void) {
    guard !finished else { return }
    timer?.invalidate()
    let next = Timer(fire: Date(timeIntervalSinceNow: seconds), interval: 0, repeats: false) {
      [weak self] fired in
      guard let self, self.timer === fired, self.complete() else { return }
      expired()
    }
    timer = next
    RunLoop.main.add(next, forMode: .common)
    RunLoop.main.add(next, forMode: .modalPanel)
  }
  func complete() -> Bool {
    guard !finished else { return false }
    finished = true
    timer?.invalidate()
    timer = nil
    return true
  }
}

final class App: NSObject, NSApplicationDelegate {
  var windows = [MainWindow]()
  static let mainFrameKey = "mainWindowFrame"
  lazy var savedMainFrame: NSRect? = {
    guard previewFolder == nil, let value = Preferences.storage.string(forKey: Self.mainFrameKey)
    else { return nil }
    return NSRectFromString(value)
  }()
  weak var lastWorkspace: MainWindow?
  lazy var statusMenu = StatusMenu(self)
  private var loadedSettings: Settings?
  var settings: Settings {
    if let loadedSettings { return loadedSettings }
    let controller = Settings()
    loadedSettings = controller
    return controller
  }
  lazy var guide = Guide()
  #if SQLPIER_UI_TESTS
    // Background menu tests must not take focus from the user's application.
    weak var menuTestWindow: MainWindow?
  #endif
  var current: MainWindow? {
    #if SQLPIER_UI_TESTS
      if let menuTestWindow { return menuTestWindow }
    #endif
    return windows.first(where: { $0.window === NSApp.keyWindow })
  }
  var preferredWorkspace: MainWindow? {
    current ?? windows.first(where: { $0 === lastWorkspace }) ?? windows.last
  }
  // Connection commands may also target the connection sheet, but never a
  // different sheet (such as the file picker) or a nested confirmation.
  func connectionTarget(for key: NSWindow) -> MainWindow? {
    guard let owner = windows.first(where: { $0.window === (key.sheetParent ?? key) }),
      owner.canManageConnections
    else { return nil }
    return owner
  }
  private var connectionWindow: MainWindow? {
    guard let key = NSApp.keyWindow else { return restoreMainWindow() }
    return connectionTarget(for: key)
  }
  private var canManageConnections: Bool {
    guard NSApp.modalWindow == nil else { return false }
    guard let key = NSApp.keyWindow ?? preferredWorkspace?.window else { return true }
    return connectionTarget(for: key) != nil
  }
  var pendingCloses = 0, pendingCloseFailure = false
  var drain: (() -> Void)?
  var monitor: Any?
  weak var recentSQL: NSMenu?
  let favoriteCommands = FavoriteCommands()
  #if SQLPIER_UI_TESTS
    func applicationWillUpdate(_ notification: Notification) {
      guard previewFolder != nil, backgroundTests else { return }
      for window in NSApp.windows where window.alphaValue > 0 {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
      }
    }
  #endif
  func applicationDidFinishLaunching(_ n: Notification) {
    Preferences.refresh()
    installMenus()
    if previewFolder == nil { statusMenu.install(Preferences.menuBar) }
    #if SQLPIER_UI_TESTS
      let w = makeWindow()
    #else
      makeWindow()
    #endif
    monitor = NSEvent.addLocalMonitorForEvents(matching: [
      .leftMouseDown, .rightMouseDown, .keyDown,
    ]) { [weak self] event in
      if event.type == .keyDown, self?.loadedSettings?.captureKey(event) == true { return nil }
      guard let self, let front = self.current, event.window === front.window else { return event }
      if event.type == .leftMouseDown || event.type == .rightMouseDown,
        let v = front.root.hitTest(event.locationInWindow)
      {
        front.selectFocus(v)
      }
      if event.type == .keyDown {
        if let focus = front.window?.firstResponder as? NSView { front.selectFocus(focus) }
        if front.window?.attachedSheet == nil,
          Shortcuts.shared.handleAlternate(event, workspace: front.active)
        {
          return nil
        }
        if let tab = front.tab, event.window?.firstResponder === tab.grid,
          front.window?.attachedSheet == nil
        {
          switch Chord(event) {
          case Chord("c", .command):
            tab.copyRows()
            return nil
          case Chord("v", .command):
            tab.editRows(4)
            return nil
          default: break
          }
        }
      }
      return event
    }
    #if SQLPIER_UI_TESTS
      if let folder = previewFolder, let w {
        capture(w, folder, attempt: 0)
        return
      }
    #endif
    NSApp.activate(ignoringOtherApps: true)
  }
  @discardableResult func makeWindow() -> MainWindow? {
    statusMenu.setMenuBarOnly(false)
    let w = MainWindow()
    placeNewWindow(w)
    windows.append(w)
    #if SQLPIER_UI_TESTS
      if previewFolder != nil && backgroundTests {
        w.window?.alphaValue = 0
        w.window?.ignoresMouseEvents = true
      }
    #endif
    w.showWindow(nil)
    return w
  }
  func closed(_ w: MainWindow) {
    if windows.count == 1, windows.first === w { rememberWindow(w) }
    windows.removeAll { $0 === w }
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    if statusMenu.menuBarOnly || !hasVisibleWindows || windows.isEmpty { restoreMainWindow() }
    return true
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if windows.contains(where:{ $0.transferring || $0.connectionManager?.savingFolders == true }) {
      notice(L("connection.saveBusy"))
      return .terminateCancel
    }
    if loadedSettings?.access.busy == true {
      notice(L("access.saving"))
      return .terminateCancel
    }
    let approved = windows.map(WindowCloseTarget.init)
    for w in windows { if !w.canClose(w.workspaces) { return .terminateCancel } }
    guard approved == windows.map(WindowCloseTarget.init) else { return .terminateCancel }
    for ws in windows.flatMap(\.workspaces) { ws.stopBrowser() }
    let tabs = windows.flatMap(\.workspaces).flatMap(\.tabs).filter {
      !$0.lease.isEmpty && !$0.closedSession
    }
    if tabs.isEmpty && pendingCloses == 0 { return .terminateNow }
    let wait = QuitWait()
    func timedOut(_ tab: QueryPane?) {
      self.drain = nil
      if let tab {
        tab.closedSession = true
        tab.failed = true
        tab.statusUnknown = true
        tab.tableResult = false
        tab.summary.stringValue = L("close.unconfirmed")
      }
      sender.reply(toApplicationShouldTerminate: false)
      notice(L("ui.outcome_unknown_verify_state"), L("close.unconfirmed"))
    }
    func finish(_ index: Int) {
      guard !wait.finished else { return }
      if index == tabs.count {
        guard wait.complete() else { return }
        sender.reply(toApplicationShouldTerminate: true)
        return
      }
      let t = tabs[index]
      wait.arm { timedOut(t) }
      RPC.send(["op": "close", "id": t.profile.str("id"), "session": t.session, "lease": t.lease]) {
        result in
        switch result {
        case .success:
          t.closedSession = true
          t.statusUnknown = false
          t.job = ""
          t.failed = true
          t.tableResult = false
          t.summary.stringValue = L("ui.result_expired")
          finish(index + 1)
        case .failure(let e):
          guard wait.complete() else { return }
          sender.reply(toApplicationShouldTerminate: false)
          notice(L("ui.outcome_unknown_verify_state"), e.localizedDescription)
        }
      }
    }
    if pendingCloses > 0 {
      wait.arm { timedOut(nil) }
      drain = { [weak self] in
        if self?.pendingCloseFailure == true {
          self?.pendingCloseFailure = false
          guard wait.complete() else { return }
          sender.reply(toApplicationShouldTerminate: false)
        } else {
          finish(0)
        }
      }
    } else {
      finish(0)
    }
    return .terminateLater
  }
  func installMenus() {
    let main = NSMenu()
    func submenu(_ name: String) -> NSMenu {
      let item = NSMenuItem()
      main.addItem(item)
      let m = NSMenu(title: name)
      item.submenu = m
      return m
    }
    func cmd(
      _ m: NSMenu, _ title: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command],
      _ block: @escaping () -> Void
    ) {
      m.addItem(CommandItem(title, block, key: key, flags: mods))
    }
    func bind(
      _ m: NSMenu, _ id: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command],
      _ block: @escaping () -> Void
    ) {
      let item = CommandItem(L(id), block, key: key, flags: mods)
      item.available = { [weak self, weak item] in
        if MainWindow.paneKeys.contains(id) || id == "ui.compact_table", let item {
          item.state = self?.current?.viewState(id) ?? .off
        }
        if id == "ui.save_sql_2" {
          let history = self?.current?.tab?.historyHasFocus == true
          item?.title = L(
            self?.current?.tab?.gridEditing.hasEdits == true
              ? "gridEdit.saveRow" : history ? "output.saveHistory" : id)
        }
        if id == "ui.new_window" { return true }
        if id == "ui.connect" || id == "profiles.add" {
          return self?.canManageConnections == true
        }
        if id == "ui.close_tab" && self?.current == nil { return NSApp.keyWindow != nil }
        return self?.current?.permits(id) == true
      }
      Shortcuts.shared.register(id, item)
      m.addItem(item)
    }
    let app = submenu("SQLPier")
    cmd(app, L("ui.about_sqlpier")) { NSApp.orderFrontStandardAboutPanel(nil) }
    cmd(app, L("settings.title") + "…", ",") { self.settings.present(self.settings.page) }
    cmd(app, L("ui.hide"), "h") { NSApp.hide(nil) }
    let toMenu = CommandItem(L("status.collapse")) { [weak self] in self?.hideToMenuBar() }
    toMenu.available = { [weak self] in self?.statusMenu.enabled == true }
    app.addItem(toMenu)
    cmd(app, L("ui.quit_sqlpier"), "q") { NSApp.terminate(nil) }
    let file = submenu(L("ui.file"))
    bind(file, "ui.new_window", "n") { self.makeWindow() }
    bind(file, "ui.connect", "k") { self.connectionWindow?.connections() }
    bind(file, "profiles.add", "k", [.command, .shift]) {
      self.connectionWindow?.connectionForm("")
    }
    let transferMenu = NSMenu(title: L("transfer.manage"))
    let transferItem = NSMenuItem(title: transferMenu.title, action: nil, keyEquivalent: "")
    transferItem.submenu = transferMenu
    file.addItem(transferItem)
    for (key, action) in [
      ("transfer.ace", TransferAction.localAce), ("transfer.file", .file), ("transfer.export", .export),
    ] {
      let item = CommandItem(L(key)) { [weak self] in self?.connectionWindow?.transfer(action) }
      item.available = { [weak self] in self?.canManageConnections == true }
      transferMenu.addItem(item)
    }
    let reveal = CommandItem(L("transfer.reveal")) { [weak self] in self?.connectionWindow?.revealLibrary() }
    reveal.available = { [weak self] in self?.canManageConnections == true }
    transferMenu.addItem(.separator())
    transferMenu.addItem(reveal)
    bind(file, "ui.new_query", "t") { self.current?.active?.newTab() }
    bind(file, "ui.open_sql_2", "o") { self.current?.openSQL() }
    bind(file, "ui.save_sql_2", "s") {
      if let edits = self.current?.tab?.gridEditing, edits.hasEdits || edits.saving {
        edits.commit()
      } else if let tab = self.current?.tab, tab.historyHasFocus {
        tab.saveHistory()
      } else {
        self.current?.saveSQL()
      }
    }
    bind(file, "ui.close_tab", "w") {
      if let w = self.current {
        w.active?.closeCurrent()
      } else {
        NSApp.keyWindow?.performClose(nil)
      }
    }
    bind(file, "ui.close_window", "w", [.command, .shift]) {
      self.current?.window?.performClose(nil)
    }
    let edit = submenu(L("ui.edit"))
    for (name, key, selector) in [
      (L("ui.undo"), "z", "undo:"), (L("ui.redo"), "Z", "redo:"), (L("ui.cut"), "x", "cut:"),
      (L("ui.copy"), "c", "copy:"), (L("ui.paste"), "v", "paste:"),
      (L("ui.select_all"), "a", "selectAll:"),
    ] {
      edit.addItem(withTitle: name, action: Selector(selector), keyEquivalent: key)
    }
    bind(edit, "ctx.copyWithNames", "c", [.command, .shift]) {
      self.current?.tab?.copyFromFocusedGrid(headers: true, whole: false)
    }
    bind(edit, "grid.copyWhole", "c", [.command, .control]) {
      self.current?.tab?.copyFromFocusedGrid(headers: false, whole: true)
    }
    bind(edit, "ui.find", "f") {
      self.current?.tab?.findInOutputOrEditor(next: false)
    }
    bind(edit, "ui.complete", ".", [.option]) { self.current?.tab?.editor.complete(nil) }
    let favorites = submenu(L("menu.favorites"))
    bind(favorites, "ui.query_favorites", "b", [.command, .shift]) { self.current?.favorites() }
    bind(favorites, "ui.query_history", "y", [.command, .option]) {
      self.current?.tab?.pickHistory()
    }
    let database = submenu(L("ui.database"))
    bind(database, "ui.connect") { self.connectionWindow?.connections() }
    bind(database, "ui.disconnect") { self.current?.disconnect() }
    bind(database, "ui.open_connection_in_new_window") {
      if let p = self.current?.active?.profile { self.makeWindow()?.open(p) }
    }
    bind(database, "ui.compare") { self.current?.splitCompare() }
    bind(database, "ui.compare_both_results") { self.current?.compare() }
    let table = submenu(L("menu.table"))
    bind(table, "ui.browse", "b", [.command, .option]) { self.current?.active?.browseSelection() }
    bind(table, "structure.open", "i", [.command, .option]) {
      self.current?.active?.showStructure()
    }
    bind(table, "structure.show") { self.current?.active?.showStructure(4) }
    bind(table, "structure.copy", "c", [.command, .option]) {
      self.current?.active?.copyDefinition()
    }
    table.addItem(.separator())
    bind(table, "ui.table_tools") { self.current?.active?.tableTools() }
    bind(table, "ui.edit_rows") { self.current?.tab?.editRows() }
    bind(table, "ui.import_csv") { self.current?.importCSV() }
    bind(table, "ui.export_results", "e", [.command, .shift]) { self.current?.tab?.exportRows() }
    let sql = submenu(L("ui.query_2"))
    bind(sql, "ui.run_selection_or_current", "r") { self.current?.tab?.run() }
    bind(sql, "ui.run_all_2", "r", [.command, .shift]) { self.current?.tab?.run(all: true) }
    bind(sql, "ui.stop", ".") { self.current?.tab?.stop() }
    bind(sql, "query.readStatus") { self.current?.tab?.checkExecutionStatus() }
    bind(sql, "ui.refresh", "r", [.command, .option]) { self.current?.active?.refresh() }
    bind(sql, "ui.explain_2", "e", [.command, .option]) { self.current?.tab?.run(explain: true) }
    bind(sql, "ui.format", "f", [.command, .shift]) { self.current?.formatSQL() }
    bind(sql, "ui.find_object", "p") {
      self.current?.active?.focusSearch(.combined)
    }
    bind(sql, "browser.findDatabase", "p", [.option, .command]) {
      self.current?.active?.focusSearch(.databases)
    }
    let view = submenu(L("ui.view"))
    for (i, name) in MainWindow.paneKeys.enumerated() {
      bind(view, name, String(i + 1), [.command, .shift]) {
        self.current?.togglePane(name)
      }
    }
    view.addItem(.separator())
    bind(view, "ui.compact_table") {
      Preferences.toggleCompact()
      if let settings = self.loadedSettings, settings.window?.isVisible == true, settings.page == 2 {
        settings.display(2)
      }
    }
    view.addItem(.separator())
    for (theme, key) in Preferences.themes {
      let item = CommandItem(L(key)) { [weak self] in
        Preferences.chooseTheme(theme)
        if let settings = self?.loadedSettings, settings.window?.isVisible == true, settings.page == 0 {
          settings.display(0)
        }
      }
      item.available = { [weak item] in
        item?.state = Preferences.theme == theme ? .on : .off
        return true
      }
      view.addItem(item)
    }
    let window = submenu(L("ui.window"))
    NSApp.windowsMenu = window
    addNumberedNavigation(window, connections: true)
    addNumberedNavigation(window, connections: false)
    let help = submenu(L("ui.help"))
    cmd(help, L("ui.user_guide")) {
      self.guide.showWindow(nil)
      self.guide.window?.makeKeyAndOrderFront(nil)
    }
    addWorkbenchMenus(
      file: file, edit: edit, favorites: favorites, database: database, table: table, sql: sql,
      view: view, window: window, help: help)
    NSApp.mainMenu = main
    Shortcuts.shared.install(main)
  }

}
var previewFolder: String? {
  #if SQLPIER_UI_TESTS
    guard ProcessInfo.processInfo.environment["SQLPIER_HOME"] != nil else { return nil }
    return ProcessInfo.processInfo.environment["SQLPIER_RENDER"]
  #else
    return nil
  #endif
}
#if SQLPIER_UI_TESTS
  if previewFolder != nil { runWindowFixtureIfRequested() }
#endif
let application = NSApplication.shared
let delegate = App()
#if SQLPIER_UI_TESTS
  if let fixture = ProcessInfo.processInfo.environment["SQLPIER_CATALOG_FIXTURE"],
    let folder = previewFolder
  {
    application.setActivationPolicy(.prohibited)
    delegate.checkCatalogFixture(fixture, folder)
    exit(0)
  }
#endif
application.delegate = delegate
application.setActivationPolicy(previewFolder == nil ? .regular : .accessory)
application.run()
