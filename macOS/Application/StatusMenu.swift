import AppKit

extension NSWindow {
  /// Keep the existing responder (including an in-progress field editor)
  /// when a hidden window owns one or more nested sheets.
  func presentWithSheets() {
    if isMiniaturized { deminiaturize(nil) }
    var front: NSWindow = self
    while let sheet = front.attachedSheet {
      front.orderFront(nil)
      front = sheet
    }
    front.makeKeyAndOrderFront(nil)
  }
}

/// The menu item keeps the desktop application reachable without a workspace.
final class StatusMenu: NSObject, NSMenuDelegate {
  weak var app: App?
  private(set) var item: NSStatusItem?
  let menu = NSMenu(title: "SQLPier")
  let service = NSMenuItem(title: L("status.wait"), action: nil, keyEquivalent: "")
  private(set) var probing = false
  private(set) var enabled = false
  private(set) var menuBarOnly = false
  private var generation = 0

  init(_ app: App) {
    self.app = app
    super.init()
    menu.delegate = self
    service.isEnabled = false
    menu.addItem(service)
    menu.addItem(.separator())
    entry("status.restore", "macwindow") { _ = $0.restoreMainWindow() }
    entry("status.collapse", "menubar.arrow.up.rectangle") { $0.hideToMenuBar() }
    entry("ui.new_window", "plus.rectangle") { app in
      app.activateInterface()
      app.makeWindow()
    }
    entry("status.connections", "server.rack") { app in
      guard let controller = app.restoreMainWindow(), controller.window?.attachedSheet == nil else {
        return
      }
      controller.connections()
    }
    menu.addItem(.separator())
    entry("status.settings", "point.3.connected.trianglepath.dotted") { app in
      app.presentSettings(3)
    }
    entry("settings.title", "gearshape") { app in app.presentSettings(0) }
    menu.addItem(.separator())
    entry("status.exit", "power") { _ in NSApp.terminate(nil) }
    menu.items.last?.useHint("q", .command, title: L("status.exitHelp"))
  }

  private func entry(_ key: String, _ symbol: String, action: @escaping (App) -> Void) {
    let command = CommandItem(L(key)) { [weak self] in
      guard let app = self?.app else { return }
      if let modal = NSApp.modalWindow {
        modal.makeKeyAndOrderFront(nil)
        return
      }
      action(app)
    }
    command.identifier = .init(key)
    if key == "settings.title" { command.useHint(",", .command) }
    command.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    menu.addItem(command)
  }

  func install(_ show: Bool) {
    guard show != enabled else { return }
    if !show {
      if let app, !app.terminating, menuBarOnly || app.windows.isEmpty || NSApp.isHidden {
        app.restoreMainWindow()
      }
      setMenuBarOnly(false)
      if !menuBarOnly { removeItem() }
      return
    }
    let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    guard let button = status.button else {
      NSStatusBar.system.removeStatusItem(status)
      return
    }
    let mark =
      Bundle.main.url(forResource: "StatusMark", withExtension: "svg").flatMap(
        NSImage.init(contentsOf:))
      ?? NSImage(systemSymbolName: "cylinder.split.1x2", accessibilityDescription: "SQLPier")
    mark?.isTemplate = true
    mark?.size = NSSize(width: 18, height: 18)
    button.image = mark
    if mark == nil { button.title = "SQLPier"; status.length = NSStatusItem.variableLength }
    button.imageScaling = .scaleProportionallyDown
    button.toolTip = "SQLPier"
    button.setAccessibilityLabel(L("status.label"))
    status.menu = menu
    item = status
    enabled = true
  }

  fileprivate func removeItem() {
    generation += 1
    probing = false
    enabled = false
    if let item { NSStatusBar.system.removeStatusItem(item) }
    item = nil
  }

  func setMenuBarOnly(_ value: Bool) {
    guard value != menuBarOnly, !value || item?.button != nil else { return }
    // Offscreen previews must never put a second SQLPier icon in the user's Dock.
    guard previewFolder != nil || NSApp.setActivationPolicy(value ? .accessory : .regular)
    else { return }
    menuBarOnly = value
  }

  func menuWillOpen(_ menu: NSMenu) {
    let canHide = app?.preferredWorkspace?.window?.isVisible == true
      && (NSApp.isActive || previewFolder != nil) && !NSApp.isHidden && !menuBarOnly
    for item in menu.items {
      switch item.identifier?.rawValue {
      case "status.connections": Shortcuts.shared.describe(item, as: "ui.connect", contextual: true)
      case "ui.new_window": Shortcuts.shared.describe(item, as: "ui.new_window", contextual: true)
      case "status.collapse": item.isHidden = !canHide
      case "status.restore": item.isHidden = canHide
      default: break
      }
    }
    refresh()
  }

  static func serviceTitle(_ response: Object?) -> String {
    guard let response, let running = response["running"] as? Bool else {
      return L("status.unavailable")
    }
    if !running { return L("status.off") }
    if response.str("mode") == "cli" { return L("status.cliOnly") }
    let external = response.num("desktopOwner") != Int(getpid())
    let base = L("ui.mcp_service_running") + " · " + response.str("version")
      + (external ? " · " + L("status.external") : "")
    guard response.flag("batchPermissions") else { return base }
    return base + " · "
      + L(
        "access.summary",
        [
          "on": String(response.num("sharedCount")),
          "locked": String(response.num("lockedSharedCount")),
        ])
  }

  func refresh() {
    guard enabled, !probing else { return }
    let ticket = generation
    probing = true
    service.title = L("status.wait")
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let result = try? RPC.call(["op": "status"]) as? Object
      // The tracking loop runs while the menu is open. Dispatching only to
      // the ordinary main queue would delay the update until after selection.
      RunLoop.main.perform(inModes: [.default, .common, .eventTracking]) { [weak self] in
        guard let self, self.generation == ticket else { return }
        self.probing = false
        self.service.title = Self.serviceTitle(result)
      }
    }
  }
}

extension App {
  fileprivate func activateInterface() {
    statusMenu.setMenuBarOnly(false)
    #if SQLPIER_UI_TESTS
      if previewFolder != nil && backgroundTests {
        NSApp.unhideWithoutActivation()
        return
      }
    #endif
    NSApp.unhide(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
  func hideToMenuBar() {
    guard statusMenu.item?.button != nil, NSApp.modalWindow == nil else { return }
    if let current { lastWorkspace = current }
    NSApp.hide(nil)
    if NSApp.isHidden { statusMenu.setMenuBarOnly(true) }
  }

  func applicationWillUnhide(_ notification: Notification) {
    statusMenu.setMenuBarOnly(false)
  }

  @discardableResult
  func restoreMainWindow() -> MainWindow? {
    let preferred = preferredWorkspace
    activateInterface()
    guard let target = preferred ?? preferredWorkspace ?? makeWindow(), let w = target.window else {
      return nil
    }
    w.presentWithSheets()
    return target
  }

  func presentSettings(_ page: Int) {
    activateInterface()
    if let owner = (current ?? lastWorkspace)?.window, owner.attachedSheet != nil {
      owner.presentWithSheets()
      return
    }
    settings.present(page)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    guard !terminating, windows.isEmpty else { return false }
    guard statusMenu.enabled else { return true }
    statusMenu.setMenuBarOnly(true)
    return false
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let target = preferredWorkspace { rememberWindow(target) }
    // 只有后台确认退出后才能释放草稿；失败时主窗口和分离工具仍可继续使用。
    for window in windows { window.toolsOpen.forEach { $0.closeReviewed() } }
    statusMenu.removeItem()
    if let monitor { NSEvent.removeMonitor(monitor) }
  }
}
