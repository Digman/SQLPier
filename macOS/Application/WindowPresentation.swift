import AppKit

/// 旧 SDK 链接时，标题栏附件可能跨到工具栏行。切换外观后两者的前后顺序可能改变。
final class ConnectionTitlebar: NSView {
  private func isInFront(of view: NSView) -> Bool {
    guard let common = ancestorShared(with: view) else { return false }
    for child in common.subviews.reversed() {
      if view.isDescendant(of: child) { return false }
      if isDescendant(of: child) { return true }
    }
    return false
  }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    guard hit === self, let items = window?.toolbar?.visibleItems else { return hit }
    for item in items {
      guard let view = item.view, let parent = view.superview,
        !view.isHiddenOrHasHiddenAncestor, view.alphaValue > 0.01
      else { continue }
      let pointInParent = parent.convert(point, from: superview)
      // AppKit 转发滚轮和光标事件时会查找后方视图。返回前方控件会把事件送回原处。
      guard view.frame.contains(pointInParent), isInFront(of: view) else { continue }
      if let control = view.hitTest(pointInParent) { return control }
    }
    return hit
  }
}

extension MainWindow {
  var hasSavedProfiles: Bool { profiles.contains { $0.str("id") != "demo" } }

  func installStartControls() {
    let button = Button("", "slider.horizontal.3", tip: L("settings.title")) {
      (NSApp.delegate as? App)?.presentSettings(0)
    }
    button.showTip(ShortcutHints.text(L("settings.title"), [Chord(",", .command).label]))
    button.box(0, 0, 32, 30)
    button.iconSize = 16
    button.contentTintColor = Design.glyph
    settingsAccessory.layoutAttribute = .trailing
    settingsAccessory.view = button
  }

  func loadStart() {
    guard !loadingStart, workspaces.isEmpty else { return }
    loadingStart = true
    displayStart().setStatus(L("start.loading"))
    let showFailure: (Error) -> Void = { [weak self] error in
      guard let self else { return }
      self.loadingStart = false
      self.pendingConnection = nil
      self.startPage?.setStatus(error.localizedDescription, error: true)
    }
    reloadProfiles(onError: showFailure) { [weak self] in
      guard let self else { return }
      self.loadingStart = false
      let request = self.pendingConnection
      self.pendingConnection = nil
      if let request {
        switch request {
        case .browse: self.chooseConnection()
        case .create(let path): self.connectionForm(path)
        case .transfer(let action):
          self.displayHome()
          self.transfer(action)
        case .revealLibrary:
          self.displayHome()
          self.directory.reveal()
        }
        return
      }
      guard self.workspaces.isEmpty else { return }
      #if SQLPIER_UI_TESTS
        let fixture = ProcessInfo.processInfo.environment["SQLPIER_WINDOW_FIXTURE"]
        if previewFolder != nil && (App.layoutReview || fixture == "library" || fixture == "schema") {
          self.displayHome()
          return
        }
      #endif
      if Preferences.sample || previewFolder != nil,
        self.profiles.contains(where: { $0.str("id") == "demo" })
      {
        self.openSample()
      } else {
        self.displayHome()
      }
    }
  }

  func openSample() {
    guard let demo = profiles.first(where: { $0.str("id") == "demo" }),
      embedded?.canSwitch() != false
    else { return }
    open(demo)
  }

  func browseSQLite() {
    guard let window, window.attachedSheet == nil, let page = startPage, page.ready else { return }
    page.chooseSQLiteFile(window) { [weak self, weak page] url in
      // The open panel may still be attached while it delivers the URL.
      // Update its owning page directly instead of trying to present a new sheet.
      guard let self, let page, self.startPage === page, page.ready, self.workspaces.isEmpty
      else { return }
      self.displayConnections()
      self.embedded?.newProfile(url.path)
    }
  }

  private func removeAccessory(_ accessory: NSTitlebarAccessoryViewController) {
    guard let window,
      let i = window.titlebarAccessoryViewControllers.firstIndex(where: {
        $0 === accessory
      })
    else { return }
    window.removeTitlebarAccessoryViewController(at: i)
  }

  private func removeManager() {
    embedded?.clearEditor()
    embedded?.root.removeFromSuperview()
    embedded = nil
  }

  private func prepareHome() {
    guard let window else { return }
    workbench.isHidden = true
    root.fill = Design.canvas
    root.needsDisplay = true
    window.toolbar = nil
    removeAccessory(titleTabs)
    window.titleVisibility = .hidden
    window.title = "SQLPier"
    if !window.titlebarAccessoryViewControllers.contains(where: { $0 === settingsAccessory }) {
      window.addTitlebarAccessoryViewController(settingsAccessory)
    }
  }

  func displayHome() {
    guard workspaces.isEmpty else { return }
    if hasSavedProfiles || !directory.issue.isEmpty || !directory.folders.folders.isEmpty {
      displayConnections()
    } else {
      let page = displayStart()
      page.setStatus()
      window?.makeFirstResponder(page.firstAction)
    }
  }

  private func displayStart() -> StartPage {
    removeManager()
    prepareHome()
    if let startPage { return startPage }
    let page = StartPage(owner: self)
    startPage = page
    page.frame = root.bounds
    page.autoresizingMask = [.width, .height]
    root.addSubview(page)
    return page
  }

  func displayConnections(_ selectedID: String? = nil) {
    guard workspaces.isEmpty else { return }
    startPage?.removeFromSuperview()
    startPage = nil
    removeManager()
    prepareHome()
    let list = Connections(profiles, owner: self, selectedID: selectedID, embedded: true)
    embedded = list
    list.root.frame = root.bounds
    list.root.autoresizingMask = [.width, .height]
    root.addSubview(list.root)
    window?.recalculateKeyViewLoop()
    window?.makeFirstResponder(list.table)
  }

  func displayWorkspace() {
    guard let window, workbench.isHidden else { return }
    removeManager()
    startPage?.removeFromSuperview()
    startPage = nil
    removeAccessory(settingsAccessory)
    window.titleVisibility = .hidden
    root.fill = Design.chrome
    root.needsDisplay = true
    if #available(macOS 27, *) {
      window.addTitlebarAccessoryViewController(titleTabs)
    }
    window.toolbar = nativeBar
    workbench.isHidden = false
    root.layoutSubtreeIfNeeded()
    resize()
  }

  @discardableResult func layoutConnectionBand() -> CGFloat {
    let w = workbench.bounds.width
    if #available(macOS 27, *) {
      let available = max(100, w - 210)
      let width = min(available, max(54, strip.documentView?.frame.width ?? 0) + 8)
      if titleTabs.view.frame.width != width { titleTabs.view.frame.size.width = width }
      layoutTitleTabs()
      return 0
    }
    tabBand.box(0, workbench.bounds.height - connectionBarHeight, w, connectionBarHeight)
    layoutTitleTabs()
    return connectionBarHeight
  }

  func layoutTitleTabs() {
    let h = tabBand.bounds.height
    strip.box(
      4, max(0, floor((h - strip.itemHeight) / 2)), tabBand.bounds.width - 8,
      min(h, strip.itemHeight))
  }
}
