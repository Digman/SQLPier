#if SQLPIER_UI_TESTS
  import AppKit

  // Exercise both paths without changing the user's keyboard settings.
  private final class KeyboardNavigationApp: NSApplication {
    override var isFullKeyboardAccessEnabled: Bool { true }
  }

  func runWindowFixtureIfRequested() {
    guard let mode = ProcessInfo.processInfo.environment["SQLPIER_WINDOW_FIXTURE"] else { return }
    if mode == "engine-metadata" {
      verifyEngineMetadata()
      exit(0)
    }
    let app = mode == "controls" ? KeyboardNavigationApp.shared : NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let owner = App()
    app.delegate = owner
    if mode == "schema" || mode == "schema-save" {
      owner.checkSchemaConnection(saving: mode == "schema-save")
      exit(0)
    }
    if mode == "database-copy-engine" {
      owner.checkCopyEngine()
      exit(0)
    }
    owner.checkWindowInputs()
    exit(0)
  }

  private func waitForWindow(_ label: String, _ ready: () -> Bool) {
    let limit = Date().addingTimeInterval(6)
    while !ready() {
      if Date() > limit {
        print("Timed out", label)
        exit(93)
      }
      RunLoop.current.run(until: Date().addingTimeInterval(0.005))
    }
  }

  private func key(
    _ window: NSWindow, _ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags
  )
    -> NSEvent
  {
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: flags,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
      keyCode: code)!
  }

  private func focused(_ field: NSTextField, in window: NSWindow) -> Bool {
    field.currentEditor() != nil && window.firstResponder === field.currentEditor()
  }

  // Send keyboard events to the actual field editor, never to the system event queue.
  private func traverse(_ inputs: [NSTextField], in window: NSWindow) {
    for backwards in [false, true] {
      let fields = backwards ? Array(inputs.reversed()) : inputs
      precondition(window.makeFirstResponder(fields[0]) && focused(fields[0], in: window))
      let event = key(window, backwards ? "\u{19}" : "\t", 48, backwards ? .shift : [])
      for field in fields.dropFirst() {
        window.firstResponder?.keyDown(with: event)
        // Full Keyboard Access can include intervening controls.
        for _ in 0..<10 where !(window.firstResponder is NSTextView) {
          if backwards { window.selectPreviousKeyView(nil) } else { window.selectNextKeyView(nil) }
        }
        guard focused(field, in: window) else {
          print(
            "Focus mismatch", backwards, field.accessibilityLabel() ?? "?",
            String(describing: window.firstResponder))
          exit(94)
        }
      }
    }
  }

  private func checkPageLayout(_ form: ConnectionEditor) {
    let views = form.group.subviews.filter { !$0.isHidden }
    for (index, view) in views.enumerated() {
      precondition(form.group.bounds.contains(view.frame), "Control outside connection page")
      precondition(
        !views.dropFirst(index + 1).contains { $0.frame.intersects(view.frame) },
        "Overlapping controls on connection page")
      if let label = view as? NSTextField, !label.isEditable, label !== form.file {
        precondition(label.frame.height >= label.intrinsicContentSize.height)
        precondition(label.frame.width >= label.intrinsicContentSize.width, label.stringValue)
      }
    }
    if form.page == 1 {
      let titles = form.group.subviews.compactMap { $0 as? NSTextField }
      let badge = titles.first {
        $0.stringValue == L(form.mysql ? "catalog.recommended" : "catalog.default")
      }!
      let radio = form.modeButtons[0]
      let gap = badge.frame.minX - radio.frame.maxX
      precondition((4...10).contains(gap) && abs(badge.frame.midY - radio.frame.midY) <= 1)
      let frames = form.pageButtons.map(\.frame)
      for i in [1, 0] {
        form.modeButtons[i].performClick(nil)
        precondition(
          form.values().str("mode") == loadingModes[i] && frames == form.pageButtons.map(\.frame))
      }
    }
  }

  private func checkCertificateInput(_ draft: ConnectionEditor, in window: NSWindow) {
    let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SQLPIER_HOME"]!)
    let first = folder.appendingPathComponent("测试 CA.pem")
    let other = folder.appendingPathComponent("ca-bundle")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    func drop(_ files: [URL]) -> Bool {
      let items = files.map { file in
        let item = NSPasteboardItem()
        precondition(item.setString(file.absoluteString, forType: .fileURL))
        return item
      }
      return draft.ca.acceptDrop(from: items)
    }

    draft.select(2)
    checkPageLayout(draft)
    precondition(!draft.ca.isEnabled && !draft.caBrowse.isEnabled && !drop([first]))
    draft.tls.performClick(nil)
    precondition(draft.ca.isEnabled && draft.caBrowse.isEnabled && draft.values().flag("tls"))
    precondition(draft.caBrowse.accessibilityLabel() == L("connection.chooseCA"))
    var selection: ((URL) -> Void)?
    draft.chooseCertificateFile = { dialog, parent, select in
      precondition(parent === window && dialog.message == L("connection.chooseCA"))
      precondition(
        dialog.canChooseFiles && !dialog.canChooseDirectories && !dialog.allowsMultipleSelection)
      precondition(!dialog.isVisible)
      selection = select
    }
    draft.caBrowse.performClick(nil)
    precondition(selection != nil && draft.ca.stringValue.isEmpty)
    selection?(first)
    precondition(draft.values().str("ca") == first.path && draft.ca.toolTip == first.path)
    draft.caBrowse.performClick(nil)
    selection = nil  // The panel returns without a URL on cancel.
    precondition(draft.ca.stringValue == first.path)
    precondition(!drop([first, other]) && !drop([folder]))
    precondition(!drop([URL(string: "https://example.invalid/ca.pem")!]))
    precondition(!drop([URL(string: "file://example.invalid" + other.path)!]))
    precondition(!drop([folder.appendingPathComponent("missing.pem")]))
    precondition(
      draft.ca.stringValue == first.path
        && draft.ca.accessibilityHelp() == L("connection.invalidCAFile"))

    precondition(window.makeFirstResponder(draft.ca))
    let editor = draft.ca.currentEditor() as! NSTextView
    precondition(
      editor.registeredDraggedTypes.isEmpty && draft.ca.registeredDraggedTypes.contains(.fileURL))
    board.clearContents()
    precondition(board.setString(other.path, forType: .string))
    editor.selectAll(nil)
    precondition(editor.readSelection(from: board, type: .string))
    precondition(draft.values().str("ca") == other.path && draft.ca.toolTip == other.path)
    precondition(draft.ca.accessibilityHelp() == L("connection.caHint"))
    precondition(drop([first]) && editor.string == first.path)
    precondition(window.makeFirstResponder(draft.ssh))
    precondition(drop([other]) && draft.values().str("ca") == other.path)
    for saving in [true, false] {
      draft.saving = saving
      draft.testing = !saving
      draft.update("")
      precondition(!draft.caBrowse.isEnabled && !drop([first]))
    }
    draft.saving = false
    draft.testing = false
    draft.update("")
    draft.caBrowse.performClick(nil)
    precondition(selection != nil)
    draft.select(0)
    precondition(draft.tls.state == .on)
    draft.tls.performClick(nil)
    selection?(first)
    precondition(draft.ca.stringValue == other.path && draft.values().str("ca").isEmpty)
    draft.tls.performClick(nil)
    draft.select(2)
    precondition(draft.values().str("ca") == other.path && draft.caBrowse.isEnabled)
    draft.user.stringValue = "example"
    draft.ssh.stringValue = "example@host"
    draft.check()
    precondition(
      !draft.testing && draft.status.stringValue == L("ui.use_direct_tls_or_ssh_separately"))
    draft.ssh.stringValue = ""
    draft.user.stringValue = ""
    draft.update("")
    print("Connection pages and CA input OK")
  }

  private func checkConnectionTraversal(_ manager: Connections) {
    manager.checkHeaderLayout()
    let host = manager.hostWindow
    let draft = manager.editor!
    precondition(focused(draft.user, in: host))
    let fields = [draft.name, draft.host, draft.port, draft.user, draft.password, draft.database]
    checkPageLayout(draft)
    traverse(fields, in: host)
    checkCertificateInput(draft, in: host)
    traverse([draft.ca, draft.ssh], in: host)
    draft.tls.state = .off
    draft.toggleTLS()
    precondition(!draft.ca.isEnabled && draft.ssh.previousValidKeyView !== draft.ca)
    draft.select(1)
    checkPageLayout(draft)
    precondition(fields.allSatisfy { $0.window == nil } && draft.ssh.window == nil)
    draft.select(0)
    traverse(fields, in: host)

    let profile: Object = [
      "id": "saved", "name": "Saved", "host": "localhost", "port": 3306,
      "user": "example", "environment": "Local", "mode": "Auto", "tls": true,
    ]
    manager.showEditor(profile, path: "")
    let edit = manager.editor!
    precondition(draft.dismissed && !edit.password.isEnabled && edit.remember.window === host)
    checkPageLayout(edit)
    edit.select(2)
    checkPageLayout(edit)
    precondition(edit.remember.window == nil)
    precondition(edit.tls.state == .on && edit.ca.isEnabled)
    var lateSelection: ((URL) -> Void)?
    edit.chooseCertificateFile = { _, _, select in lateSelection = select }
    edit.caBrowse.performClick(nil)
    precondition(lateSelection != nil)
    edit.select(0)
    traverse([edit.name, edit.host, edit.port, edit.user, edit.database], in: host)
    edit.keep.state = .off
    edit.toggleTLS()
    traverse([edit.user, edit.password, edit.database], in: host)
    edit.keep.state = .on
    edit.toggleTLS()
    edit.select(2)
    precondition(!edit.dirty)
    manager.duplicate(profile)
    let copy = manager.editor!
    lateSelection?(URL(fileURLWithPath: draft.ca.stringValue))
    precondition(edit.dismissed && edit.ca.stringValue.isEmpty && copy.ca.stringValue.isEmpty)
    precondition(copy.isCopy && focused(copy.name, in: host))
    traverse([copy.name, copy.host, copy.port, copy.user, copy.password, copy.database], in: host)
    manager.showEditor(nil, path: "example.sqlite")
    let sqlite = manager.editor!
    precondition(!sqlite.mysql && sqlite.host.window == nil && copy.user.window == nil)
    checkPageLayout(sqlite)
    sqlite.select(1)
    checkPageLayout(sqlite)
    precondition(sqlite.pageButtons.count == 2 && sqlite.ca.window == nil)
    sqlite.select(0)
    precondition(host.makeFirstResponder(sqlite.name))
    host.firstResponder?.keyDown(with: key(host, "\t", 48, []))
    precondition(!focused(sqlite.name, in: host))
    print(manager.embedded ? "Embedded" : "Sheet", "field traversal OK")
  }

  extension App {
    /// Only tests/window_inputs.py starts this fixture with a private helper.
    fileprivate func checkWindowInputs() {
      setbuf(stdout, nil)
      guard backgroundTests, let home = ProcessInfo.processInfo.environment["SQLPIER_HOME"],
        URL(fileURLWithPath: home).lastPathComponent.hasPrefix("pier-window-"),
        Bundle.main.bundleIdentifier == "app.sqlpier.desktop.uitests",
        NSApp.activationPolicy() == .prohibited
      else { exit(91) }
      installMenus()
      precondition(windows.isEmpty && !terminating)
      precondition(!NSApp.windows.contains { $0.windowController is Settings })
      if ProcessInfo.processInfo.environment["SQLPIER_WINDOW_FIXTURE"] == "database-copy" {
        checkDatabaseCopy(home)
        print("Window inputs OK", Language.current.locale)
        return
      }
      if ProcessInfo.processInfo.environment["SQLPIER_WINDOW_FIXTURE"] == "library" {
        let owner = makeWindow()!
        waitForWindow("library startup") { !owner.loadingStart }
        ConnectionTransferSheet.checkConnectionTransfer(owner,home,app:self)
        print("Window inputs OK",Language.current.locale)
        return
      }
      let keys = Shortcuts.shared
      for (id, chord) in [
        ("ui.new_window", "⌘N"), ("ui.connect", "⌘K"),
        ("profiles.add", "⇧⌘K"), ("menu.same", "⇧⌘N"),
      ] {
        precondition(keys.primary(id) == chord, id)
      }
      precondition(keys.change("profiles.add", Chord("n", .command)) != nil)
      precondition(keys.change("profiles.add", Shortcuts.clear) == nil)
      precondition(keys.primary("profiles.add").isEmpty)
      precondition(keys.change("profiles.add", nil) == nil)

      let owner = makeWindow()!
      let window = owner.window!
      let visible = window.screen!.visibleFrame
      let layout = WindowPlacement(visible: visible)
      precondition(window.frame == visible, "initial frame \(window.frame)")
      let normal = layout.restored(nil)
      precondition(layout.fit(owner.placement!.normalFrame) == normal)
      func press(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = .command) {
        let target = preferredWorkspace!.window!
        let event = key(target.attachedSheet ?? target, text, code, flags)
        precondition(NSApp.mainMenu?.performKeyEquivalent(with: event) == true, text)
      }
      precondition(owner.loadingStart)
      press("k", 40)
      press("K", 40, [.command, .shift])
      waitForWindow("startup") { !owner.loadingStart }
      guard let manager = owner.embedded, let draft = manager.editor else { exit(92) }
      precondition(draft.original == nil && draft.mysql && focused(draft.user, in: window))
      precondition(manager.mysql.toolTip?.hasSuffix("⇧⌘K") == true)
      let alternate = Chord.function(16, .option)
      precondition(keys.change("profiles.add", alternate) == nil)
      precondition(manager.mysql.toolTip?.hasSuffix(alternate.label) == true)
      precondition(keys.change("profiles.add", nil) == nil)
      press("k", 40)
      precondition(focused(manager.search, in: window))
      let folder = manager.library.create("Group", under: "")!
      manager.pendingFolder = folder
      press("K", 40, [.command, .shift])
      precondition(manager.editor !== draft && manager.pendingFolder == folder)
      let form = manager.editor!
      form.user.stringValue = "draft"
      respondToAlert(false)
      press("K", 40, [.command, .shift])
      precondition(manager.editor === form && form.user.stringValue == "draft")
      form.user.stringValue = ""
      form.pendingSave = true
      let newItem =
        NSApp.mainMenu!.items.compactMap(\.submenu).flatMap(\.items).first {
          $0.identifier?.rawValue == "profiles.add"
        } as! CommandItem
      precondition(!newItem.validateMenuItem(newItem))
      _ = NSApp.mainMenu!.performKeyEquivalent(with: key(window, "K", 40, [.command, .shift]))
      form.pendingSave = false
      precondition(manager.editor === form)
      form.testing = true
      precondition(!newItem.validateMenuItem(newItem))
      form.testing = false
      precondition(newItem.validateMenuItem(newItem))
      window.makeFirstResponder(form.user)
      print("Connection menu, pending request, shortcut settings, draft guards OK")
      print("Full keyboard access", NSApp.isFullKeyboardAccessEnabled)
      checkConnectionTraversal(manager)

      let expected = layout.next(after: normal, occupied: [window.frame])
      press("n", 45)
      guard windows.count == 2, let second = windows.last, let other = second.window else {
        exit(95)
      }
      precondition(other.frame == expected && other.screen === window.screen)
      second.connectionForm("")
      second.connections()
      waitForWindow("second window") { !second.loadingStart }
      precondition(second.embedded != nil && owner.embedded === manager)
      other.setContentSize(layout.minimum)
      second.connectionForm("")
      checkConnectionTraversal(second.embedded!)
      other.close()
      precondition(windows.count == 1 && savedMainWindow == nil)
      window.animationBehavior = .none
      if let otherScreen = NSScreen.screens.first(where: { $0 !== window.screen }) {
        let target = otherScreen.visibleFrame
        window.setFrameOrigin(target.origin)
        waitForWindow("zoom follows display") { window.frame == target }
        let moved = owner.placement!
        precondition(moved.zoomed && moved.preferredSize == WindowPlacement.initialSize)
        precondition(moved.normalFrame == WindowPlacement(visible: target).restored(nil))
        window.setFrameOrigin(visible.origin)
        waitForWindow("zoom returns to display") { window.frame == visible }
      }
      if normal != visible {
        window.zoom(nil)
        waitForWindow("restore initial zoom") { window.frame == normal }
      }
      let manual = layout.fit(visible.insetBy(dx: 0, dy: 5))
      window.setFrame(manual, display: false)
      if manual != visible {
        precondition(owner.placement == .init(normalFrame: manual, zoomed: false))
      }
      let saved = layout.fit(visible.insetBy(dx: 40, dy: 30))
      window.setFrame(saved, display: false)
      if !window.isZoomed {
        window.zoom(nil)
        waitForWindow("zoom") { window.frame == visible }
        precondition(owner.placement == .init(normalFrame: saved, zoomed: true))
        window.close()
        precondition(windows.isEmpty && savedMainWindow == .init(normalFrame: saved, zoomed: true))
        let restored = makeWindow()!
        let reopened = restored.window!
        precondition(reopened.frame == visible)
        restored.connectionForm("")
        waitForWindow("reopen zoomed") { !restored.loadingStart }
        reopened.animationBehavior = .none
        reopened.zoom(nil)
        waitForWindow("restore saved size") { reopened.frame == saved }
        reopened.close()
      } else {
        window.close()
      }
      let third = makeWindow()!
      let parent = third.window!
      precondition(parent.frame == saved)
      third.connectionForm("")
      waitForWindow("restored window") { !third.loadingStart }
      print("First window filled, cascaded, zoomed and restored", saved)

      let workspace = Workspace(
        ["id": "local", "sqlite": "example.sqlite"], owner: third, restore: true)
      third.workspaces = [workspace]
      third.displayWorkspace()
      press("K", 40, [.command, .shift])
      guard let chooser = third.chooser, let panel = parent.attachedSheet else { exit(96) }
      precondition(connectionTarget(for: panel) === third && panel === chooser.panel)
      let initial = chooser.editor!
      RunLoop.current.run(until: Date().addingTimeInterval(0.35))
      precondition(focused(initial.user, in: panel), "sheet focus after presentation")
      press("k", 40)
      precondition(focused(chooser.search, in: panel))
      press("K", 40, [.command, .shift])
      precondition(chooser.editor !== initial && third.chooser === chooser)
      checkConnectionTraversal(chooser)
      chooser.finish(nil)
      waitForWindow("end sheet") { parent.attachedSheet == nil }
      let unrelated = NSPanel()
      unrelated.alphaValue = 0
      unrelated.ignoresMouseEvents = true
      parent.beginSheet(unrelated)
      precondition(connectionTarget(for: unrelated) == nil)
      third.connectionForm("")
      precondition(parent.attachedSheet === unrelated && chooser.editor == nil)
      parent.endSheet(unrelated)
      precondition(!NSApp.isActive && !terminating)
      precondition(!NSApp.windows.contains { $0.windowController is Settings })
      print("Window inputs OK", Language.current.locale)
    }
  }
#endif
