#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkMenuBar(_ w: MainWindow) {
      let status = statusMenu
      status.install(true)
      guard let folder = previewFolder,
        let button = status.item?.button, let mark = button.image, let ws = w.active
      else { exit(121) }
      precondition(mark.isTemplate && mark.size.width == 18 && status.item?.menu === status.menu)
      precondition(StatusMenu.serviceTitle(nil) == L("status.unavailable"))
      precondition(StatusMenu.serviceTitle(["running": false]) == L("status.off"))
      status.install(true)
      precondition(button === status.item?.button)
      status.menuWillOpen(status.menu)
      ws.newTab(sql: "SELECT 1042 AS preserved", draft: true)
      guard let tab = w.tab else { exit(122) }
      let range = NSRange(location: 7, length: 4)
      tab.editor.setSelectedRange(range)
      func invoke(_ id: String) {
        let menu = status.menu
        guard let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == id }) else {
          exit(123)
        }
        menu.update()
        guard menu.items[index].isEnabled else {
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
