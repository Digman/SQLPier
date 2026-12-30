#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    private func checkSnippetMenuTarget(_ tab: QueryPane) {
      let editor = tab.editor, ws = tab.workspace!, owner = ws.owner!
      let selection = editor.selectedRanges, text = editor.string
      defer { editor.selectedRanges = selection }
      let first = NSRange(location: 0, length: 1)
      editor.setSelectedRange(first)
      let assist = NSApp.mainMenu!.items.compactMap(\.submenu).flatMap(\.items).first {
        $0.identifier?.rawValue == "editor.assist"
      }!.submenu!
      assist.delegate?.menuNeedsUpdate?(assist)
      let templates = assist.items.first { $0.identifier?.rawValue == "editor.templates" }!.submenu!
      let item = templates.items.compactMap(\.submenu).flatMap(\.items).first {
        $0.title.hasSuffix("selall")
      } as! CommandItem
      func checkStale() {
        let ranges = editor.selectedRanges
        precondition(!item.validateMenuItem(item))
        item.invoke()
        precondition(SQL.sameName(editor.string, text) && editor.selectedRanges == ranges)
      }
      precondition(item.validateMenuItem(item))
      editor.selectedRanges = [NSValue(range: first), NSValue(range: NSRange(location: 3, length: 1))]
      precondition(editor.selectedRanges.count == 2 && editor.selectedRange() == first)
      checkStale()
      editor.setSelectedRange(first)
      let db = ws.database, doc = tab.dbName
      ws.database = "different"
      checkStale()
      ws.database = db
      tab.dbName = "different"
      checkStale()
      tab.dbName = doc
      // Detaching a page keeps the same pane and editor in a new workspace.
      let detached = Workspace(ws.profile, owner: owner, restore: true)
      detached.database = db
      detached.selectedPage = ws.selectedPage
      owner.active = detached
      tab.workspace = detached
      checkStale()
      tab.workspace = ws
      owner.active = ws
      precondition(item.validateMenuItem(item))
    }

    func checkSnippetLibrary(_ tab: QueryPane, _ window: NSWindow, _ folder: String) {
      precondition(previewFolder != nil && SQLSnippet.custom.isEmpty)
      let editor = tab.editor, original = tab.sendSubmission
      tab.sendSubmission = { _, _ in preconditionFailure("Inserting a snippet submitted SQL") }
      defer { tab.sendSubmission = original }
      func wait(_ condition: () -> Bool, line: UInt = #line) {
        let limit = Date(timeIntervalSinceNow: 2)
        while !condition() && Date() < limit { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01)) }
        if !condition() { print("Snippet sheet did not settle at", line, window.attachedSheet != nil, editor.selectedRange()) }
        precondition(condition(), "Snippet sheet did not settle", line: line)
      }
      func templates() -> NSMenu {
        let menu = tab.editorMenu(NSMenu())
        let edit = menu.items.first { $0.identifier?.rawValue == "editor.assist" }!.submenu!
        return edit.items.first { $0.identifier?.rawValue == "editor.templates" }!.submenu!
      }
      func open() -> SQLSnippetController {
        let manage = templates().items.first { $0.identifier?.rawValue == "editor.manage" } as! CommandItem
        precondition(manage.validateMenuItem(manage))
        manage.invoke()
        wait { window.attachedSheet != nil }
        let sheet = window.attachedSheet!
        sheet.alphaValue = 0
        sheet.ignoresMouseEvents = true
        return sheet.contentViewController as! SQLSnippetController
      }
      func search(_ panel: SQLSnippetController, _ value: String) {
        panel.search.stringValue = value
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: panel.search))
      }
      func edit(_ panel: SQLSnippetController, key: String, sql: String) {
        panel.trigger.stringValue = key
        panel.code.string = sql
        panel.textDidChange(Notification(name: NSText.didChangeNotification, object: panel.code))
      }
      func command(_ panel: SQLSnippetController, _ key: String, _ code: UInt16) {
        let sheet = panel.view.window!
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
          timestamp: 0, windowNumber: sheet.windowNumber, context: nil,
          characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        precondition(sheet.performKeyEquivalent(with: event))
      }
      func suggest(_ key: String) {
        editor.assistant.dismiss()
        editor.string = key
        editor.highlight()
        editor.setSelectedRange(NSRange(location: key.utf16.count, length: 0))
        precondition(window.makeFirstResponder(editor) && editor.canSuggest)
        editor.complete(nil)
      }
      func shot(_ panel: SQLSnippetController, _ dark: Bool, _ size: NSSize, _ name: String) {
        let sheet = panel.view.window!
        sheet.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        sheet.setContentSize(size)
        panel.view.layoutSubtreeIfNeeded()
        precondition(panel.view.bounds.size == size)
        precondition(panel.trigger.frame.minX > panel.name.frame.maxX)
        precondition(panel.trigger.frame.maxX <= panel.trigger.superview!.bounds.width - 16)
        precondition(panel.code.enclosingScrollView!.bounds.height > 160)
        precondition(panel.create.frame.minX == 16 && panel.primary.frame.maxX == size.width - 16)
        precondition(panel.remove.frame.maxX < panel.cancel.frame.minX)
        snapshot(panel.view, name, folder)
      }
      let sample = "orders🌊"
      editor.assistant.dismiss()
      editor.string = sample
      editor.setSelectedRange(NSRange(location: 0, length: sample.utf16.count))
      checkSnippetMenuTarget(tab)
      let commands = templates()
      let available = commands.items.compactMap(\.submenu).flatMap(\.items)
      precondition(available.count == SQLSnippet.available(in: editor.vocabulary).count)
      let old = available.first { $0.title.hasSuffix("selall") } as! CommandItem
      editor.setSelectedRange(.init(location: 0, length: 0))
      old.invoke()
      precondition(editor.string == sample && !old.validateMenuItem(old))
      editor.setSelectedRange(NSRange(location: 0, length: sample.utf16.count))
      let panel = open()
      precondition(!panel.code.isEditable && !panel.remove.isEnabled && panel.duplicate.isEnabled)
      precondition(panel.trigger.stringValue == "selall" && panel.list.numberOfRows == 92)
      panel.group.selectItem(withTitle: SQLSnippet.Group.json.title)
      panel.group.sendAction(panel.group.action, to: panel.group.target)
      precondition(panel.list.numberOfRows == 5 && panel.trigger.stringValue == "jsonget")
      panel.group.selectItem(at: 0)
      panel.group.sendAction(panel.group.action, to: panel.group.target)
      panel.list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
      panel.list.scrollRowToVisible(1)
      precondition(panel.trigger.stringValue == "selall")
      shot(panel, false, panel.minimumSize, "snippets-light")
      search(panel, "NO_SUCH_SNIPPET")
      precondition(panel.list.numberOfRows == 0 && !panel.empty.isHidden && !panel.primary.isEnabled)
      precondition(panel.create.isEnabled && !panel.duplicate.isEnabled)
      search(panel, "lItEwEeK")
      precondition(panel.list.numberOfRows == 2 && !panel.primary.isEnabled)
      search(panel, "GROUP BY")
      precondition(panel.list.numberOfRows > 1 && panel.code.string.contains("GROUP BY"))
      search(panel, "selwhere")
      precondition(panel.trigger.stringValue == "selwhere")
      panel.create.performClick(nil)
      precondition(panel.list.selectedRow == -1 && panel.trigger.stringValue.isEmpty)
      panel.cancel.performClick(nil)
      precondition(panel.list.selectedRow == 1 && panel.trigger.stringValue == "selwhere")
      panel.duplicate.performClick(nil)
      precondition(panel.trigger.stringValue == "selwhere_copy" && panel.code.isEditable)
      precondition(panel.list.selectedRow == -1)
      precondition(!panel.search.isEnabled && !panel.group.isEnabled && !panel.list.isEnabled)
      let sql = "SELECT name FROM ${selection} WHERE id = ${cursor};"
      panel.name.stringValue = "Find by ID"
      edit(panel, key: "SELWHERE", sql: sql)
      panel.primary.performClick(nil)
      precondition(SQLSnippet.custom.isEmpty && panel.code.string == sql)
      precondition(panel.message.stringValue == L("snippet.duplicateTrigger"))
      precondition(panel.view.window!.makeFirstResponder(panel.trigger))
      let input = panel.trigger.currentEditor() as! NSTextView
      input.selectAll(nil)
      input.insertText("find_by_id", replacementRange: input.selectedRange())
      precondition(panel.trigger.stringValue == "find_by_id" && input.selectedRange().location == 10)
      panel.scope.selectItem(withTitle: "MySQL")
      command(panel, "s", 1)
      precondition(SQLSnippet.custom.count == 1 && SQLSnippet.custom[0].engine == .mysql)
      precondition(panel.trigger.stringValue == "find_by_id" && panel.remove.isEnabled)
      let first = SQLSnippet.custom[0]
      precondition(first.body == sql && first.name == "Find by ID")
      shot(panel, true, .init(width: 910, height: 540), "snippets-dark")
      precondition(panel.view.window!.makeFirstResponder(panel.code))
      let undo = panel.code.undoManager!
      panel.code.insertText(" -- updated", replacementRange: NSRange(location: sql.utf16.count, length: 0))
      precondition(undo.canUndo && panel.primary.title == L("ui.save") && !panel.remove.isEnabled)
      undo.undo()
      precondition(panel.code.string == sql && panel.remove.isEnabled && undo.canRedo)
      undo.redo()
      precondition(panel.code.string == sql + " -- updated" && panel.primary.title == L("ui.save"))
      panel.primary.performClick(nil)
      precondition(SQLSnippet.custom.first?.body == sql + " -- updated")
      precondition(!undo.canUndo && !undo.canRedo)
      panel.code.insertText("x", replacementRange: NSRange(location: 0, length: 0))
      precondition(undo.canUndo)
      panel.cancel.performClick(nil)
      precondition(!undo.canUndo && !undo.canRedo && panel.code.string == sql + " -- updated")
      panel.remove.performClick(nil)
      precondition(!panel.code.isEditable && !panel.remove.isEnabled && SQLSnippet.custom.count == 1)
      panel.cancel.performClick(nil)
      precondition(panel.code.isEditable && panel.code.string == sql + " -- updated")
      command(panel, "\r", 36)
      let prefix = "SELECT name FROM " + sample + " WHERE id = "
      wait { window.attachedSheet == nil && editor.string == prefix + "; -- updated" }
      precondition(editor.selectedRange() == NSRange(location: prefix.utf16.count, length: 0))
      precondition(window.firstResponder === editor && tab.job.isEmpty)
      suggest("find_by_id")
      precondition(editor.assistant.hasChoices)
      editor.insertTab(nil)
      precondition(editor.string == "SELECT name FROM  WHERE id = ; -- updated" && tab.job.isEmpty)
      let user = templates().items.first { $0.identifier?.rawValue == "snippet.group.mine" }!.submenu!
      let oldCopy = user.items.first as! CommandItem
      precondition(oldCopy.title.contains("Find by ID"))
      let next = open()
      precondition(next.code.string == sql + " -- updated" && next.trigger.stringValue == "find_by_id")
      next.create.performClick(nil)
      edit(next, key: "scratch", sql: "SELECT 42")
      next.primary.performClick(nil)
      precondition(SQLSnippet.custom.count == 2 && next.trigger.stringValue == "scratch")
      let stale = SQLSnippetController(words: editor.vocabulary)
      _ = stale.view
      stale.create.performClick(nil)
      edit(stale, key: "conflict", sql: "SELECT 0")
      next.remove.performClick(nil)
      next.primary.performClick(nil)
      precondition(SQLSnippet.custom.count == 1 && next.trigger.stringValue == "find_by_id")
      stale.primary.performClick(nil)
      precondition(stale.message.stringValue == L("editor.changed") && SQLSnippet.custom.count == 1)
      next.remove.performClick(nil)
      next.primary.performClick(nil)
      precondition(SQLSnippet.custom.isEmpty && !next.remove.isEnabled)
      next.cancel.performClick(nil)
      wait { window.attachedSheet == nil && window.firstResponder === editor }
      let text = editor.string
      precondition(!oldCopy.validateMenuItem(oldCopy))
      oldCopy.invoke()
      precondition(editor.string == text && tab.job.isEmpty)
      suggest("find_by_id")
      precondition(!editor.assistant.hasChoices)
      // Another window can change SQL bytes even if Swift considers the two strings equivalent.
      let before = SQLSnippet(trigger: "raw_text", body: "SELECT '\u{00e9}'")
      let after = SQLSnippet(trigger: "raw_text", body: "SELECT 'e\u{301}'")
      precondition(SQLSnippet.save([before], replacing: []) == nil)
      suggest(before.trigger)
      precondition(editor.assistant.hasChoices && before.body == after.body && before != after)
      precondition(SQLSnippet.save([after], replacing: [before]) == nil)
      editor.insertTab(nil)
      precondition(editor.string == before.trigger && !editor.assistant.hasChoices)
      suggest(after.trigger)
      editor.insertTab(nil)
      precondition(SQL.sameName(editor.string, after.body))
      precondition(SQLSnippet.save([], replacing: [after]) == nil)
      let write = templates().items.first { $0.identifier?.rawValue == "snippet.group.write" }!.submenu!
      (write.items.first { $0.title.hasSuffix("delbyid") } as! CommandItem).invoke()
      precondition(editor.string.contains("DELETE FROM") && tab.job.isEmpty)
      print("QA: snippet library, dialect, search, copy, edit, cancel, deletion, Tab, stale windows and insertion only OK")
    }
  }
#endif
