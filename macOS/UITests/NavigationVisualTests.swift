#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkSessionGuards(_ w: MainWindow, _ ws: Workspace, _ tab: QueryPane) {
      precondition(ws.current === tab && w.active === ws && tab.profile.str("id") == "demo")
      ws.newTab(sql: "SELECT 1", draft: true)
      let a = ws.current!
      RunLoop.main.perform(inModes: [.modalPanel]) {
        guard NSApp.modalWindow != nil else { exit(225) }
        ws.newTab(sql: "SELECT 2", draft: true)
        NSApp.stopModal(withCode: .alertFirstButtonReturn)
      }
      ws.closeCurrent()
      precondition(ws.current !== a && ws.current?.changed == true && a.changed)
      precondition(ws.tabs.contains(where: { $0 === a }))
      ws.current?.changed = false
      ws.closeCurrent()
      precondition(ws.current === a)
      a.bottom.isHidden = true
      var rejected = 0
      a.sendSubmission = { request, result in
        rejected += 1
        precondition(!request.flag("confirmed") && !request.flag("editorRun"))
        result(.failure(PierError(L("error.policy"), policy: true, serverReply: true)))
      }
      a.runSQL("SELECT @restricted")
      precondition(rejected == 1 && !a.bottom.isHidden && a.mode == "ui.messages")
      precondition(a.detail.string.contains(L("error.policy")) && a.failed)
      var calls = [String]()
      a.sendSubmission = { request, result in
        if request.str("op") == "start" {
          precondition(
            request.flag("editorRun") && request.flag("confirmed") && request.str("sql") == "BEGIN")
        }
        calls.append(request.str("op"))
        result(.failure(PierError("dropped")))
      }
      let menu = a.editorMenu(NSMenu())
      let item =
        menu.items.first { $0.identifier?.rawValue == "ui.run_selection_or_current" }
        as! CommandItem
      a.editor.setSelectedRange(.init(location: 0, length: 6))
      precondition(!item.validateMenuItem(item))
      item.invoke()
      precondition(calls.isEmpty)
      a.changed = false
      a.editor.string = "BEGIN"
      a.run(all: true)
      precondition(a.missingReceipt && !a.checkStatus.isHidden && !a.running && !a.canRunEditor)
      let previous = a.dbName
      a.dbName = ""
      precondition(!a.canAdoptDatabase && w.permits("query.readStatus"))
      a.dbName = previous
      let second = QueryPane(ws, "B", sql: "")
      second.closeRisk.willSend(confirmed: true)
      let both = SessionCloseReview(tabs: [a, second], subset: true, connection: nil)!
      precondition(both.message.contains(L("close.otherTransactions")))
      a.runSQL("SELECT 2")
      a.checkStatus.performClick(nil)
      precondition(calls == ["start", "receipt", "receipt"])
      let review = SessionCloseReview(tabs: [a], subset: true, connection: nil)
      precondition(review?.message == L("close.receiptMissing") && !a.canUseGrid)
      respondToAlert(false)
      ws.closeCurrent()
      precondition(ws.current === a)
      respondToAlert(true)
      ws.closeCurrent()
      precondition(ws.current === tab)
      print(
        "QA: direct execution, unrelated draft, stale editor menu, dropped start reply, manual readback with no replay and explicit abandon OK"
      )
    }

    func checkNavigation(_ w: MainWindow, _ ws: Workspace, _ tab: QueryPane, _ peer: Workspace) {
      guard let window = w.window, w.workspaces.first === ws, w.workspaces.last === peer else {
        exit(227)
      }
      precondition(w.position(8, connections: true) == nil)
      precondition(
        w.position(0, connections: false) == nil && w.position(10, connections: false) == nil)
      let task = Progress(totalUnitCount: 20)
      tab.selectionRead = (task, tab.summary.stringValue)
      w.navigate(9, connections: true)
      precondition(task.isCancelled && tab.selectionRead == nil)
      precondition(w.active === peer && w.peer === ws)
      w.navigate(1, connections: true)
      precondition(w.active === ws && w.peer === peer && w.tab === tab)
      ws.focusSearch(.databases)
      precondition(!ws.side.isHidden && ws.searchScope == .databases)
      if window.isKeyWindow && NSApp.isActive {
        precondition(ws.canFinishSearch)
      }
      ws.focusSearch(.combined)
      w.focus(.objects)
      precondition(!ws.side.isHidden && window.firstResponder === ws.tree)
      let width = tab.bottom.frame.width
      for size: CGFloat in [247, 313, 540, 765, width] {
        tab.bottom.setFrameSize(.init(width: size, height: tab.bottom.frame.height))
        tab.layoutRegions()
        precondition(!tab.viewChoice.isHidden && tab.viewChoice.frame.maxX < tab.back.frame.minX)
        precondition(tab.resultTabs.frame.maxX < tab.resultMore.frame.minX)
        precondition(tab.viewMenu().items.count == 2)
        let actions = Set(tab.outputActions().items.compactMap { $0.identifier?.rawValue })
        precondition(
          actions.isSuperset(of: [
            "ui.copy_selection", "ui.inspect_field", "ui.edit_rows", "ui.export_results",
          ]))
        if !tab.scope.isHidden && !tab.filter.isHidden {
          precondition(tab.scope.frame.maxX <= tab.filter.frame.minX)
        }
      }
      w.navigate(9, connections: false)
      precondition(tab.mode == "ui.history" && window.firstResponder === tab.detail)
      w.navigate(1, connections: false)
      precondition(tab.mode.isEmpty && window.firstResponder === tab.grid)
      w.focus(.editor)
      precondition(window.firstResponder === tab.editor)
      ws.side.isHidden = true
      ws.split.adjustSubviews()
      print(
        "QA: first and last connections, split pair, invalid positions, history, grid, tree and editor focus OK"
      )
    }
  }
#endif
