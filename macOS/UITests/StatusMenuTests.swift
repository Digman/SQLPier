#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// tests/app_lifecycle.py drives just this offscreen instance via its private
    /// pipes. The production build contains neither this entry point nor the driver.
    func checkDesktopLifecycle() {
      guard ProcessInfo.processInfo.environment["SQLPIER_HOME"]?.hasPrefix("/tmp/pier-gui-") == true
      else { exit(134) }
      statusMenu.install(true)
      func ready(_ inMenu: Bool = false, _ attempt: Int = 0) {
        guard attempt < 200 else { exit(135) }
        let w = self.windows.first
        let settled = inMenu
          ? self.windows.isEmpty && self.statusMenu.menuBarOnly && !self.settings.restarting
          : w?.active?.catalogBusy == false && w?.tab?.running == false
            && w?.tab?.rows.isEmpty == false && !self.statusMenu.menuBarOnly
        guard settled && self.pendingCloses == 0 else {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { ready(inMenu, attempt + 1) }
          return
        }
        precondition(self.statusMenu.enabled && NSApp.activationPolicy() == .accessory)
        print(inMenu ? "lifecycle:menu" : "lifecycle:ready")
        fflush(stdout)
        DispatchQueue.global().async {
          guard let command = readLine() else { exit(136) }
          DispatchQueue.main.async {
            let menu = self.statusMenu.menu
            func invoke(_ key: String) {
              guard let i = menu.items.firstIndex(where: { $0.identifier?.rawValue == key })
              else { exit(137) }
              menu.performActionForItem(at: i)
            }
            switch command {
            case "connectionEdit":
              guard let w else { exit(142) }
              self.checkLiveConnection(w) { ready() }
            case "close":
              w?.window?.performClose(nil)
              ready(true)
            case "restore":
              invoke("status.restore")
              ready()
            case "closeWithoutMenu":
              self.statusMenu.install(false)
              precondition(!self.statusMenu.enabled)
              w?.window?.performClose(nil)
            case "restart":
              precondition(inMenu && self.windows.isEmpty)
              self.respondToAlert(true)
              self.settings.restart()
              ready(true)
            case "refusedQuit":
              guard let tab = w?.tab, !tab.lease.isEmpty else { exit(140) }
              let before = tab.lease
              guard let ws = w?.active else { exit(140) }
              let tool = RelationshipBrowser(SchemaMap(columns: [], foreignKeys: []), table: "")
              guard let panel = ws.openPage(.relationships, title: "Map", content: Panel(Design.canvas),
                                            retaining: tool) else { exit(140) }
              tab.changed = true
              let sql = tab.editor.string
              var approval: NSWindow?
              let observer = Timer(timeInterval: 0.02, repeats: true) { timer in
                guard let alert = NSApp.modalWindow, alert !== approval else { return }
                if approval == nil {
                  precondition(alert.title == L("close.quit"))
                  approval = alert
                  NSApp.stopModal(withCode: .alertFirstButtonReturn)
                  return
                }
                precondition(alert.title == L("status.quitFailed"))
                timer.invalidate()
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
                DispatchQueue.main.async {
                  precondition(!self.terminating && w?.tab === tab && tab.lease == before)
                  precondition(!tab.closedSession && !tab.statusUnknown && tab.changed && tab.editor.string == sql)
                  precondition(ws.activeTool === panel && panel.presented && panel.source === tab)
                  tab.changed = false
                  panel.cancelOperation(nil)
                  precondition(!panel.presented && ws.current === tab)
                  precondition(!NSApp.windows.contains { $0.windowController is Settings })
                  ready()
                }
              }
              RunLoop.main.add(observer, forMode: .modalPanel)
              NSApp.terminate(nil)
            case "offlineCatalog":
              // A live catalog handle can outlast a crashed MySQL helper.
              // Only the open is simulated. Quit must deliver the real failed
              // release without starting another helper or stranding the UI.
              guard let ws = w?.active, ws.directory == nil else { exit(141) }
              let browser = CatalogBrowser(workspace: ws, refresh: false) { request, reply in
                switch request.str("op") {
                case "catalogOpen": reply(.success(["catalog": "offline"]))
                case "catalogRelease": RPC.catalog(request, reply)
                default: break
                }
              }
              ws.directory = browser
              browser.start()
              precondition(browser.service.ready)
              let reader = CatalogReader(profile: ws.profile, database: "", sql: "SHOW DATABASES") {
                request, reply in
                if request.str("op") == "start" {
                  reply(.success(["job": "offline"]))
                } else {
                  RPC.catalog(request, reply)
                }
              }
              ws.databaseReader = reader
              self.pendingCloses += 1
              reader.onFinish = { [weak app = self] issue in
                precondition((issue as? PierError)?.serviceOffline == true)
                app?.finishedClose(issue?.localizedDescription)
              }
              reader.start { _, _, _ in }
              NSApp.terminate(nil)
            case "quit":
              guard let app = NSApp.mainMenu?.items.first?.submenu,
                let i = app.items.firstIndex(where: {
                  $0.keyEquivalent == "q" && $0.keyEquivalentModifierMask == .command
                })
              else { exit(138) }
              app.performActionForItem(at: i)
            case "menuQuit": invoke("status.exit")
            default: exit(139)
            }
          }
        }
      }
      ready()
    }

    func checkMenuBar(_ w: MainWindow) {
      let status = statusMenu
      status.install(true)
      guard let folder = previewFolder,
        let button = status.item?.button, let mark = button.image, let ws = w.active
      else { exit(121) }
      precondition(mark.isTemplate && mark.size.width == 18 && status.item?.menu === status.menu)
      precondition(StatusMenu.serviceTitle(nil) == L("status.unavailable"))
      precondition(StatusMenu.serviceTitle(["running": false]) == L("status.off"))
      precondition(StatusMenu.serviceTitle(["running": true, "mode": "cli"]) == L("status.cliOnly"))
      status.install(true)
      precondition(button === status.item?.button)
      status.menuWillOpen(status.menu)
      ws.newTab(sql: "SELECT 1042 AS preserved", draft: true)
      guard let tab = w.tab else { exit(122) }
      let range = NSRange(location: 7, length: 4)
      tab.editor.setSelectedRange(range)
      func invoke(_ id: String) {
        let menu = status.menu
        status.menuWillOpen(menu)
        guard let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == id }) else {
          exit(123)
        }
        menu.update()
        guard menu.items[index].isEnabled, !menu.items[index].isHidden else {
          print("disabled", id)
          exit(124)
        }
        menu.performActionForItem(at: index)
      }
      func finish(_ attempt: Int) {
        guard attempt < 140 else {
          print("menu restore timeout")
          exit(125)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
          guard let new = self.windows.first, new !== w, let active = new.active, let t = new.tab,
            !active.catalogBusy && !t.running && !t.rows.isEmpty && self.pendingCloses == 0
          else {
            finish(attempt + 1)
            return
          }
          precondition(self.windows.count == 1 && !t.closedSession && t !== tab)
          precondition(!status.menuBarOnly)
          status.install(false)
          status.setMenuBarOnly(true)
          precondition(status.item == nil && !status.menuBarOnly)
          status.install(true)
          precondition(status.item?.button?.image != nil)
          print(
            "QA: status item, MCP state, hide, exact draft and selection restore, close cancellation, settings and window recreation OK"
          )
          NSApp.terminate(nil)
        }
      }
      func checkProbe(_ attempt: Int) {
        guard attempt < 90 else { exit(126) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
          if status.probing {
            checkProbe(attempt + 1)
            return
          }
          precondition(status.service.title.hasPrefix(L("ui.mcp_service_running")))
          let names = status.menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
          let url = URL(fileURLWithPath: folder).appendingPathComponent(
            Language.current.locale + "-status.txt")
          do {
            try Data(names.joined(separator: "\n").utf8).write(
              to: url, options: .withoutOverwriting)
          } catch { exit(127) }
          func verifyRestore(_ trial: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
              guard !NSApp.isHidden, w.window?.isVisible == true else {
                if trial >= 79 {
                  print(
                    "QA restore timeout. Hidden", NSApp.isHidden, "visible",
                    w.window?.isVisible == true,
                    "same tab", w.tab === tab, "dirty", tab.changed, "range",
                    tab.editor.selectedRange())
                  exit(129)
                }
                verifyRestore(trial + 1)
                return
              }
              guard w.tab === tab else {
                print("Restored another tab")
                exit(130)
              }
              guard tab.changed else {
                print("Restored tab lost dirty flag")
                exit(131)
              }
              guard tab.editor.selectedRange() == range else {
                print("Restored selection", tab.editor.selectedRange(), "expected", range)
                exit(132)
              }
              guard tab.editor.string == "SELECT 1042 AS preserved" else { exit(133) }
              precondition(!status.menuBarOnly)
              print("QA: menu restored original visible window after", trial + 1, "polls")
              self.respondToAlert(false)
              w.window?.performClose(nil)
              precondition(self.windows.contains(where: { $0 === w }) && w.tab === tab)
              tab.changed = false
              ws.closeCurrent()
              invoke("status.settings")
              precondition(self.settings.page == 3 && self.settings.window?.isVisible == true)
              if let settings = self.settings.window {
                let sheet = NSPanel(
                  contentRect: .init(x: 0, y: 0, width: 260, height: 110),
                  styleMask: [.titled], backing: .buffered, defer: false)
                sheet.animationBehavior = .none
                sheet.alphaValue = 0
                sheet.ignoresMouseEvents = true
                settings.beginSheet(sheet)
                self.settings.present(1)
                precondition(settings.attachedSheet === sheet && self.settings.page == 3)
                settings.endSheet(sheet)
              }
              w.window?.performClose(nil)
              precondition(self.windows.isEmpty && status.enabled && !status.menuBarOnly)
              self.settings.window?.performClose(nil)
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                precondition(status.menuBarOnly && status.item?.button != nil)
                invoke("status.restore")
                finish(0)
              }
            }
          }
          func verifyHide(_ trial: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
              guard NSApp.isHidden else {
                if trial >= 79 {
                  print("menu hide failed")
                  exit(128)
                }
                verifyHide(trial + 1)
                return
              }
              precondition(status.menuBarOnly)
              invoke("status.restore")
              verifyRestore(0)
            }
          }
          invoke("status.collapse")
          verifyHide(0)
        }
      }
      checkProbe(0)
    }
  }
#endif
