#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// stopModal 后旧窗口可能仍是 modalWindow；只响应每个窗口实例一次。
    func checkCloseDrift(whileConfirming change: @escaping () -> Void, close: () -> Void) {
      checkConfirmationDrift(warning: L("close.changed"), accept: .alertFirstButtonReturn,
        whileConfirming: change, perform: close)
    }

    func checkConfirmationDrift(warning: String, accept: NSApplication.ModalResponse,
      whileConfirming change: @escaping () -> Void, perform: () -> Void) {
      var confirmation: NSWindow?
      var warned = false
      let responder = Timer(timeInterval: 0.02, repeats: true) { timer in
        guard let panel = NSApp.modalWindow, panel !== confirmation else { return }
        if confirmation == nil {
          precondition(panel.title != warning)
          confirmation = panel
          change()
          NSApp.stopModal(withCode: accept)
        } else {
          precondition(panel.title == warning, "Unexpected alert: \(panel.title)")
          warned = true
          timer.invalidate()
          NSApp.stopModal(withCode: .alertFirstButtonReturn)
        }
      }
      RunLoop.main.add(responder, forMode: .modalPanel)
      perform()
      responder.invalidate()
      precondition(confirmation != nil && warned)
    }

    func checkCloseRequests(_ owner: MainWindow, _ ws: Workspace, _ tab: QueryPane, _ folder: String) {
      let other = MainWindow()
      let peer = Workspace(ws.profile, owner: other, restore: true)
      peer.database = ws.database
      peer.newTab(sql: "SELECT 3", draft: true)
      other.workspaces.append(peer)
      other.activate(peer)
      other.window?.alphaValue = 0
      other.window?.ignoresMouseEvents = true
      defer { other.window?.orderOut(nil) }
      func map(_ ws: Workspace) -> ToolPanel {
        let controller = RelationshipBrowser(SchemaMap(columns: [], foreignKeys: []), table: "")
        return ws.openPage(.relationships, title: "Map", content: Panel(Design.canvas), retaining: controller)!
      }
      let expired = QueryPane(ws, "Closed", sql: "")
      expired.closeRisk.willSend(confirmed: true)
      expired.closedSession = true
      expired.statusUnknown = true
      let expiredReview = SessionCloseReview(tabs: [expired], subset: true, connection: nil)
      precondition(expiredReview?.message == L("close.verifySession"))
      let first = map(ws), second = map(ws)
      let keep = ws.page(for: tab)!
      let foreign = map(peer)
      precondition(owner.windowShouldClose(owner.window!) && first.presented && second.presented)
      ws.newTab(sql: "SELECT 4", draft: true)
      let dirty = ws.current!
      dirty.closeRisk.willSend(confirmed: true)
      peer.designTable()
      let design = other.toolsOpen.last!.controller as! TableDesigner
      design.tableName.stringValue = "orders"
      let quit = CloseRequest(quitting: [owner, other])
      precondition(quit.matches([owner, other]) && !quit.matches([other]))
      let review = quit.review!
      precondition(review.title == L("close.quit"))
      precondition(review.message.contains(L("close.manyBoth", ["count": "2"])))
      precondition(review.message.contains(L("close.structures", ["count": "1"])))
      let dialog = review.dialog()
      precondition(dialog.cancel.keyEquivalent == "\r" && dialog.primary.hasDestructiveAction)
      for (theme, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        dialog.panel.appearance = .init(named: theme)
        snapshot(dialog.root, "quit-" + name, folder)
      }
      respondToAlert(false)
      precondition(!quit.confirm())
      precondition(first.presented && second.presented && foreign.presented && ws.current === dirty)
      checkCloseDrift(whileConfirming: { design.tableName.stringValue = "new_orders" }) {
        precondition(!quit.confirm())
      }
      checkCloseDrift(whileConfirming: { peer.current!.pendingStart = true }) {
        precondition(!quit.confirm())
      }
      respondToAlert(true)
      precondition(!quit.confirm() && design.panel.presented && foreign.presented)
      peer.current!.pendingStart = false
      design.panel.setSubmitting("Busy")
      respondToAlert(true)
      precondition(!quit.confirm() && design.panel.presented)
      design.panel.setSubmitting(nil)
      respondToAlert(true)
      precondition(quit.confirm() && design.panel.presented && first.presented && dirty.changed)
      respondToAlert(false)
      ws.closePages(except: keep, toRight: false)
      precondition(first.presented && second.presented && ws.current === dirty && ws.pageCount == 4)
      checkCloseDrift(whileConfirming: { ws.page(for: dirty)!.pinned = true }) {
        ws.closePages(except: keep, toRight: false)
      }
      precondition(ws.pageCount == 4 && ws.current === dirty)
      ws.page(for: dirty)!.pinned = false
      respondToAlert(true)
      ws.closePages(except: keep, toRight: false)
      precondition(!first.presented && !second.presented && ws.pageCount == 1 && ws.current === tab)
      precondition(foreign.presented && design.panel.presented && other.toolsOpen.count == 2)
      design.panel.detachFromPage()
      precondition(design.panel.surface == nil && design.panel.presented)
      respondToAlert(false)
      other.disconnectAll()
      precondition(design.panel.presented && foreign.presented && other.active === peer)
      respondToAlert(true)
      other.disconnectAll()
      precondition(!design.panel.presented && !foreign.presented && other.toolsOpen.isEmpty && other.active == nil)
      let receipt = map(ws)
      receipt.showReceipt("Unknown", sql: "ALTER TABLE orders ADD amount INT")
      precondition(CloseRequest(owner, [ws]).review?.message == L("close.toolReceipt"))
      respondToAlert(false)
      precondition(!owner.windowShouldClose(owner.window!) && receipt.showingReceipt && receipt.presented)
      receipt.cancelOperation(nil)
      precondition(ws.current === tab && ws.pageCount == 1 && owner.toolsOpen.isEmpty)
      print("QA: one quit review across windows, drift, detached forms, receipts and atomic batch close OK")
    }
  }
#endif
