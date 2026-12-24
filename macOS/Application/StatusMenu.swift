import AppKit

/// The GUI owns the status item, never the background process or its connections.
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
    menu.items.last?.toolTip = L("status.exitHelp")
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
    command.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    if key == "status.collapse" {
      command.available = { [weak self] in
        self?.app?.windows.isEmpty == false && !NSApp.isHidden
      }
    }
    menu.addItem(command)
  }

  func install(_ show: Bool) {
    guard show != enabled else { return }
    if !show {
      setMenuBarOnly(false)
      if !menuBarOnly { removeItem() }
      return
    }
    enabled = true
    let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let mark =
      Bundle.main.url(forResource: "StatusMark", withExtension: "svg").flatMap(
        NSImage.init(contentsOf:))
      ?? NSImage(systemSymbolName: "cylinder.split.1x2", accessibilityDescription: "SQLPier")
    mark?.isTemplate = true
    mark?.size = NSSize(width: 18, height: 18)
    status.button?.image = mark
    status.button?.imageScaling = .scaleProportionallyDown
    status.button?.toolTip = "SQLPier"
    status.button?.setAccessibilityLabel(L("status.label"))
    status.menu = menu
    item = status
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

  func menuWillOpen(_ menu: NSMenu) { refresh() }

  static func serviceTitle(_ response: Object?) -> String {
    guard let response, let running = response["running"] as? Bool else {
      return L("status.unavailable")
    }
    if !running { return L("status.off") }
    let base = L("ui.mcp_service_running") + "  ·  " + response.str("version")
    guard response.flag("batchPermissions") else { return base }
    return base + "  ·  "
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
  private func activateInterface() {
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
    activateInterface()
    guard let target = preferredWorkspace ?? makeWindow(), let w = target.window else { return nil }
    if w.isMiniaturized { w.deminiaturize(nil) }
    w.makeKeyAndOrderFront(nil)
    w.attachedSheet?.makeKeyAndOrderFront(nil)
    return target
  }

  func presentSettings(_ page: Int) {
    activateInterface()
    if let sheet = (current ?? lastWorkspace)?.window?.attachedSheet {
      sheet.makeKeyAndOrderFront(nil)
      return
    }
    settings.present(page)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    if windows.isEmpty { statusMenu.setMenuBarOnly(true) }
    return false
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let target = preferredWorkspace { rememberWindow(target) }
    statusMenu.removeItem()
    if let monitor { NSEvent.removeMonitor(monitor) }
  }
}
