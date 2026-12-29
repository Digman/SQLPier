import AppKit
import UniformTypeIdentifiers

extension MainWindow {
  func actions() {
    actionsMenu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
  }

  func actionsMenu() -> NSMenu {
    let menu = NSMenu()
    func item(_ key: String, title: String? = nil, _ perform: @escaping () -> Void) {
      let button = CommandItem(title ?? L(key), perform)
      button.available = { [weak self] in self?.permits(key) == true }
      Shortcuts.shared.describe(button, as: key, contextual: true)
      menu.addItem(button)
    }
    item("ui.new_query") { self.active?.newTab() }
    item("ui.open_sql") { self.openSQL() }
    item("ui.save_sql", title: contextualSaveTitle) { self.saveCurrentPage() }
    item("ui.import_csv") { self.importCSV() }
    item("ui.export_results_2") { self.tab?.exportRows() }
    item("ui.query_history_2") { self.tab?.pickHistory() }
    item("ui.query_favorites") { self.favorites() }
    item("ui.table_tools_2") { self.active?.tableTools() }
    item("ui.compare_both_results") { self.compare() }
    item("command.palette") { CommandPalette().present(in: self) }
    menu.addItem(.separator())
    item("ui.move_connection_left") {
      if let w = self.active, let i = self.workspaces.firstIndex(where: { $0 === w }), i > 0 {
        self.workspaces.swapAt(i, i - 1)
        self.tabs()
      }
    }
    item("ui.open_connection_in_new_window") {
      if let ws = self.active {
        (NSApp.delegate as? App)?.makeWindow()?.open(ws.profile, binding: ws.connectionOwner)
      }
    }
    item("ui.disconnect") { self.disconnect() }
    return menu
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
    if !key.isEmpty { toolTip = ShortcutHints.text(name, [Chord(key, flags).label]) }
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
  static let mainZoomKey = "mainWindowZoomed"
  static let mainSizeKey = "mainWindowPreferredSize"
  lazy var savedMainWindow: WindowPlacement.State? = {
    guard previewFolder == nil, let value = Preferences.storage.string(forKey: Self.mainFrameKey)
    else { return nil }
    let frame = NSRectFromString(value)
    guard !frame.isEmpty else { return nil }
    return WindowPlacement.State(
      normalFrame: frame, preferredSize: Preferences.storage.string(forKey: Self.mainSizeKey).map(NSSizeFromString),
      zoomed: Preferences.storage.bool(forKey: Self.mainZoomKey))
  }()
  weak var lastWorkspace: MainWindow?
  lazy var statusMenu = StatusMenu(self)
  private var loadedSettings: Settings?
  func refreshVisibleSettings(_ page: Int) {
    guard let settings = loadedSettings, settings.window?.isVisible == true, settings.page == page
    else { return }
    settings.display(page)
  }

  func refreshVisibleAccess() {
    guard let settings = loadedSettings, settings.window?.isVisible == true,
      settings.page == 3, settings.subpage == 0, !settings.access.busy
    else { return }
    settings.access.load()
  }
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
  var pendingCloses = 0
  private var pendingCloseFailure: String?
  var desktopLeases = DesktopLeases()
  private(set) var terminating = false
  private var drain: (() -> Void)?
  func finishedClose(_ issue: String? = nil) {
    if terminating, let issue { pendingCloseFailure = issue }
    pendingCloses -= 1
    guard pendingCloses == 0 else { return }
    let next = drain
    drain = nil
    next?()
  }
  var monitor: Any?
  weak var recentSQL: NSMenu?
  let favoriteCommands = FavoriteCommands()
  let editorAssist = AssistCommands()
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
    #if SQLPIER_UPDATES
      SoftwareUpdates.shared.start()
    #endif
    installMenus()
    if previewFolder == nil { statusMenu.install(Preferences.menuBar) }
    #if SQLPIER_UI_TESTS
      let w = makeWindow()
    #else
      makeWindow()
    #endif
    monitor = NSEvent.addLocalMonitorForEvents(matching: ShiftGesture.events) { [weak self] event in
      if event.type == .keyDown, self?.loadedSettings?.captureKey(event) == true { return nil }
      guard let self else { return event }
      if event.type == .keyDown, self.routeViewShortcut(event) { return nil }
      guard let front = self.current else { return event }
      if event.type == .flagsChanged {
        guard event.window == nil || event.window === front.window, Preferences.doubleShift,
          !self.terminating, NSApp.modalWindow == nil, !front.workbench.isHidden,
          front.window?.attachedSheet == nil,
          (front.window?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else {
          front.shiftGesture = ShiftGesture()
          return event
        }
      }
      if front.shiftGesture.update(event.type, key: event.type == .flagsChanged ? event.keyCode : 0,
        flags: event.modifierFlags, time: event.timestamp) {
        if let focus = front.window?.firstResponder as? NSView { front.selectFocus(focus) }
        Shortcuts.shared.invoke("command.palette")
      }
      guard event.window === front.window else { return event }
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
        if backgroundTests && ProcessInfo.processInfo.environment["SQLPIER_LIFECYCLE_TEST"] == "1" {
          checkDesktopLifecycle()
          return
        }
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
    guard !terminating else { return .terminateLater }
    guard NSApp.modalWindow == nil else { return .terminateCancel }
    func settingsBusy() -> Bool {
      self.loadedSettings?.access.busy == true || self.loadedSettings?.restarting == true
        || self.loadedSettings?.window?.attachedSheet != nil
    }
    if settingsBusy() {
      notice(L(loadedSettings?.access.busy == true ? "access.saving" : "design.finish"))
      return .terminateCancel
    }
    let request = CloseRequest(quitting: windows)
    guard request.confirm(stillCurrent: { request.matches(self.windows) && !settingsBusy() }) else {
      return .terminateCancel
    }
    terminating = true
    pendingCloseFailure = nil
    let resumeBrowsers = windows.flatMap(\.workspaces).map { $0.pauseBrowserForQuit() }
    let tabs = windows.flatMap(\.workspaces).flatMap(\.tabs).compactMap { tab in
      DesktopSession(tab).map { ($0, tab) }
    }
    let wait = QuitWait()
    func cancelQuit() {
      self.terminating = false
      DesktopService.shared.resume()
      for resume in resumeBrowsers { resume() }
      sender.reply(toApplicationShouldTerminate: false)
      if self.windows.isEmpty && !self.statusMenu.enabled { self.restoreMainWindow() }
    }
    func invalidate(_ tab: QueryPane, unknown: Bool) {
      if unknown, let session = DesktopSession(tab) { self.desktopLeases.sessions.insert(session) }
      tab.closedSession = true
      tab.failed = true
      tab.statusUnknown = unknown
      tab.tableResult = false
      tab.job = ""
      tab.summary.stringValue = L(unknown ? "close.unconfirmed" : "ui.result_expired")
    }
    func timedOut(_ affected: [QueryPane]) {
      self.drain = nil
      for tab in affected { invalidate(tab, unknown: true) }
      cancelQuit()
      notice(L("ui.outcome_unknown_verify_state"), L("close.unconfirmed"))
    }
    // An independently started service may have sessions from other clients.
    // Release only this application's leases, leaving its server running.
    func closeBorrowedSessions(_ sessions: ArraySlice<DesktopSession>) {
      guard !wait.finished else { return }
      guard let session = sessions.first else {
        guard wait.complete() else { return }
        sender.reply(toApplicationShouldTerminate: true)
        return
      }
      let tab = tabs.first { $0.0 == session }?.1
      wait.arm { timedOut(tab.map { [$0] } ?? []) }
      RPC.send(session.close) { result in
        guard !wait.finished else { return }
        switch result {
        case .success:
          if let tab { invalidate(tab, unknown: false) }
          closeBorrowedSessions(sessions.dropFirst())
        case .failure(let e):
          guard wait.complete() else { return }
          if let tab, (e as? PierError)?.serverReply != true { invalidate(tab, unknown: true) }
          cancelQuit()
          notice(L("ui.outcome_unknown_verify_state"), e.localizedDescription)
        }
      }
    }
    func stopService() {
      guard !wait.finished else { return }
      var reviewed = self.desktopLeases
      reviewed.sessions.formUnion(tabs.map { $0.0 })
      wait.arm(seconds: 30) { timedOut(tabs.map { $0.1 }) }
      DesktopService.shared.stop(reviewed, cleanupIssue: self.pendingCloseFailure) { result in
        guard !wait.finished else { return }
        switch result {
        case .success(.stopped):
          guard wait.complete() else { return }
          sender.reply(toApplicationShouldTerminate: true)
        case .success(.borrowed(let reviewed)):
          closeBorrowedSessions(reviewed[...])
        case .success(.unconfirmed):
          guard wait.complete() else { return }
          timedOut(tabs.map { $0.1 })
        case .failure(let error):
          guard wait.complete() else { return }
          cancelQuit()
          notice(L("status.quitFailed"), error.localizedDescription)
        }
      }
    }
    if pendingCloses > 0 {
      wait.arm { timedOut([]) }
      drain = stopService
    } else {
      stopService()
    }
    return .terminateLater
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
