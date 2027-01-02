#if SQLPIER_UI_TESTS
  import AppKit
  import LocalAuthentication

  /// 用原生按钮走完 AppKit 的默认转发。重复收到事件时停止，避免回归测试耗尽主线程栈。
  private final class TitlebarEventProbe: NSButton {
    private var wheels = 0
    private var cursors = 0

    override func scrollWheel(with event: NSEvent) {
      wheels += 1
      if wheels == 1 { super.scrollWheel(with: event) }
    }

    override func cursorUpdate(with event: NSEvent) {
      cursors += 1
      if cursors == 1 { super.cursorUpdate(with: event) }
    }

    func check(in item: NSView, frame: NSView) {
      item.addSubview(self)
      defer { removeFromSuperview() }
      let window = item.window!
      let focus = window.firstResponder
      let center = NSPoint(x: bounds.midX, y: bounds.midY)
      precondition(frame.hitTest(convert(center, to: frame)) === self)
      let point = convert(center, to: nil)
      let wheel = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -12, wheel2: 0, wheel3: 0)!
      // 直接交给窗口的 CGEvent 没有关联窗口，按窗口内坐标翻转 Y 轴。
      wheel.location = CGPoint(x: point.x, y: NSScreen.screens[0].frame.maxY - point.y)
      window.sendEvent(NSEvent(cgEvent: wheel)!)
      cursorUpdate(with: NSEvent.enterExitEvent(
        with: .cursorUpdate, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!)
      guard wheels == 1, cursors == 1, window.firstResponder === focus else {
        print("Titlebar events: wheel", wheels, "cursor", cursors, "focus preserved", window.firstResponder === focus)
        exit(204)
      }
    }
  }

  extension Connections {
    func checkHeaderLayout() {
      let heading = L(embedded ? "start.connections" : "ui.saved_connections")
      guard let title = side.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == heading })
      else { preconditionFailure("Missing connection heading") }
      precondition(title.cell!.cellSize.width <= title.frame.width)
      let actions = embedded ? [warning, transfer, folderButton, mysql] : [warning, folderButton, copyButton, manage]
      var edge = title.frame.maxX
      for action in actions {
        precondition(edge < action.frame.minX && action.frame.midY == title.frame.midY)
        precondition(side.bounds.contains(action.frame))
        edge = action.frame.maxX
      }
    }
  }

  extension App {
    static var layoutReview: Bool {
      ProcessInfo.processInfo.environment["SQLPIER_LAYOUT_REVIEW"] == "1"
        && ProcessInfo.processInfo.environment["SQLPIER_HOME"]?.hasPrefix("/tmp/sqlpier-visual.")
          == true
    }

    private func settle(_ w: MainWindow) {
      for _ in 0..<3 {
        w.window?.contentView?.superview?.layoutSubtreeIfNeeded()
        w.resize()
        w.active?.layoutPanels()
        w.tab?.layoutRegions()
      }
      w.root.displayIfNeeded()
    }

    func prepareSnapshot(_ w: MainWindow, _ style: NSAppearance.Name) {
      guard let window = w.window else { exit(172) }
      NSApp.appearance = NSAppearance(named: style)
      window.appearance = NSApp.appearance
      window.displayIfNeeded()
      RunLoop.current.run(until: Date().addingTimeInterval(0.06))
      settle(w)
    }

    private func checkTitleHit(_ w: MainWindow, frame: NSView) {
      guard let window = w.window, window.styleMask.contains(.resizable),
        !window.titlebarAppearsTransparent,
        window.standardWindowButton(.zoomButton)?.isEnabled == true
      else { exit(194) }
      let point = NSPoint(x: frame.bounds.maxX - 98, y: frame.bounds.maxY - 14)
      guard let hit = frame.hitTest(point), hit !== w.root, !hit.isDescendant(of: w.root),
        hit.mouseDownCanMoveWindow
      else {
        print("Title area lost", point, String(describing: frame.hitTest(point)))
        exit(195)
      }
      if w.workbench.isHidden {
        let settings = w.settingsAccessory.view
        let center = NSPoint(x: settings.bounds.midX, y: settings.bounds.midY)
        let location = settings.convert(center, to: frame)
        guard let target = frame.hitTest(location),
          target === settings || target.isDescendant(of: settings)
        else {
          print("Settings button obscured", location, String(describing: frame.hitTest(location)))
          exit(201)
        }
      }
      if !w.workbench.isHidden {
        guard let tabs = w.strip.documentView else { preconditionFailure("Missing connection tabs") }
        let strip = w.strip.convert(w.strip.bounds, to: nil)
        let picker = w.toolbarDB.convert(w.toolbarDB.bounds, to: nil)
        if #available(macOS 27, *) {
          guard strip.minY >= picker.maxY, window.contentLayoutRect.maxY <= picker.minY else {
            print("Connection tabs overlap toolbar", strip, picker, window.contentLayoutRect)
            exit(202)
          }
        } else if strip.maxY > picker.minY || w.tabBand.frame.minY < w.content.frame.maxY {
          print("Connection bar overlaps toolbar or workspace", strip, picker, w.content.frame)
          exit(202)
        }
        if let db = w.active?.databases {
          let point = db.convert(NSPoint(x: db.bounds.midX, y: db.bounds.midY), to: frame)
          guard let hit = frame.hitTest(point), hit === db || hit.isDescendant(of: db) else {
            print("Database picker obscured", strip, picker, String(describing: frame.hitTest(point)))
            exit(202)
          }
          if #available(macOS 27, *) {
            TitlebarEventProbe(frame: w.toolbarDB.bounds).check(in: w.toolbarDB, frame: frame)
          }
        }
        if w.workspaces.count > 1 {
          let tools = w.nativeBar.visibleItems?.compactMap { $0.view as? ToolButton } ?? []
          precondition(!tools.isEmpty)
          for button in tools {
            let box = button.convert(button.bounds, to: frame)
            let center = NSPoint(x: box.midX, y: box.midY)
            guard let hit = frame.hitTest(center), hit === button || hit.isDescendant(of: button) else {
              print("Toolbar button obscured", button.accessibilityIdentifier(), box)
              exit(203)
            }
            if #available(macOS 27, *) {
              let tabFrame = w.tabBand.convert(w.tabBand.bounds, to: frame)
              precondition(!tabFrame.contains(center), "Connection tabs cover a toolbar button")
            }
          }
        }
        let visible = tabs.subviews.filter { tabs.visibleRect.contains($0.frame) }
        precondition(!visible.isEmpty)
        for button in visible {
          let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
          let location = button.convert(center, to: frame)
          guard let target = frame.hitTest(location),
            target === button || target.isDescendant(of: button)
          else {
            print(
              "Connection button obscured", location, String(describing: frame.hitTest(location)))
            exit(196)
          }
        }
      }
    }

    private func checkWindowZoom(_ w: MainWindow) {
      let window = w.window!
      let original = window.frame
      let animation = window.animationBehavior
      window.animationBehavior = .none
      defer { window.animationBehavior = animation }
      window.zoom(nil)
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
      let enlarged = window.frame
      settle(w)
      checkTitleHit(w, frame: w.root.superview!)
      window.zoom(nil)
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
      guard enlarged.size != original.size, window.frame == original else {
        print("Zoom failed", original, enlarged, window.frame)
        exit(197)
      }
      print("QA: window enlarged and restored", original.size, enlarged.size)
    }

    func checkConnectionFields(_ form: ConnectionEditor) {
      let inputs = [
        form.name, form.host, form.port, form.user, form.password, form.database, form.ca, form.ssh,
      ]
      let labels = form.group.subviews.compactMap { $0 as? NSTextField }
      for field in inputs where field.superview === form.group {
        guard let caption = field.accessibilityLabel(),
          let label = labels.first(where: { !$0.isEditable && $0.stringValue == caption })
        else { preconditionFailure("Unlabelled connection field") }
        let extra = field.frame.height - field.intrinsicContentSize.height
        precondition(extra >= 0 && extra < 2, "Stretched or clipped connection field")
        precondition(abs(field.frame.midY - label.frame.midY) < 0.5)
        let baseline = field.frame.maxY - field.firstBaselineOffsetFromTop
        precondition(abs(baseline - (label.frame.maxY - label.firstBaselineOffsetFromTop)) <= 1)
        if let editor = field.currentEditor() {
          let rect = editor.convert(editor.bounds, to: field)
          precondition(abs(rect.midY - field.bounds.midY) <= 1, "Shifted field editor")
        }
      }
    }

    private func checkConnectionPassword(_ form: ConnectionEditor, window: NSWindow, folder: String) {
      let view = form.passwordField, original = form.host.stringValue
      for remote in [false, true] {
        form.host.stringValue = remote ? "example.invalid" : "localhost"
        form.testing = !remote
        form.saving = remote
        form.update(L("ui.connecting"))
        precondition(form.transportNote.isHidden == !remote)
        precondition(abs(form.transportNote.frame.midY - 74) < 0.5)
        precondition(abs(form.status.frame.midY - form.spinner.frame.midY) < 0.5)
        precondition(form.spinner.frame.maxX < form.status.frame.minX && !view.button.isEnabled)
        snapshot(form.root, remote ? "connecting-remote" : "connecting-local", folder)
      }
      form.testing = false
      form.saving = false
      form.host.stringValue = original
      form.update("")
      let value = "a港🦦end"
      form.password.stringValue = value
      let revision = form.editRevision
      let selection = NSRange(location: 1, length: 3)
      precondition(view.button.isEnabled && window.makeFirstResponder(form.password))
      form.password.currentEditor()?.selectedRange = selection
      view.button.performClick(nil)
      precondition(form.password === view.plain && form.password.stringValue == value)
      precondition(view.masked.stringValue.isEmpty && form.password.currentEditor()?.selectedRange == selection)
      precondition(view.button.accessibilityLabel() == L("profiles.hidePassword"))
      precondition(view.button.frame.minX > form.password.frame.maxX && view.button.frame.maxX == form.user.frame.maxX)
      precondition(abs(view.button.frame.midY - form.password.frame.midY) < 0.5)
      checkConnectionFields(form)
      view.button.performClick(nil)
      precondition(form.password === view.masked && view.plain.stringValue.isEmpty)
      precondition(form.password.currentEditor()?.selectedRange == selection && form.password.stringValue == value)
      precondition(form.editRevision == revision && view.button.accessibilityLabel() == L("profiles.showPassword"))
      view.button.performClick(nil)
      guard let editor = form.password.currentEditor() as? NSTextView else { exit(177) }
      editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: selection)
      view.button.performClick(nil)
      precondition(editor.hasMarkedText() && form.password === view.plain)
      editor.insertText("中", replacementRange: editor.markedRange())
      precondition(form.dirty && form.editRevision > revision)
      form.select(1)
      form.select(0)
      precondition(form.password === view.masked && form.password.stringValue == "a中end" && view.plain.stringValue.isEmpty)
      precondition(window.makeFirstResponder(nil))
      form.password.stringValue = ""
      form.showUsage()
      precondition(!form.dirty)
      print("QA: password editing, selection, visibility, draft isolation and both progress layouts OK")
    }

    private func checkSavedPassword(_ manager: Connections, profile: Object) {
      var stored = profile
      let id = UUID().uuidString
      stored["id"] = id
      stored["revision"] = 7
      stored["remember"] = true
      guard let owner = manager.owner else { exit(178) }
      owner.profiles.append(stored)
      manager.profiles.append(stored)
      defer {
        manager.profiles.removeLast()
        owner.profiles.removeLast()
      }
      manager.showEditor(stored, path: "")
      let form = manager.editor!, view = form.passwordField
      var finish: ((Result<String, Error>) -> Void)?
      var count = 0
      view.verify = { _, complete in complete(.success(())) }
      view.request = { _, account, complete in
        precondition(account == "sqlpier-\(id)-7")
        count += 1
        finish = complete
      }
      precondition(form.keep.state == .on && !form.dirty && view.button.isEnabled)
      view.button.performClick(nil)
      precondition(!view.button.isEnabled && count == 1 && view.plain.isHidden)
      finish?(.failure(CancellationError()))
      precondition(view.plain.isHidden && view.button.isEnabled && !form.dirty)
      view.button.performClick(nil)
      finish?(.failure(PierError("synthetic")))
      precondition(view.plain.isHidden && form.status.stringValue == L("profiles.showPasswordFailed"))
      view.button.performClick(nil)
      finish?(.success("fixture-only"))
      precondition(!view.plain.isHidden && !view.plain.isEditable && view.plain.stringValue == "fixture-only")
      precondition(form.status.stringValue != L("profiles.showPasswordFailed"))
      precondition(form.password.stringValue.isEmpty && !form.dirty && form.values()["password"] == nil)
      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: form.root.window)
      precondition(view.plain.isHidden && view.plain.stringValue.isEmpty)
      view.button.performClick(nil)
      let stale = finish
      form.select(1)
      form.select(0)
      view.button.performClick(nil)
      stale?(.success("old"))
      precondition(view.plain.isHidden && !view.button.isEnabled)
      finish?(.success("fixture-only"))
      precondition(!view.plain.isHidden)
      view.button.performClick(nil)
      precondition(view.plain.isHidden && count == 5 && view.plain.stringValue.isEmpty)
      form.host.stringValue = "changed.invalid"
      form.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: form.host))
      precondition(!view.button.isEnabled)
      form.host.stringValue = stored.str("host")
      form.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: form.host))
      form.name.stringValue += " draft"
      form.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: form.name))
      precondition(form.dirty)
      view.button.performClick(nil)
      owner.profiles[owner.profiles.count - 1]["revision"] = 8
      manager.refreshPending = true
      finish?(.success("outdated"))
      precondition(view.plain.isHidden && view.plain.stringValue.isEmpty && !view.button.isEnabled)
      owner.profiles[owner.profiles.count - 1] = stored
      manager.refreshPending = false
      form.name.stringValue = stored.str("name")
      form.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: form.name))
      precondition(!form.dirty && view.button.isEnabled)
      form.update("test status")
      view.button.performClick(nil)
      finish?(.success("fixture-only"))
      precondition(!view.plain.isHidden && form.status.stringValue == "test status")
      owner.profiles[owner.profiles.count - 1]["locked"] = true
      manager.refreshPending = true
      precondition(view.plain.isHidden && view.plain.stringValue.isEmpty && !view.button.isEnabled)
      owner.profiles[owner.profiles.count - 1] = stored
      manager.refreshPending = false
      form.showUsage()
      view.button.performClick(nil)
      manager.showEditor(profile, path: "")
      finish?(.success("late"))
      precondition(form.dismissed && view.plain.isHidden && view.plain.stringValue.isEmpty)
      precondition(manager.editor?.passwordField.button.isEnabled == false && count == 8)
      checkPasswordReactivation(manager, stored: stored)
      manager.showEditor(profile, path: "")
      print("QA: synthetic Keychain reveal, cancel, failure, stale callbacks, reuse and window privacy OK")
    }

    private func checkPasswordReactivation(_ manager: Connections, stored: Object) {
      var second = stored
      let id = UUID().uuidString
      second["id"] = id
      guard let owner = manager.owner else { exit(178) }
      owner.profiles.append(second)
      manager.profiles.append(second)
      defer {
        manager.profiles.removeLast()
        owner.profiles.removeLast()
      }
      manager.showEditor(second, path: "")
      let form = manager.editor!, view = form.passwordField
      let center = NotificationCenter.default
      var verify: ((Result<Void, Error>) -> Void)?
      var finish: ((Result<String, Error>) -> Void)?
      var contexts: [LAContext] = []
      var reads = 0
      view.verify = { context, complete in
        precondition(!contexts.contains { $0 === context })
        contexts.append(context)
        verify = complete
      }
      view.request = { [weak view] context, account, complete in
        precondition(contexts.last === context && account == "sqlpier-\(id)-7" && view?.testActive == true)
        reads += 1
        finish = complete
      }
      func waiting() {
        view.button.performClick(nil)
        view.testActive = false
        center.post(name: NSWindow.didResignKeyNotification, object: form.root.window)
        verify?(.success(()))
        precondition(!view.button.isEnabled && view.plain.isHidden && view.plain.stringValue.isEmpty)
      }
      view.button.performClick(nil)
      center.post(name: NSWindow.didBecomeKeyNotification, object: manager.panel)
      center.post(name: NSWindow.didBecomeKeyNotification, object: form.root.window)
      verify?(.success(()))
      precondition(reads == 0 && view.button.isEnabled && view.plain.isHidden)
      view.button.performClick(nil)
      verify?(.failure(CancellationError()))
      precondition(reads == 0 && view.button.isEnabled && view.plain.isHidden)
      for (index, name) in [NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification].enumerated() {
        waiting()
        precondition(reads == index)
        view.testActive = true
        let sender: Any? = index == 0 ? form.root.window : NSApp
        center.post(name: name, object: sender)
        center.post(name: name, object: sender)
        precondition(reads == index + 1)
        finish?(.success("second-fixture"))
        precondition(!view.plain.isHidden && view.plain.stringValue == "second-fixture" && !form.dirty)
        center.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        precondition(view.plain.isHidden && view.plain.stringValue.isEmpty)
      }
      view.button.performClick(nil)
      verify?(.success(()))
      center.post(name: NSWindow.didResignKeyNotification, object: form.root.window)
      finish?(.success("after-resign"))
      precondition(view.plain.isHidden && view.plain.stringValue.isEmpty && reads == 3)
      view.focusTimeout = 0.02
      waiting()
      RunLoop.current.run(until: Date().addingTimeInterval(0.08))
      precondition(view.button.isEnabled && form.status.stringValue == L("profiles.showPasswordFailed"))
      view.testActive = true
      center.post(name: NSWindow.didBecomeKeyNotification, object: form.root.window)
      precondition(reads == 3 && view.plain.isHidden)
      view.focusTimeout = 1
      waiting()
      manager.showEditor(stored, path: "")
      view.testActive = true
      center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
      precondition(form.dismissed && reads == 3 && view.plain.isHidden && view.plain.stringValue.isEmpty)
      precondition(manager.editor?.passwordField.plain.isHidden == true)
      print("QA: repeated authentication, focus return, single read, timeout, window and account switch OK")
    }

    func captureLayout(
      _ w: MainWindow, _ name: String, _ folder: String,
      all: Bool = true, dark: Bool = false, finding: Bool = false
    ) {
      guard let window = w.window, let frame = w.root.superview else { exit(172) }
      for (width, height) in all ? [(1024, 680), (1440, 900)] : [(1120, 700)] {
        window.setContentSize(.init(width: width, height: height))
        for night in all ? [false, true] : [dark] {
          prepareSnapshot(w, night ? .darkAqua : .aqua)
          checkTitleHit(w, frame: frame)
          let key = "layout-\(name)-\(width)-" + (night ? "dark" : "light")
          window.effectiveAppearance.performAsCurrentDrawingAppearance {
            snapshot(frame, key, folder)
            if width == 1024, let form = w.embedded?.editor {
              snapshot(form.root, "form-" + name + (night ? "-dark" : "-light"), folder)
            }
          }
          print(
            "Layout:", key, "frame", frame.bounds.size, "safe", window.contentLayoutRect,
            "desk", w.workbench.frame, "title", w.tabBand.frame)
          if let list = w.embedded {
            list.checkHeaderLayout()
            precondition(list.side.frame.maxX < list.detail.frame.minX)
            precondition(list.root.bounds.contains(list.detail.frame))
            if let editor = list.editor {
              checkConnectionFields(editor)
              if editor.mysql {
                precondition(!editor.host.frame.intersects(editor.port.frame))
              } else {
                precondition(editor.host.superview == nil && editor.port.superview == nil)
                precondition(!editor.file.frame.intersects(editor.ro.frame))
              }
              precondition(!editor.name.frame.intersects(editor.env.frame))
              precondition(editor.connectButton.title == L("ui.connect") && editor.connectButton.keyEquivalent == "\r")
              precondition(editor.more.frame.maxX <= editor.root.bounds.width)
              precondition(editor.test.frame.maxX < editor.saveOnly.frame.minX
                && editor.saveOnly.frame.maxX < editor.connectButton.frame.minX
                && editor.connectButton.frame.maxX < editor.more.frame.minX)
            }
          }
          if let pane = w.tab, let ws = w.active {
            precondition(!ws.strip.frame.intersects(ws.info.frame) || ws.info.isHidden)
            precondition(!pane.resultMore.frame.intersects(pane.resultTabs.frame))
            precondition(pane.gridBox.frame.maxY <= pane.resultBand.frame.minY)
            if pane.previewActive, pane.mode == "classic.table_data" {
              precondition(pane.marks.frame.maxX == pane.preview.boxView.frame.minX)
              precondition(pane.marks.frame.height == pane.preview.boxView.frame.height)
              precondition(pane.previewFind.isHidden == !finding && !pane.tableBar.filtering.search.isHidden)
              precondition(!pane.tableBar.total.frame.intersects(pane.tableBar.filterArea))
              precondition(
                !pane.tableBar.filtering.matches.frame.intersects(pane.tableBar.filterArea))
              if finding {
                precondition(pane.previewFind.frame.maxY == pane.tableBar.frame.minY)
                precondition(pane.preview.boxView.frame.maxY == pane.previewFind.frame.minY)
              } else {
                precondition(pane.preview.boxView.frame.maxY == pane.tableBar.frame.minY)
              }
              precondition(pane.summary.isHidden && !pane.marks.isHidden)
              let height = pane.preview.table.rect(ofRow: 0).height
              print("Table row heights", height, pane.grid.rect(ofRow: 0).height)
              precondition(height == pane.grid.rect(ofRow: 0).height)
              precondition(
                pane.tableBar.target.frame.width >= pane.tableBar.target.intrinsicContentSize.width)
            }
            precondition(w.workbench.frame.maxY <= window.contentLayoutRect.maxY + 1)
            precondition(!ws.databases.isHidden && ws.databases.superview === w.toolbarDB)
            precondition(pane.resultBand.bounds.width > 0 && pane.gridBox.bounds.height > 0)
          }
        }
      }
    }

    func waitForLayout(
      _ stage: String, _ attempt: Int = 0,
      ready: @escaping () -> Bool, then: @escaping () -> Void
    ) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
        if ready() {
          then()
          return
        }
        guard attempt < 100 else {
          print("Layout timeout", stage)
          exit(173)
        }
        self.waitForLayout(stage, attempt + 1, ready: ready, then: then)
      }
    }

    func checkLayout(_ w: MainWindow, _ folder: String) {
      guard backgroundTests, Self.layoutReview else { exit(174) }
      waitForLayout("start") {
        w.startPage?.ready == true
      } then: {
        guard let page = w.startPage, let window = w.window,
          let sample = w.profiles.first(where: { $0.str("id") == "demo" })
        else { exit(175) }
        precondition(w.workspaces.isEmpty && w.workbench.isHidden && window.toolbar == nil)
        if Self.gridFixture != nil {
          self.checkStartSQLite(w, sample, folder)
          return
        }
        self.checkWindowZoom(w)
        self.captureLayout(w, "start", folder)
        guard let first = page.firstAction as? Button,
          let version = page.subviews.flatMap(\.subviews)
            .first(where: { $0.identifier?.rawValue == "start.version" }) as? NSTextField,
          let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
          let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        else { exit(176) }
        precondition(!version.isHidden && version.stringValue == "V" + short)
        precondition(version.toolTip == "\(short) (\(build))")
        precondition(version.frame.width >= version.intrinsicContentSize.width)
        precondition(first.selected && window.firstResponder === first)
        let visible = page.subviews.compactMap { $0 as? Button }.filter { !$0.isHidden }
        let imports = visible.filter { $0.title == L("transfer.import") }
        precondition(imports.count == 1 && imports[0].disclosure && imports[0].isEnabled)
        let buttons = visible.filter { $0 !== imports[0] }
        precondition(buttons.count == 4 && buttons.allSatisfy { $0.focusRingType == .none })
        func press(_ code: UInt16, _ text: String) {
          let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code)!
          window.firstResponder?.keyDown(with: event)
        }
        for tag in [1, 2, 3, 0] {
          press(125, "\u{f701}")
          precondition(buttons.filter(\.selected).map(\.tag) == [tag])
          precondition((window.firstResponder as? Button)?.tag == tag)
        }
        press(126, "\u{f700}")
        precondition(buttons.filter(\.selected).map(\.tag) == [3])
        press(125, "\u{f701}")
        precondition(first.selected && window.firstResponder === first)
        print("QA: welcome version, first responder, single row focus and arrow wrapping OK")
        press(36, "\r")
        guard let entry = w.embedded, let blank = entry.editor else { exit(177) }
        precondition(!blank.dirty && blank.ro.state == .off && blank.tls.state == .off)
        precondition(window.attachedSheet == nil && w.startPage == nil)
        self.captureLayout(w, "new", folder)
        precondition(window.makeFirstResponder(nil))
        blank.user.stringValue = "local_test"
        blank.password.stringValue = String(repeating: "x", count: 8)
        for (input, key) in [(blank.password, "new-password"), (blank.user, "new-user")] {
          precondition(window.makeFirstResponder(input))
          guard let editor = input.currentEditor() as? NSTextView else { exit(177) }
          editor.setSelectedRange(NSRange(location: 0, length: 0))
          self.captureLayout(w, key, folder)
          precondition(window.firstResponder === editor)
        }
        precondition(window.makeFirstResponder(nil))
        blank.password.stringValue = ""
        blank.user.stringValue = ""
        precondition(!blank.dirty)
        self.checkConnectionPassword(blank, window: window, folder: folder)
        blank.pageButtons[1].performClick(nil)
        self.captureLayout(w, "metadata", folder)
        blank.pageButtons[2].performClick(nil)
        self.captureLayout(w, "advanced", folder)
        blank.tls.performClick(nil)
        precondition(blank.caBrowse.isEnabled)
        self.captureLayout(w, "certificate", folder)
        blank.tls.performClick(nil)
        precondition(!blank.dirty)
        blank.pageButtons[0].performClick(nil)
        blank.cancel.performClick(nil)
        precondition(w.startPage?.ready == true && w.embedded == nil)
        self.checkStartSQLite(w, sample, folder)
      }
    }

    private func checkStartSQLite(_ w: MainWindow, _ sample: Object, _ folder: String) {
      guard backgroundTests, Self.layoutReview, let window = w.window, let page = w.startPage,
        let home = ProcessInfo.processInfo.environment["SQLPIER_HOME"],
        let open = page.subviews.compactMap({ $0 as? Button }).first(where: {
          $0.title == L("start.sqlite")
        })
      else { exit(174) }
      let file =
        Self.gridFixture
        ?? URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString + ".sqlite")
      if Self.gridFixture == nil { try! Data().write(to: file, options: .withoutOverwriting) }
      var choice: ((URL) -> Void)?
      page.chooseSQLiteFile = { owner, selected in
        precondition(owner === window)
        choice = selected
      }
      open.performClick(nil)
      guard let canceled = choice else { exit(176) }
      choice = nil
      precondition(w.startPage === page && w.embedded == nil)
      open.performClick(nil)
      guard let select = choice else { exit(176) }

      // Deliver the URL while its sheet still belongs to the main window.
      let picker = NSPanel(
        contentRect: .init(x: 0, y: 0, width: 320, height: 140), styleMask: [.titled],
        backing: .buffered, defer: false)
      picker.alphaValue = 0
      picker.ignoresMouseEvents = true
      picker.animationBehavior = .none
      window.beginSheet(picker)
      precondition(window.attachedSheet === picker)
      select(file)
      guard let form = w.embedded?.editor, !form.mysql else { exit(177) }
      window.endSheet(picker, returnCode: .OK)
      canceled(file.deletingLastPathComponent().appendingPathComponent("obsolete.sqlite"))
      precondition(w.embedded?.editor === form && w.startPage == nil)
      precondition(form.path == file.path && form.file.stringValue == file.path)
      precondition(form.name.stringValue == file.lastPathComponent && !w.hasSavedProfiles)
      precondition(form.connectButton.title == L("ui.connect") && form.usesQuickConnect && !form.testing && !form.saving)
      waitForLayout("dismiss picker") {
        window.attachedSheet == nil
      } then: {
        if Self.gridFixture == nil {
          form.ro.performClick(nil)
        } else {
          form.name.stringValue = "SQLPier Lab"
        }
        if Self.gridFixture == nil {
          form.connectButton.performClick(nil)
          self.waitForLayout("Quick Connect") { w.active?.profile.isQuick == true && w.active?.catalogBusy == false } then: {
            self.checkQuickWorkspace(w, file: file, folder: folder) {
              self.checkStartSQLiteAfterQuick(w, sample, file, folder)
            }
          }
          return
        }
        self.checkStartSQLiteAfterQuick(w, sample, file, folder)
      }
    }

    private func checkStartSQLiteAfterQuick(_ w: MainWindow, _ sample: Object, _ file: URL, _ folder: String) {
      if w.embedded == nil { w.connectionForm(file.path) }
      guard let form = w.embedded?.editor else { exit(177) }
      if Self.gridFixture == nil { form.ro.state = .on }
      let actions = form.connectionActions()
      precondition(actions.items.first?.title == L("ui.save_connect"))
      (actions.items.first as! CommandItem).invoke()
      self.waitForLayout("open selected SQLite") {
        w.active?.catalogBusy == false && w.tab?.running == false
      } then: {
        guard let tab = w.tab, let saved = w.active?.profile else { exit(177) }
        precondition(saved.flag("readonly") == (Self.gridFixture == nil) && !saved.flag("mcp"))
        precondition(
          URL(fileURLWithPath: saved.str("sqlite")).resolvingSymlinksInPath()
            == file.resolvingSymlinksInPath())
        tab.runSQL("SELECT 42 AS answer")
        self.waitForLayout("query selected SQLite") {
          !tab.running && tab.rows.count == 1
        } then: {
          precondition(cellText(tab.rows[0][0]) == "42")
          func finish() {
            w.disconnect()
            self.waitForLayout("close selected SQLite") {
              self.pendingCloses == 0 && w.active == nil
            } then: {
              print(
                "QA: welcome SQLite cancel, attached picker, late URL, form, save, SELECT 42 OK")
              self.checkRemovalMenu(w, sample, saved, folder)
            }
          }
          if Self.gridFixture == nil {
            finish()
          } else {
            self.checkGridEdits(w, tab, folder, done: finish)
          }
        }
      }
    }

    private func checkRemovalMenu(
      _ w: MainWindow, _ sample: Object, _ saved: Object, _ folder: String
    ) {
      let id = saved.str("id")
      precondition(UUID(uuidString: id) != nil && Self.layoutReview)
      guard let list = w.embedded, let editor = list.editor,
        list.selected?.str("id") == id, editor.original?.str("id") == id
      else { exit(177) }
      let key = L("ui.forget_profile")
      let blank = list.context(false)
      precondition(blank.item(withTitle: key) == nil)
      let menu = list.context(true)
      let management = menu.item(withTitle: L("ctx.connections"))?.submenu
      for action in ["transfer.file", "transfer.export"] {
        precondition(blank.item(withTitle: L(action)) != nil)
        precondition(management?.item(withTitle: L(action)) != nil)
      }
      guard let remove = menu.item(withTitle: key) as? CommandItem, remove.image != nil
      else { exit(178) }
      let chooser = Connections([sample, saved], owner: w, selectedID: "demo")
      precondition(chooser.context(true).item(withTitle: key) == nil)
      chooser.refresh(id)
      precondition(chooser.context(true).item(withTitle: key)?.image != nil)
      respondToAlert(false)
      remove.invoke()
      precondition(list.editor === editor && list.selected?.str("id") == id)
      editor.name.stringValue = "Draft"
      editor.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
      precondition(editor.dirty)
      respondToAlert(false)
      remove.invoke()
      precondition(list.editor === editor && editor.dirty)
      var confirmations = [L("profiles.discardAction"), L("ui.forget")]
      let responder = Timer(timeInterval: 0.04, repeats: true) { timer in
        guard let panel = NSApp.modalWindow, let expected = confirmations.first,
          let button = panel.contentView?.subviews.compactMap({ $0 as? NSButton })
            .first(where: { $0.title == expected })
        else { return }
        precondition(panel.defaultButtonCell?.title == L("ui.cancel"))
        if expected == L("ui.forget") { precondition(button.hasDestructiveAction) }
        confirmations.removeFirst()
        if confirmations.isEmpty { timer.invalidate() }
        NSApp.sendAction(button.action!, to: button.target, from: button)
      }
      RunLoop.main.add(responder, forMode: .modalPanel)
      remove.invoke()
      responder.invalidate()
      precondition(confirmations.isEmpty)
      waitForLayout("remove and refresh") {
        w.startPage?.ready == true && w.embedded == nil && !w.hasSavedProfiles
      } then: {
        let profiles = try! RPC.call(["op": "list"]) as! [Object]
        precondition(profiles.map { $0.str("id") } == ["demo"])
        precondition(FileManager.default.fileExists(atPath: saved.str("sqlite")))
        print("QA: localized removal, demo exclusion, cancel, discard and last profile refresh OK")
        if Self.gridFixture != nil {
          NSApp.terminate(nil)
          return
        }
        self.checkConnectionLayout(w, sample, folder)
      }
    }

    private func checkConnectionLayout(_ w: MainWindow, _ sample: Object, _ folder: String) {
      let zh = Language.current.locale == "zh-Hans"
      func fixture(_ id: String, _ name: String, _ host: String, file: String = "") -> Object {
        [
          "id": id, "revision": 1, "viewRevision": 0, "name": name, "host": host, "port": 3306,
          "environment": "Local", "user": "root", "database": "sqlpier_lab", "sqlite": file,
          "tls": false, "mode": "Auto", "remember": false, "readonly": false,
        ]
      }
      w.profiles = [
        sample, fixture("local", L("profile.local_mysql"), "127.0.0.1"),
        fixture("sqlite", zh ? "离线数据" : "Offline orders", "", file: "orders.sqlite"),
        fixture("orders", zh ? "订单服务" : "Orders", "orders.test"),
        fixture("reports", zh ? "报表数据库" : "Reports", "reports.test"),
      ]
      w.profiles.append(fixture("primary", zh ? "订单主库" : "Primary", "primary.test"))
      for (i, environment) in environmentNames.enumerated() {
        w.profiles[i + 1]["environment"] = environment
      }
      w.displayHome()
      guard let manager = w.embedded else { exit(178) }
      let savedLibrary = manager.library
      manager.library.folders = (0..<1500).map { .init(id: "group-\($0)", name: "Group \($0)") }
      manager.library.collapsed = Set(manager.library.folders.map(\.id))
      let start = DispatchTime.now().uptimeNanoseconds
      manager.refresh("local")
      let emptySearch = DispatchTime.now().uptimeNanoseconds
      manager.search.stringValue = "Group 1499"
      manager.refresh()
      let searched = DispatchTime.now().uptimeNanoseconds
      precondition(manager.table.numberOfRows == 1 && manager.shown.isEmpty)
      print("QA folders: 1500 groups, empty µs", (emptySearch - start) / 1000,
        "filtered µs", (searched - emptySearch) / 1000)
      manager.search.stringValue = ""
      manager.library = savedLibrary
      checkSavedPassword(manager, profile: w.profiles[1])
      let local = manager.library.create(zh ? "本地开发" : "Development", under: "")!
      let qa = manager.library.create(zh ? "测试环境" : "Testing", under: "")!
      for (id, parent) in [("local", local), ("sqlite", local), ("orders", qa), ("reports", qa)] {
        precondition(manager.library.move(id, into: parent))
      }
      manager.refresh("local")
      precondition(manager.shown.count == 5 && manager.selected?.str("id") == "local")
      for profile in manager.shown {
        let node = FavoriteNode(profile.str("id"), profile: profile)
        let cell = manager.outlineView(manager.table, viewFor: nil, item: node) as! NSTableCellView
        let environment = profile.str("environment")
        precondition(cell.imageView?.contentTintColor == Design.environmentColor(environment))
        precondition(cell.toolTip?.contains(profileLabel(environment)) == true)
      }
      precondition(w.window?.toolbar == nil && w.workbench.isHidden)
      self.captureLayout(w, "connections", folder)
      checkHomeConnectionUse(w, manager, folder)
      guard let edit = manager.editor else { exit(179) }
      edit.pageButtons[1].performClick(nil)
      precondition(edit.page == 1 && edit.modeButtons.count == 2)
      self.captureLayout(w, "saved-metadata", folder, all: false)
      edit.pageButtons[2].performClick(nil)
      precondition(edit.page == 2)
      self.captureLayout(w, "saved-advanced", folder, all: false, dark: true)
      edit.pageButtons[0].performClick(nil)
      edit.update(L("ui.connection_failed"), error: true)
      self.captureLayout(w, "error", folder, all: false)
      func filterConnections(_ text: String) {
        manager.search.stringValue = text
        manager.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: manager.search))
      }
      filterConnections("orders.test")
      precondition(manager.shown.count == 1 && manager.selected?.str("id") == "orders")
      let orders = manager.editor!
      let savedName = orders.name.stringValue
      func checkSearchKept() {
        precondition(manager.search.stringValue == "orders.test")
        precondition(manager.shown.map { $0.str("id") } == ["orders"] && manager.selected?.str("id") == "orders")
        precondition(manager.editor === orders && !orders.dismissed)
      }
      orders.name.stringValue = "Unfinished"
      precondition(manager.hostWindow.makeFirstResponder(manager.search))
      let input = manager.search.currentEditor() as! NSTextView
      input.selectAll(nil)
      input.insertText("changed", replacementRange: input.selectedRange())
      precondition(input.string == "orders.test")
      checkSearchKept()
      manager.hostWindow.makeFirstResponder(manager.table)
      filterConnections("")
      checkSearchKept()
      precondition(orders.dirty && orders.name.stringValue == "Unfinished")
      orders.name.stringValue = savedName
      precondition(!orders.dirty)
      orders.testing = true
      filterConnections("orders")
      checkSearchKept()
      orders.testing = false
      manager.savingFolders = true
      filterConnections("sqlite")
      checkSearchKept()
      manager.savingFolders = false
      filterConnections("")
      precondition(orders.dismissed && manager.shown.count > 1 && manager.selected?.str("id") == "orders")
      print("QA: connection search kept the applied query, selection and editor during draft, test and folder save")
      manager.refresh("sqlite")
      precondition(manager.editor?.mysql == false && manager.editor?.pageButtons.count == 2)
      self.captureLayout(w, "sqlite", folder)
      manager.editor?.pageButtons[1].performClick(nil)
      self.captureLayout(w, "sqlite-metadata", folder)
      manager.editor?.pageButtons[0].performClick(nil)
      manager.copyButton.performClick(nil)
      precondition(manager.editor?.isCopy == true && manager.editor?.initialKeep == .off)
      self.respondToAlert(true)
      manager.editor?.cancel.performClick(nil)
      precondition(manager.editor?.isCopy == false)
      w.profiles = [sample]
      manager.demo.performClick(nil)
      self.waitForLayout("sample") {
        w.tab?.running == false && (w.tab?.rows.count ?? 0) > 0
          && w.active?.catalogBusy == false
      } then: {
        self.checkWorkspaceLayout(w, folder)
      }
    }

    private func checkEnvironmentStatus(_ w: MainWindow, _ folder: String) {
      let lamp = w.lamp.textColor
      let state = L("layout.connected")
      let access = L("ui.read_write")
      let label = w.status
      let snapshots = Panel(Design.surface)
      snapshots.box(0, 0, 300, 130)
      for (i, environment) in environmentNames.enumerated() {
        w.showStatus(state, environment: environment, access: access)
        let name = profileLabel(environment)
        let expected = state + " · " + name + " · " + access
        let range = (expected as NSString).range(of: name)
        let line = label.attributedStringValue
        precondition(line.string == expected && label.toolTip == expected && lamp == w.lamp.textColor)
        precondition(line.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
          == Design.environmentColor(environment))
        precondition(line.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == Design.muted)
        precondition(label.intrinsicContentSize.width <= label.frame.width)
        let sample = NSTextField(labelWithAttributedString: line)
        sample.box(12, CGFloat(4 - i) * 25 + 6, 278, 18)
        snapshots.addSubview(sample)
      }
      for mode: NSAppearance.Name in [.aqua, .darkAqua] {
        snapshots.appearance = NSAppearance(named: mode)
        snapshots.effectiveAppearance.performAsCurrentDrawingAppearance {
          snapshot(snapshots, "environment-" + (mode == .aqua ? "light" : "dark"), folder)
        }
      }
      w.showStatus(L("query.stopping"))
      precondition(label.stringValue == L("query.stopping") && label.toolTip == label.stringValue)
      w.updateToolbar()
      precondition(label.stringValue.contains(L("profile.local")))
      print("QA: five environment colors, status, access, stop and restore OK")
    }

    private func checkStructureMenuTargets(_ ws: Workspace, table: Node) {
      guard let fields = table.children.first(where: { $0.kind == "fields" }),
        let column = fields.children.first, let indexes = table.children.first(where: { $0.kind == "indexes" })
      else { preconditionFailure() }
      ws.tree.expandItem(fields)
      for node in [fields, column, indexes] {
        ws.tree.selectRowIndexes([ws.tree.row(forItem: node)], byExtendingSelection: false)
        let menu = ws.objectMenu(node)
        let keys = ["ui.add_column", "ui.create_index"]
        let actions = menu.items.compactMap { $0 as? CommandItem }.filter {
          keys.contains($0.identifier?.rawValue ?? "")
        }
        precondition(actions.compactMap { $0.identifier?.rawValue } == (node === indexes ? ["ui.create_index"] : keys))
        var calls = 0
        for item in actions {
          item.handler = { calls += 1 }
          item.invoke()
        }
        precondition(calls == actions.count)
        ws.tree.selectRowIndexes([ws.tree.row(forItem: table)], byExtendingSelection: false)
        for item in actions { item.invoke() }
        precondition(calls == actions.count)
      }
    }

    func checkWorkspaceLayout(_ w: MainWindow, _ folder: String) {
      guard let ws = w.active, let pane = w.tab, let window = w.window else { exit(180) }
      precondition(!w.workbench.isHidden && w.startPage == nil && w.embedded == nil)
      precondition(window.toolbar === w.nativeBar && window.titleVisibility == .hidden)
      precondition(w.nativeBar.displayMode == .iconOnly)
      guard let server = ws.server, let db = ws.selectedDB ?? server.children.first else {
        exit(181)
      }
      precondition(ws.directObjectGroups && ws.tree.row(forItem: db) < 0)
      precondition(ws.tree.row(forItem: server) < 0)
      let menu = ws.objectMenu(db, picker: true)
      precondition(menu.items.contains { $0.identifier?.rawValue == "schema.export" })
      let originalDB = ws.database
      ws.database = "Caf\u{e9}"
      for name in [ws.database, "Cafe\u{301}"] {
        let context = ws.objectMenu(Node(name, "database"))
        for key in ["ui.create_table", "menu.relationships"] {
          let item = context.items.first { $0.identifier?.rawValue == key }
          precondition(item?.isEnabled == SQL.sameName(name, ws.database))
        }
      }
      ws.database = originalDB
      guard let group = db.children.first(where: { $0.children.contains { $0.title == "orders" } }),
        let orders = group.children.first(where: { $0.title == "orders" })
      else { exit(182) }
      ws.tree.expandItem(group)
      ws.tree.expandItem(orders)
      pane.grid.selectRowIndexes([1], byExtendingSelection: false)
      pane.editor.setSelectedRange(NSRange(location: pane.editor.string.utf16.count, length: 0))
      self.waitForLayout("fields") {
        orders.loaded && !orders.children.isEmpty
      } then: {
        self.checkStructureMenuTargets(ws, table: orders)
        if Self.reviewGroup == "table" {
          self.checkTableLayout(w, ws, pane, group, folder)
          return
        }
        w.nativeBar.displayMode = .iconOnly
        w.updateToolbar()
        precondition(pane.grid.usesAlternatingRowBackgroundColors == Preferences.striped)
        precondition(pane.scope.stringValue == L("layout.resultCount", ["n": "100"]))
        precondition(pane.summary.stringValue.isEmpty)
        self.checkWindowZoom(w)
        self.captureLayout(w, "workspace", folder)
        self.checkEnvironmentStatus(w, folder)
        let items = w.nativeBar.items.compactMap { $0 as? ToolItem }
        precondition(ws.createTableButton.frame.size == NSSize(width: 28, height: 28))
        precondition(ws.metadataOptions.frame.size == ws.createTableButton.frame.size)
        precondition(ws.createTableButton.templateSize == 16 && ws.metadataOptions.templateSize == 16)
        precondition(ws.createTableButton.actionTint == ws.metadataOptions.actionTint)
        precondition(pane.resultMore.iconSize == 14 && pane.resultMore.frame.size == ws.metadataOptions.frame.size)
        precondition(pane.back.iconSize == 12 && pane.next.iconSize == 12)
        print("Toolbar", items.map { ($0.itemIdentifier.rawValue, $0.view?.frame ?? .zero) })
        for item in items where item.itemIdentifier.rawValue != "ui.database" {
          precondition(ToolbarIcon.image(for: item.itemIdentifier.rawValue) != nil)
          precondition((item.view as? NSButton)?.isEnabled == w.validateToolbarItem(item))
        }
        let grid = pane.viewMenu()
        (grid.items[1] as! CommandItem).invoke()
        precondition(pane.textMode)
        (pane.viewMenu().items[0] as! CommandItem).invoke()
        precondition(!pane.textMode && pane.grid.numberOfRows > 0)
        let previous = self.menuTestWindow, job = pane.job
        self.menuTestWindow = w
        precondition(w.window?.makeFirstResponder(pane.grid) == true && self.menuKey(w, "f", 3, .command))
        precondition(pane.filter.currentEditor() != nil && pane.filter.currentEditor() === w.window?.firstResponder)
        pane.filter.stringValue = "Seattle"
        pane.applyFilter()
        precondition(pane.filteredCount > 0 && pane.filteredCount < pane.resultRows)
        pane.grid.deselectAll(nil)
        precondition(self.menuKey(w, "g", 5, .command) && pane.grid.selectedRow == 0)
        precondition(self.menuKey(w, "G", 5, [.command, .shift]) && pane.grid.selectedRow == pane.display.count - 1)
        precondition(pane.job == job && w.window?.makeFirstResponder(pane.grid) == true)
        self.menuTestWindow = previous
        precondition(
          pane.scope.stringValue == L("layout.resultCount", ["n": pane.filteredCount.formatted()]))
        precondition(pane.page == 0 && pane.visiblePages == 1)
        pane.filter.stringValue = ""
        pane.applyFilter()
        precondition(pane.scope.stringValue == L("layout.resultCount", ["n": "100"]))
        w.nativeBar.displayMode = .iconAndLabel
        self.captureLayout(w, "labels", folder)
        let favorites = NSToolbarItem.Identifier("ui.query_favorites")
        let afterFormat = w.nativeBar.items.firstIndex { $0.itemIdentifier.rawValue == "ui.format" }! + 1
        w.nativeBar.insertItem(withItemIdentifier: favorites, at: afterFormat)
        let favorite = w.nativeBar.items[afterFormat]
        precondition(favorite.label == L("library.favorites") && favorite.paletteLabel == L("ui.query_favorites"))
        precondition(favorite.toolTip?.contains(L("ui.query_favorites")) == true && favorite.toolTip?.contains("⇧⌘B") == true)
        self.captureLayout(w, "favorites", folder)
        w.nativeBar.removeItem(at: afterFormat)
        let insert = NSToolbarItem.Identifier("ui.save_sql")
        let before = w.nativeBar.items.map(\.itemIdentifier)
        w.nativeBar.insertItem(withItemIdentifier: insert, at: 2)
        precondition(w.nativeBar.items[2].itemIdentifier == insert)
        let saved = w.nativeBar.items[2]
        precondition(saved.toolTip?.contains("⌘S") == true)
        precondition((saved.view as? NSButton)?.toolTip == saved.toolTip)
        let originalJob = pane.job
        pane.showSection("ui.history")
        w.focus(.output)
        saved.validate()
        precondition(pane.historyHasFocus && saved.view?.accessibilityLabel() == L("output.saveHistory"))
        precondition(saved.toolTip == Shortcuts.shared.help(["ui.save_sql_2"], title: L("output.saveHistory")))
        precondition(saved.label == L("ui.save") && saved.paletteLabel == L("ui.save_sql"))
        precondition(Shortcuts.shared.change("ui.save_sql_2", Shortcuts.clear) == nil)
        precondition(saved.toolTip == L("output.saveHistory") && saved.view?.accessibilityHelp() == saved.toolTip)
        precondition(Shortcuts.shared.change("ui.save_sql_2", nil) == nil)
        precondition(saved.toolTip?.contains("⌘S") == true)
        w.focus(.editor)
        saved.validate()
        precondition(saved.view?.accessibilityLabel() == L("ui.save_sql") && saved.view?.accessibilityHelp() == saved.toolTip)
        pane.showResult(pane.set)
        precondition(pane.job == originalJob)
        let refresh = w.nativeBar.items.first { $0.itemIdentifier.rawValue == "ui.refresh" }
        precondition(refresh?.toolTip?.contains("⌥⌘R") == true && refresh?.toolTip?.contains("F5") == true)
        precondition(Shortcuts.shared.change("ui.refresh", Chord.function(16, .command)) == nil)
        precondition(refresh?.toolTip?.hasSuffix("⌘F16") == true && refresh?.view?.toolTip == refresh?.toolTip)
        precondition(Shortcuts.shared.change("ui.refresh", nil) == nil)
        w.nativeBar.removeItem(at: 2)
        precondition(w.nativeBar.items.map(\.itemIdentifier) == before)
        w.nativeBar.displayMode = .iconOnly
        // 先退出主队列的等待回调，剪贴板异步任务才能回到主队列完成。
        RunLoop.main.perform {
          self.checkInfo(w, pane, folder)
          self.checkPaging(ws, folder)
          self.checkPreviewLatency(pane, folder)
          self.checkPaletteAndReport(w, pane, folder)
          w.open(ws.profile)
          self.waitForLayout("second") {
            w.tab?.running == false && w.active?.catalogBusy == false
          } then: {
            let firstButton = ws.connectionButton!
            self.checkPaletteNavigation(w, to: ws)
            precondition(ws.connectionButton === firstButton && firstButton.selected)
            precondition(w.workspaces[1].connectionButton?.selected == false)
            self.captureLayout(w, "multi", folder, all: false)
            let closing = w.workspaces[1]
            closing.newTab(sql: "SELECT 2")
            precondition(closing.tabs.count >= 2 && closing.tabs.allSatisfy { !$0.running })
            let buttons = w.strip.documentView!.subviews.compactMap { $0 as? Button }
            let closeButtons = buttons.filter { $0.symbol == "xmark" }
            precondition(closeButtons.count == 2 && closeButtons[1].toolTip == L("ui.disconnect"))
            closeButtons[1].performClick(nil)
            precondition(w.workspaces.count == 1 && w.active === ws && w.tab === pane)
            self.checkTableLayout(w, ws, pane, group, folder)
          }
        }
      }
    }

    private func checkTableLayout(
      _ w: MainWindow, _ ws: Workspace, _ pane: QueryPane,
      _ group: Node, _ folder: String
    ) {
      let job = pane.job
      pane.grid.selectRowIndexes([3], byExtendingSelection: false)
      let table = pane.preview.table
      ws.browseSelection()
      waitForLayout("table") {
        pane.previewActive && pane.preview.rows.count == 100 && !pane.gridEditing.waitingFields
      } then: {
        precondition(
          table.usesAlternatingRowBackgroundColors == pane.grid.usesAlternatingRowBackgroundColors)
        precondition(table.gridStyleMask == pane.grid.gridStyleMask)
        table.selectRowIndexes([2], byExtendingSelection: false)
        precondition(pane.tableBar.more && !pane.tableBar.range.isHidden)
        self.captureLayout(w, "table", folder)
        precondition(table.rowView(atRow: 2, makeIfNecessary: true) is CellRow)
        precondition(
          table.target === pane && table.doubleAction == #selector(QueryPane.inspectPreviewClicked))
        self.checkTableRowNumbers(pane)
        let menu = pane.previewMenu(row: 2, column: 5)
        let item = menu.items.first { $0.identifier?.rawValue == "ui.inspect_field" }
        (item as? CommandItem)?.invoke()
        guard let sheet = pane.fieldSheet else { exit(185) }
        precondition(sheet.selection.name == "details" && sheet.selection.edit == nil)
        precondition(sheet.selection.value.raw.contains("verified") && !sheet.text.isEditable)
        sheet.move(-1)
        precondition(sheet.selection.name == "status" && table.fieldColumn == 4)
        sheet.move(1)
        precondition(sheet.selection.name == "details")
        sheet.show(.json)
        self.checkFieldActions(sheet)
        self.snapshot(sheet.root, "layout-table-field-1120-dark", folder)
        sheet.cancel()
        self.waitForLayout("close viewer") {
          pane.fieldSheet == nil
        } then: {
          let previous = self.menuTestWindow, snapshot = pane.tableSnapshot?.snapshotID
          self.menuTestWindow = w
          precondition(w.window?.makeFirstResponder(table) == true && self.menuKey(w, "f", 3, .command))
          precondition(
            !pane.previewFind.isHidden
              && pane.previewFind.search.placeholderString == L("browse.findPage"))
          precondition(pane.previewFind.search.currentEditor() != nil
            && pane.previewFind.search.currentEditor() === w.window?.firstResponder)
          pane.previewFind.search.stringValue = "Seattle"
          pane.previewFind.update()
          precondition(table.fieldColumn == 2 && table.selectedRow == 1)
          precondition(self.menuKey(w, "g", 5, .command))
          precondition(table.selectedRow > 1 && table.fieldColumn == 2)
          precondition(self.menuKey(w, "G", 5, [.command, .shift]))
          precondition(table.selectedRow == 1 && table.fieldColumn == 2)
          precondition(pane.tableSnapshot?.snapshotID == snapshot && pane.job == job)
          self.menuTestWindow = previous
          let enter = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.window!.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
            keyCode: 36)!
          table.keyDown(with: enter)
          guard
            let first = FieldSelection(
              tab: pane, row: table.selectedRow, column: table.fieldColumn),
            pane.fieldSheet == nil, let field = pane.gridEditing.editor,
            field.currentEditor()?.string == "Seattle"
          else { exit(186) }
          precondition(first.name == "region" && first.value.raw == "Seattle")
          pane.gridEditing.discard()
          self.waitForLayout("finish found cell") {
            pane.gridEditing.editor == nil && !pane.gridEditing.pending
          } then: {
            let range = pane.tableBar.range.frame
            pane.showSection("classic.table_data", refresh: true, offset: 100)
            precondition(pane.previewPaging && pane.tableBar.range.frame == range)
            self.waitForLayout("second preview page") {
              pane.previewActive && pane.tableBar.request?.offset == 100
            } then: {
              pane.tableBar.layoutSubtreeIfNeeded()
              precondition(!pane.previewPaging && pane.tableBar.range.frame == range)
              precondition(!first.matches(pane) && pane.previewFind.search.stringValue.isEmpty)
              // Close the page search opened above before capturing the table filter alone.
              let close = pane.previewFind.subviews.compactMap { $0 as? Button }.first {
                $0.symbol == "xmark"
              }
              close?.performClick(nil)
              precondition(pane.previewFind.isHidden)
              let firstOnNextPage = FieldSelection(tab: pane, row: 0, column: 0)
              precondition(
                firstOnNextPage?.subtitle.contains(L("field.source", ["row": "101"])) == true)
              precondition(firstOnNextPage?.edit == nil && table.selectedRow == -1)
              precondition(pane.grid.selectedRow == 3 && pane.job == job)
              self.checkTableFilters(w, ws, pane, folder) {
                guard let clients = group.children.first(where: { $0.title == "customers" }) else {
                  exit(187)
                }
                ws.tree.selectRowIndexes(
                  [ws.tree.row(forItem: clients)], byExtendingSelection: false)
                self.waitForLayout("single page") {
                  pane.previewActive && pane.preview.rows.count == 4
                    && !pane.gridEditing.waitingFields
                } then: {
                  table.selectRowIndexes([1], byExtendingSelection: false)
                  self.captureLayout(w, "single", folder, all: false)
                  precondition(pane.tableBar.request?.filter.isEmpty == true)
                  precondition(pane.tableBar.request?.sort.terms.isEmpty == true)
                  precondition(pane.tableBar.filtering.search.stringValue.isEmpty)
                  precondition(pane.tableBar.range.isHidden && pane.tableBar.total.title == 4.formatted())
                  precondition(pane.grid.selectedRow == 3 && pane.job == job)
                  if Self.reviewGroup == "table" {
                    self.checkMissingPreflight(pane)
                    self.finishGroup()
                    return
                  }
                  self.checkDemoEdit(pane) {
                    pane.showResult(pane.set)
                    precondition(pane.canUseGrid && pane.job == job && pane.grid.selectedRow == 3)
                    print(
                      "QA: shared rows, table selection, find, read-only fields, paging and original result OK"
                    )
                    self.checkRecoveryLayout(w, ws, pane, folder)
                  }
                }
              }
            }
          }
        }
      }
    }

    private func checkTableRowNumbers(_ pane: QueryPane) {
      let table = pane.preview.table
      let marks = pane.marks
      guard let window = table.window else { exit(188) }
      func event(_ row: Int?, _ type: NSEvent.EventType = .leftMouseDown) -> NSEvent {
        let y = row.map { marks.convert(table.rect(ofRow: $0), from: table).midY } ?? 9
        let pt = marks.convert(NSPoint(x: 10, y: y), to: nil)
        return NSEvent.mouseEvent(
          with: type, location: pt, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
      }
      marks.mouseDown(with: event(3))
      precondition(table.selectedRowIndexes == IndexSet([2, 3]))
      guard let menu = marks.menu(for: event(2, .rightMouseDown)) else { exit(189) }
      precondition(menu.items.contains { $0.identifier?.rawValue == "grid.copyRows" })
      precondition(menu.items.contains { $0.identifier?.rawValue == "grid.copyRowsHeader" })
      precondition(!menu.items.contains { $0.identifier?.rawValue == "ui.inspect_field" })
      marks.mouseDown(with: event(nil))
      precondition(table.selectedRowIndexes == IndexSet(pane.preview.rows.indices))
      precondition(!table.isRowSelected(pane.preview.rows.count))
      marks.mouseDown(with: event(nil))
      precondition(table.selectedRow == -1)
      marks.mouseDown(with: event(2))
      precondition(table.selectedRowIndexes == IndexSet(integer: 2) && pane.grid.selectedRow == 3)
    }

    private func checkRecoveryLayout(
      _ w: MainWindow, _ ws: Workspace, _ source: QueryPane,
      _ folder: String
    ) {
      let add = w.nativeBar.items.first { $0.itemIdentifier.rawValue == "ui.new_query" }
      (add?.view as? NSButton)?.performClick(nil)
      guard let pane = w.tab, pane !== source else { exit(183) }
      pane.editor.string = source.editor.string
      pane.editor.highlight()
      pane.editor.setSelectedRange(NSRange(location: pane.editor.string.utf16.count, length: 0))
      let sql = pane.editor.string
      pane.showPage([
        "done": true, "sessionLost": true, "rows": source.rows, "columns": source.cols,
        "sets": 1, "count": source.rows.count, "pages": 1,
      ])
      precondition(pane.sessionLost && !pane.canRunEditor && !pane.lostBar.isHidden)
      self.captureLayout(w, "disconnected", folder, all: false, dark: true)
      pane.reconnect.performClick(nil)
      self.waitForLayout("reconnect") {
        ws.current !== pane
      } then: {
        guard let copy = ws.current else { exit(184) }
        precondition(copy.editor.string == sql && copy.job.isEmpty && copy.lease.isEmpty)
        precondition(!copy.running && copy.changed && !copy.sessionLost)
        precondition(!pane.rows.isEmpty && pane.editor.string == sql && source.rows.count > 0)
        copy.changed = false
        w.disconnectAll()
        precondition(w.workspaces.isEmpty && w.startPage?.ready == true)
        precondition(w.window?.toolbar == nil && w.workbench.isHidden)
        self.waitForLayout("close") {
          self.pendingCloses == 0
        } then: {
          w.openSample()
          w.openSample()
          self.waitForLayout("reattach connection tabs") {
            w.workspaces.count == 2 && w.workspaces.allSatisfy {
              !$0.catalogBusy && $0.current?.running == false && $0.current?.rows.count == 100
            }
          } then: {
            precondition(w.active != nil)
            self.checkTitleHit(w, frame: w.root.superview!)
            for mode in [NSToolbar.DisplayMode.iconOnly, .iconAndLabel] {
              w.nativeBar.displayMode = mode
              for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                self.prepareSnapshot(w, appearance)
                self.checkTitleHit(w, frame: w.root.superview!)
              }
            }
            w.disconnectAll()
            self.waitForLayout("close reattached workspaces") {
              w.workspaces.isEmpty && self.pendingCloses == 0
            } then: {
              print("QA: reattached connection tabs, picker and toolbar hits in both display modes OK")
              if #available(macOS 27, *) {
                print("QA: titlebar wheel and cursor events delivered once, focus preserved OK")
              }
              print(
                "QA: start, in-window profiles, folders, three pages, text/grid, two sessions, recovery draft and final close OK"
              )
              NSApp.terminate(nil)
            }
          }
        }
      }
    }
  }
#endif
