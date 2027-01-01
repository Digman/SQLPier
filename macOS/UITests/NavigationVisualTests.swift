#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func menuKey(_ w: MainWindow, _ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
      let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.window!.windowNumber,
        context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
      return NSApp.mainMenu!.performKeyEquivalent(with: event)
    }

    func checkSessionGuards(_ w: MainWindow, _ ws: Workspace, _ tab: QueryPane) {
      precondition(ws.current === tab && w.active === ws && tab.profile.str("id") == "demo")
      ws.newTab(sql: "SELECT 1", draft: true)
      let a = ws.current!
      respondToAlert(false)
      w.disconnect()
      precondition(w.active === ws && ws.current === a && a.changed)
      a.running = true
      respondToAlert(true)
      w.strip.closeConnection?(w.workspaces.firstIndex(where: { $0 === ws })!)
      precondition(w.active === ws && ws.current === a && a.running)
      a.running = false
      let disconnect = w.connectionMenu(ws).items.first { $0.identifier?.rawValue == "ui.disconnect" } as! CommandItem
      precondition(disconnect.validateMenuItem(disconnect))
      respondToAlert(false)
      disconnect.invoke()
      precondition(w.active === ws && ws.current === a && a.changed)
      print("QA: disconnect cancel, active query and context action OK")
      checkCloseDrift(whileConfirming: { ws.newTab(sql: "SELECT 2", draft: true) }) {
        ws.closeCurrent()
      }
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
      let comment = "/* note */   "
      a.editor.string = comment + "\nSELECT 2;"
      a.editor.setSelectedRange(.init(location: comment.utf16.count, length: 0))
      let run = a.editorMenu(NSMenu()).items.first {
        $0.identifier?.rawValue == "ui.run_selection_or_current"
      } as! CommandItem
      precondition(run.validateMenuItem(run))
      run.invoke()
      let prior = menuTestWindow
      menuTestWindow = w
      w.focus(.editor)
      let tool = w.toolbar(w.nativeBar, itemForItemIdentifier: .init("ui.run"), willBeInsertedIntoToolbar: true)!
      precondition(w.validateToolbarItem(tool) && menuKey(w, "r", 15, .command))
      w.invokeTool(tool)
      precondition(calls.isEmpty && a.editor.selectedRange().location == comment.utf16.count)
      let delivery = a.sendSubmission
      var submitted = [String]()
      a.sendSubmission = { request, reply in
        precondition(request.str("op") == "start" && request.flag("editorRun"))
        submitted.append(request.str("sql"))
        reply(.failure(PierError(L("error.policy"), policy: true, serverReply: true)))
      }
      a.editor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
        replacementRange: NSRange(location: 0, length: 0))
      precondition(a.editor.hasMarkedText() && !a.canRunEditor)
      _ = menuKey(w, "r", 15, .command)
      a.run(all: true)
      precondition(submitted.isEmpty && w.window?.firstResponder === a.editor)
      a.editor.insertText("", replacementRange: a.editor.markedRange())
      precondition(!a.editor.hasMarkedText())
      let adjacent = "/* note */SELECT 2;"
      a.editor.string = adjacent
      a.editor.setSelectedRange(.init(location: "/* note */".utf16.count, length: 0))
      precondition(menuKey(w, "r", 15, .command) && submitted == [adjacent])
      menuTestWindow = prior
      a.sendSubmission = delivery
      print("QA: comment-only line ignored by menu, editor context and toolbar, adjacent SQL submitted once")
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

    func checkResultSwitches(_ w: MainWindow, _ tab: QueryPane) {
      let prior = menuTestWindow
      menuTestWindow = w
      defer { menuTestWindow = prior }
      let edit = tab.gridEditing, keys = Shortcuts.shared
      let number = tab.requestNumber, job = tab.job, set = tab.set
      func command(_ menu: NSMenu, _ key: String) -> CommandItem {
        menu.items.first { $0.identifier?.rawValue == key } as! CommandItem
      }
      let beforeEdit = command(tab.outputMenu("", index: set), "grid.showText")
      let oldView = command(tab.viewMenu(), "classic.grid")
      precondition(beforeEdit.validateMenuItem(beforeEdit) && keys.isAvailable("menu.toggleResults"))
      tab.grid.selectRowIndexes([0], byExtendingSelection: false)
      edit.begin(0, 2)
      guard let input = edit.editor?.currentEditor() as? NSTextView else { exit(240) }
      input.selectAll(nil)
      input.insertText("unsaved", replacementRange: input.selectedRange())
      let draft = edit.draft!.id, selected = tab.grid.selectedRowIndexes
      let focus = tab.window?.firstResponder
      precondition(edit.hasEdits && focus === input)
      input.setSelectedRange(.init(location: 1, length: 3))
      for action in [
        beforeEdit, command(tab.outputActions(), "grid.showText"), command(tab.viewMenu(), "classic.text"),
        command(tab.outputMenu("ui.history"), "grid.showSection"),
        command(tab.outputMenu("classic.profiler"), "menu.queryReport"),
      ] {
        precondition(!action.validateMenuItem(action))
        action.invoke()
      }
      for key in ["nav.output.9", "ui.history", "menu.queryReport", "classic.text", "menu.toggleResults"] {
        precondition(!keys.isAvailable(key))
        keys.invoke(key)
      }
      w.navigate(9, connections: false)
      _ = menuKey(w, "9", 25, [.option, .command])
      _ = menuKey(w, "l", 37, [.control, .command])
      tab.resultTabs.buttons[set].performClick(nil)
      tab.resultTabs.buttons.last!.performClick(nil)
      precondition(input.selectedRange() == NSRange(location: 1, length: 3))
      precondition(edit.message == L("gridEdit.finish"))
      precondition(tab.window?.firstResponder === focus && edit.editor?.currentEditor() === input)
      precondition(edit.hasEdits && edit.draft?.id == draft && input.string == "unsaved")
      edit.finishEditor()
      precondition(!tab.showResult(set, text: true) && !tab.changeView(true) && !tab.showSection("ui.history"))
      precondition(!tab.textMode && tab.mode.isEmpty && tab.canUseGrid && !edit.isHidden && edit.hasEdits)
      precondition(tab.requestNumber == number && tab.job == job && tab.grid.selectedRowIndexes == selected)
      edit.discard()
      precondition(keys.isAvailable("menu.toggleResults") && keys.isAvailable("nav.output.9"))
      command(tab.outputActions(), "grid.showText").invoke()
      precondition(tab.textMode && tab.requestNumber == number + 1)
      beforeEdit.invoke()
      precondition(!oldView.validateMenuItem(oldView))
      oldView.invoke()
      precondition(tab.textMode && tab.requestNumber == number + 1)
      precondition(menuKey(w, "l", 37, [.control, .command]))
      precondition(!tab.textMode && tab.canUseGrid && !edit.isHidden)
      precondition(!tab.needsProjection && tab.summary.isHidden)
      tab.filter.stringValue = "no-such-tenant"
      tab.applyFilter()
      let zero = L("grid.filtered", ["shown": 0.formatted(), "total": tab.resultRows.formatted()])
      precondition(tab.display.isEmpty && tab.pager.isHidden && !tab.summary.isHiddenOrHasHiddenAncestor)
      precondition(tab.summary.stringValue.contains(zero) && !tab.summary.frame.intersects(edit.frame))
      tab.filter.stringValue = ""
      tab.applyFilter()
      precondition(tab.summary.isHidden && tab.display.count == 1 && tab.pager.isHidden)
      precondition(menuKey(w, "9", 25, [.option, .command]))
      precondition(tab.mode == "ui.history" && tab.job == job && tab.history.count == 1)
      print("QA: SQL result menu, live editor, staged row, stale command, output focus and undo recovery OK")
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
      let prior = menuTestWindow
      menuTestWindow = w
      let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
        isARepeat: false, keyCode: 15)!
      let left = tab.job, right = peer.current?.job
      let hidden = peer.side.isHidden
      peer.side.isHidden = false
      peer.split.adjustSubviews()
      precondition(window.makeFirstResponder(peer.tree) && routeViewShortcut(key))
      peer.side.isHidden = hidden
      peer.split.adjustSubviews()
      precondition(w.active === peer && !w.editorHasFocus && tab.job == left && peer.current?.job == right)
      w.selectFocus(ws)
      menuTestWindow = prior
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
