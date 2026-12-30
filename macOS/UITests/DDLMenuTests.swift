#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    private func checkObjectCopy(_ ws: Workspace, _ node: Node, _ window: NSWindow) {
      let tree = ws.tree, before = window.firstResponder, hidden = ws.side.isHidden
      let board = NSPasteboard.withUniqueName()
      tree.namePasteboard = board
      defer {
        tree.namePasteboard = .general
        board.releaseGlobally()
        ws.side.isHidden = hidden
        window.makeFirstResponder(before)
      }
      ws.side.isHidden = false
      precondition(window.makeFirstResponder(tree))
      let command = NSApp.mainMenu!.items.compactMap(\.submenu).flatMap(\.items).first {
        $0.action == #selector(BrowserTree.copyObjectName(_:)) && $0.keyEquivalent == "c"
      }!
      precondition(command.target == nil && command.keyEquivalentModifierMask == .command)
      precondition(tree.validateUserInterfaceItem(command))
      let menu = ws.objectMenu(node)
      let name = menu.items.first { $0.identifier?.rawValue == "ctx.copyName" } as! CommandItem
      precondition(name.keyEquivalent == "c" && name.keyEquivalentModifierMask == .command)
      name.invoke()
      precondition(board.string(forType: .string) == node.title)
      board.clearContents()
      precondition(window.firstResponder!.tryToPerform(command.action!, with: command))
      precondition(board.string(forType: .string) == node.title && window.firstResponder === tree)
      // Route the real key equivalent to this window's responder in the background test app.
      let shortcuts = NSMenu(), copy = command.copy() as! NSMenuItem
      copy.target = window.firstResponder
      shortcuts.addItem(copy)
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: 0, windowNumber: window.windowNumber, context: nil,
        characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8)!
      board.clearContents()
      precondition(shortcuts.performKeyEquivalent(with: event))
      precondition(board.string(forType: .string) == node.title)
      let count = board.changeCount
      ws.side.isHidden = true
      precondition(!tree.validateUserInterfaceItem(command))
      tree.copyObjectName(command)
      ws.side.isHidden = false
      let owner = ws.owner!
      owner.active = nil
      precondition(!tree.validateUserInterfaceItem(command) && !name.validateMenuItem(name))
      name.invoke()
      tree.copyObjectName(command)
      owner.active = ws
      precondition(board.changeCount == count && name.validateMenuItem(name))
      precondition(window.makeFirstResponder(ws.current!.editor))
      precondition(!tree.validateUserInterfaceItem(command))
      tree.copyObjectName(command)
      precondition(board.changeCount == count)
      for kind in ["group", "category", "indexes", "fields", "noMatch", "more", "edge", "server"] {
        precondition(Node("label", kind).copyableName == nil)
      }
      for kind in ["database", "pending", "view", "table", "column", "asset"] {
        let raw = "a`b.中文🌊e\u{301}"
        tree.copyName(of: Node(raw, kind))
        precondition(SQL.sameName(board.string(forType: .string), raw))
      }
      print("QA: object tree copy, raw names, menu hint, focus and non-object rows OK")
    }

    /// 离线 MySQL：从对象树菜单直达 DDL，分别测量本地打开与回包显示，不计网络。
    func checkDDLMenu(_ ws: Workspace, _ folder: String) {
      guard let node = ws.selected, let shape = ws.shape, let window = ws.window else { preconditionFailure() }
      let sender = ws.schemaSender, theme = window.appearance
      defer { ws.schemaSender = sender; window.appearance = theme }
      var replies = [PreviewReadQueue.Completion]()
      ws.schemaSender = { frame, reply in
        precondition(frame.str("op") == "query" && frame.str("sql") == shape.query(4))
        replies.append(reply)
      }
      checkObjectCopy(ws, node, window)
      precondition(replies.isEmpty)
      func open() -> Structure {
        let menu = ws.objectMenu(node)
        let item = menu.items.first { $0.identifier?.rawValue == "structure.show" } as! CommandItem
        item.invoke()
        let page = ws.inspector!
        precondition(page.page == 4 && ws.activeTool === page.panel)
        page.root.layoutSubtreeIfNeeded()
        page.root.displayIfNeeded()
        return page
      }
      func result(_ sql: String) -> Result<Any, Error> {
        .success(["columns": ["Table", "Create Table"], "rows": [[shape.table, sql]]] as Object)
      }
      let menu = ws.objectMenu(node)
      let keys = menu.items.compactMap { $0.identifier?.rawValue }
      precondition(keys == ["ui.browse", "menu.tablePreview", "ctx.count", "structure.open",
        "ui.indexes", "structure.show", "structure.copy", "ctx.copyName", "ctx.copyFull", "ctx.insert", "menu.sql", "ui.table_tools",
        "menu.refresh", "ui.add_column", "ui.create_index", "menu.renameTable", "ctx.manageTable"])
      let manage = menu.items.last!.submenu!
      let drop = manage.items.last as! CommandItem
      precondition(drop.identifier?.rawValue == "menu.dropTable" && drop.validateMenuItem(drop))
      let tools = ["ui.add_column", "ui.create_index"]
      let changes = tools.map { key in
        menu.items.first { $0.identifier?.rawValue == key } as! CommandItem
      }
      precondition(changes.allSatisfy { $0.validateMenuItem($0) })
      precondition(Set(manage.items.compactMap { $0.identifier?.rawValue }).isDisjoint(with: tools))
      let tab = ws.current!
      checkTransactionMenu(ws.owner!, enabled: true)
      tab.running = true
      precondition(!drop.validateMenuItem(drop))
      precondition(changes.allSatisfy { !$0.validateMenuItem($0) })
      checkTransactionMenu(ws.owner!, enabled: false)
      tab.running = false
      tab.statusUnknown = true
      checkTransactionMenu(ws.owner!, enabled: false)
      tab.statusUnknown = false
      let source = ws.selectedPage!
      source.paused = Panel(Design.canvas)
      checkTransactionMenu(ws.owner!, enabled: false)
      source.paused = nil
      checkTransactionMenu(ws.owner!, enabled: true)
      var profile = ws.profile
      profile["readonly"] = true
      let readOnly = Workspace(profile, owner: ws.owner!, restore: true)
      let readOnlyMenu = readOnly.objectMenu(node)
      for object in [readOnlyMenu, ws.objectMenu(Node("ledger_view", "view"))] {
        let sqlMenu = object.items.first { $0.identifier?.rawValue == "menu.sql" }!.submenu!
        let actions = Set(object.items.compactMap { $0.identifier?.rawValue })
        precondition(actions.isDisjoint(with: tools + ["ctx.manageTable", "menu.renameTable"]))
        precondition(actions.contains("ui.indexes") == (object === readOnlyMenu))
        let templates = sqlMenu.items.compactMap { $0.identifier?.rawValue }
        precondition(templates == ["SELECT", "menu.builder", "menu.dataSearch"])
      }
      let sql = "CREATE TABLE `\(node.title)` (\n  `id` bigint NOT NULL,\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB;"
      let start = DispatchTime.now().uptimeNanoseconds
      let page = open()
      let opened = (DispatchTime.now().uptimeNanoseconds - start) / 1000
      checkTransactionMenu(ws.owner!, enabled: false)
      precondition(!page.ready && page.status.stringValue.isEmpty && replies.count == 1)
      precondition(page.saveColumns.superview == nil && !page.panel.canSaveWorkPage)
      precondition(open() === page && replies.count == 1)
      let arrival = DispatchTime.now().uptimeNanoseconds
      replies[0](result(sql))
      page.root.displayIfNeeded()
      let ready = (DispatchTime.now().uptimeNanoseconds - arrival) / 1000
      let text = page.text
      func colored(_ offset: Int) -> Bool {
        text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil) as? NSColor == Design.keyword
      }
      precondition(text.string == sql && page.ready && colored(0) && !text.isEditable)
      for (theme, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        window.appearance = NSAppearance(named: theme)
        snapshot(page.root, "ddl-direct-" + suffix, folder)
        precondition(colored((sql as NSString).range(of: "PRIMARY KEY").location))
      }
      let long = "CREATE TABLE `\(node.title)` (\n" + (0..<1100).map {
        "  `column_\($0)` varchar(255) NOT NULL COMMENT 'Wide sample data row \($0)'"
      }.joined(separator: ",\n") + "\n) ENGINE=InnoDB;"
      let prior = menuTestWindow
      menuTestWindow = ws.owner
      let before = ws.refreshID
      let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
        isARepeat: false, keyCode: 15)!
      precondition(window.makeFirstResponder(page.text))
      precondition(routeViewShortcut(shortcut) && ws.refreshID == before && page.text.string == sql)
      menuTestWindow = prior
      precondition(replies.count == 2 && !page.copySQL.isEnabled)
      replies[1](result(long))
      page.root.displayIfNeeded()
      precondition(long.utf16.count > SQLPreview.highlightLimit && colored(0) && text.string == long)
      let selection = NSRange(location: 7, length: 5)
      text.setSelectedRange(selection)
      let samples = (0..<7).map { _ -> UInt64 in
        let before = DispatchTime.now().uptimeNanoseconds
        precondition(open() === page)
        return (DispatchTime.now().uptimeNanoseconds - before) / 1000
      }.sorted()
      precondition(text.selectedRange() == selection && replies.count == 2)
      print("QA DDL µs: initial", opened, "reply", ready, "wide repeat median", samples[3], "double-click requests 1")
      let tail = (long as NSString).range(of: "ENGINE")
      text.scrollRangeToVisible(tail)
      text.viewWillDraw()
      precondition(colored(tail.location) && text.string == long)
      let origin = text.visibleRect.origin
      precondition(open() === page && text.visibleRect.origin == origin && replies.count == 2)
      page.refresh()
      page.refresh()
      precondition(replies.count == 4)
      replies[2](result(long))
      precondition(!page.ready && !page.copySQL.isEnabled && text.string == long)
      replies[3](.failure(PierError("Offline fixture")))
      precondition(!page.ready && !page.copySQL.isEnabled && !page.status.stringValue.isEmpty)
      precondition(open() === page && replies.count == 5)
      replies[4](result(sql))
      precondition(page.ready && colored(0))
      ws.invalidateInfo(from: ws.current)
      precondition(!page.copySQL.isEnabled && open() === page && replies.count == 6)
      ws.refreshID += 1
      precondition(!drop.validateMenuItem(drop))
      precondition(changes.allSatisfy { !$0.validateMenuItem($0) })
      replies[5](result(long))
      precondition(!page.ready && text.string.isEmpty && !page.copySQL.isEnabled)
      precondition(open() === page && replies.count == 7)
      ws.detachPage()
      precondition(page.panel.surface == nil && page.text.window === page.panel)
      checkTransactionMenu(ws.owner!, enabled: true)
      replies[6](result(sql))
      precondition(page.ready && page.canRefreshView)
      page.refreshView()
      precondition(replies.count == 8 && !page.ready && !page.copySQL.isEnabled)
      page.dismiss()
      replies[7](result(sql))
      precondition(!page.ready && !page.panel.presented)

      // The first-level menu must wait for both reads, even if the user switches tabs.
      for fieldsFirst in [true, false] {
        SchemaStore.shared.invalidate(in: ws, tab: tab, shape: shape)
        var reads = [String: PreviewReadQueue.Completion]()
        ws.schemaSender = { frame, reply in
          precondition(frame.str("op") == "query")
          reads[frame.str("sql")] = reply
        }
        let add = ws.objectMenu(node).items.first { $0.identifier?.rawValue == "ui.add_column" } as! CommandItem
        precondition(add.validateMenuItem(add))
        add.invoke()
        let fields = ws.inspector!
        let metadata: Object = [
          "columns": ["Field", "Type", "Collation", "Null", "Key", "Default", "Extra", "Privileges", "Comment"],
          "rows": [["id", "bigint", NSNull(), "NO", "PRI", NSNull(), "", "", ""]] as Cells,
        ]
        precondition(reads.count == 2 && fields.addWhenReady && fields.activeCell == nil)
        for index in fieldsFirst ? [0, 4] : [4, 0] {
          if fieldsFirst && index == 4 { ws.select(0) }
          reads.removeValue(forKey: shape.query(index))!(index == 0 ? .success(metadata) : result(sql))
        }
        if fieldsFirst {
          precondition(fields.activeCell == nil && fields.addWhenReady)
          fields.panel.displayTool()
        }
        precondition(fields.panel.toolContent === fields.root && !fields.addWhenReady)
        precondition(fields.grid.rows.count == 2 && fields.grid.table.selectedRow == 1)
        precondition(fields.activeCell?.textField?.currentEditor() != nil && !fields.hasInlineChanges)
        fields.activeCell?.finish(cancel: true)
        fields.dismiss()
        precondition(!fields.panel.presented && reads.isEmpty)
      }
      print("QA: Add Column from the object menu waits for metadata and restores focus after a tab switch")
    }
  }
#endif
