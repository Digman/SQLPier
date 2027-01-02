#if SQLPIER_UI_TESTS
  import AppKit

  // Exercise an actual field editor without activating the application or sending system events.
  private final class EditorFixtureWindow: NSWindow {
    override var isKeyWindow: Bool { true }
  }

  extension App {
    private func checkShortcutHints(_ tab: QueryPane, _ window: NSWindow, _ folder: String) {
      let bar = tab.tip, host = tab.top, shortcuts = Shortcuts.shared
      let size = host.bounds.size
      tab.layoutLossNotice()
      let initial = bar.items
      precondition(!bar.isHidden && !host.isFlipped && bar.frame.maxY <= tab.textBox.frame.minY)
      precondition(initial.map(\.key) == ["⌘R", "⇧⌘R", "⌥⌘R", "⌘J", "⇧⌘F"])
      precondition(bar.toolTip == nil && bar.visibleCount == initial.count)
      let spoken = initial.map { $0.title + "  " + $0.key }.joined(separator: "\n")
      precondition(bar.accessibilityLabel() == spoken)
      for dark in [false, true] {
        if dark {
          window.appearance = NSAppearance(named: .darkAqua)
          window.setContentSize(NSSize(width: 322, height: size.height))
          host.layoutSubtreeIfNeeded()
          precondition(bar.visibleCount > 0 && bar.visibleCount < initial.count)
          precondition(bar.accessibilityLabel() == spoken)
        }
        precondition(!bar.visibleRect.isEmpty && bar.bounds.contains(bar.visibleRect))
        bar.present(at: NSPoint(x: dark ? bar.bounds.maxX - 2 : 36, y: 8))
        guard let card = bar.card else { preconditionFailure("No shortcut list") }
        precondition(host.bounds.contains(card.frame) && !card.frame.intersects(bar.frame))
        precondition(window.firstResponder === tab.editor && card.hitTest(card.frame.origin) == nil)
        let labels = card.subviews.compactMap { $0 as? NSTextField }
        precondition(labels.count == initial.count * 2)
        for (i, item) in initial.enumerated() {
          let title = labels[2 * i], key = labels[2 * i + 1]
          precondition(title.stringValue == item.title && key.stringValue == item.key)
          precondition(title.frame.minX == labels[0].frame.minX && key.frame.maxX == labels[1].frame.maxX)
          precondition(key.alignment == .right && title.frame.maxX < key.frame.minX)
          precondition(abs(title.frame.midY - key.frame.midY) <= 0.5)
          precondition(title.intrinsicContentSize.width <= title.frame.width
            && key.intrinsicContentSize.width <= key.frame.width)
        }
        snapshot(host, dark ? "shortcuts-narrow-dark" : "shortcuts-light", folder)
        bar.dismiss()
        precondition(card.superview == nil)
      }
      window.appearance = NSAppearance(named: .aqua)
      window.setContentSize(size)
      bar.present(at: NSPoint(x: 32, y: 8))
      precondition(bar.card != nil)
      let replacement = Chord.function(15, [.control, .option])
      precondition(shortcuts.change(Shortcuts.run, replacement) == nil)
      precondition(bar.card == nil && bar.items.first?.key == replacement.label)
      let ids = [Shortcuts.run, "ui.run_all_2", "ui.refresh", "ui.complete", "ui.format"]
      for id in ids { precondition(shortcuts.change(id, Shortcuts.clear) == nil) }
      precondition(bar.isHidden && bar.items.isEmpty && tab.textBox.frame.minY == 0)
      for id in ids { precondition(shortcuts.change(id, nil) == nil) }
      precondition(!bar.isHidden && bar.items == initial && bar.visibleCount == initial.count)
      bar.present(at: NSPoint(x: 32, y: 8))
      tab.editor.string = "SELECT 1"
      tab.layoutLossNotice()
      precondition(bar.isHidden && bar.card == nil)
      print("QA: two-column shortcut hints, narrow footer, focus, theme and binding refresh OK")
    }

    func checkEditingSurface(_ folder: String) {
      let original = EditorOptions.current
      EditorOptions.current = EditorOptions()
      let owner = MainWindow()
      let profile: Object = [
        "id": UUID().uuidString, "revision": 1, "name": "Fixture",
        "serverVersion": "8.0.36", "mode": "Manual", "database": "main",
      ]
      let ws = Workspace(profile, owner: owner, restore: true)
      ws.catalogSender = { _, _ in preconditionFailure("Unexpected catalog fetch") }
      ws.database = "main"
      ws.newTab(sql: "SELECT 1")
      owner.workspaces.append(ws)
      owner.activate(ws)
      guard let tab = ws.current else { preconditionFailure() }
      let editor = tab.editor
      let panel = EditorFixtureWindow(
        contentRect: NSRect(x: 0, y: 0, width: 680, height: 224),
        styleMask: [.titled], backing: .buffered, defer: false)
      panel.alphaValue = 0
      panel.ignoresMouseEvents = true
      panel.appearance = NSAppearance(named: .aqua)
      // Keep the same editor container and resize callback as the live split view.
      tab.top.removeFromSuperview()
      panel.contentView = tab.top
      tab.layoutLossNotice()
      panel.contentView?.layoutSubtreeIfNeeded()
      defer {
        editor.assistant.dismiss()
        panel.contentView = nil
        panel.orderOut(nil)
        EditorOptions.current = original
      }
      func text(_ sql: String) {
        editor.assistant.dismiss()
        editor.string = sql
        editor.highlight()
        editor.setSelectedRange(NSRange(location: sql.utf16.count, length: 0))
        precondition(panel.makeFirstResponder(editor) && editor.canSuggest)
      }
      func event(
        _ character: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], base: String? = nil
      ) -> NSEvent {
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
          windowNumber: panel.windowNumber, context: nil, characters: character,
          charactersIgnoringModifiers: base ?? character, isARepeat: false, keyCode: code)!
      }
      func type(_ character: String, _ code: UInt16) {
        editor.keyDown(with: event(character, code))
      }
      func waitForChoices() {
        let limit = Date(timeIntervalSinceNow: 1)
        while !editor.assistant.hasChoices && Date() < limit {
          RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.015))
        }
        precondition(editor.assistant.hasChoices, "Suggestions failed for \(editor.string)")
      }
      text("")
      let blank = QueryPane(ws, "Blank", sql: "")
      blank.editor.insertText("新", replacementRange: .init(location: 0, length: 0))
      precondition(blank.changed)
      blank.editor.insertText("", replacementRange: .init(location: 0, length: 1))
      precondition(!blank.changed)
      checkShortcutHints(tab, panel, folder)
      text("se")
      editor.complete(nil)
      waitForChoices()
      guard let keywords = panel.contentView?.subviews.compactMap({ $0 as? SQLSuggestions }).first,
        let surface = panel.contentView else { preconditionFailure() }
      precondition(keywords.choice?.kind == .keyword && editor.string == "se")
      snapshot(surface, "suggest-keywords", folder)
      text("SELECT * f")
      type("r", 15)
      waitForChoices()
      type("o", 31)
      precondition(keywords.choice?.name == "FROM" && editor.vocabulary.dialect.engine == .mysql)
      editor.assistant.move(1)
      precondition(keywords.choice?.name == "FROM_DAYS")
      editor.assistant.move(-1)
      snapshot(surface, "suggest-from", folder)
      type("\t", 48)
      precondition(editor.string == "SELECT * FROM")
      text("SELECT * FROM users ord")
      editor.complete(nil)
      precondition(keywords.choice?.name == "ORDER BY")
      type("\r", 36)
      precondition(editor.string == "SELECT * FROM users ORDER BY")
      EditorOptions.current.tabOnly = true
      text("SELECT * FROM users ord")
      editor.complete(nil)
      precondition(editor.assistant.hasChoices)
      type("\r", 36)
      precondition(editor.string == "SELECT * FROM users ord\n" && !editor.assistant.visible)
      EditorOptions.current.autoIndent = true
      text("\t  SELECT * FROM users ord")
      editor.complete(nil)
      precondition(editor.assistant.hasChoices)
      type("\r", 36)
      precondition(editor.string == "\t  SELECT * FROM users ord\n\t  " && !editor.assistant.visible)
      text("  SELECT '中文")
      type("\r", 36)
      precondition(editor.string == "  SELECT '中文\n")
      text("SELECT * FROM users ORDER b")
      editor.complete(nil)
      type("\t", 48)
      precondition(editor.string == "SELECT * FROM users ORDER BY")
      EditorOptions.current = EditorOptions()
      text("WITH totals AS (SELECT SUM(price) AS amount FROM orders) SELECT totals. FROM totals")
      editor.setSelectedRange(NSRange(location: (editor.string as NSString).range(of: "totals.").upperBound, length: 0))
      editor.complete(nil)
      precondition(keywords.choice?.name == "amount")
      type("\t", 48)
      precondition(editor.string.hasSuffix("SELECT totals.amount FROM totals"))
      // 离线模拟字段回包乱序。手动选中后，新到的字段不能抢走选中项。
      let oldMode = ws.loadMode
      ws.loadMode = "Auto"
      var replies = [(Result<Any, Error>) -> Void]()
      var reads = [String]()
      ws.schemaSender = { frame, reply in
        precondition(frame.str("op") == "query")
        reads.append(frame.str("sql"))
        replies.append(reply)
      }
      text("SELECT * FROM orders o JOIN users u ON ")
      editor.complete(nil)
      precondition(reads.count == 3 && reads[0].contains("information_schema.KEY_COLUMN_USAGE"))
      replies[1](.success(["rows": [["user_id", "INT"], ["id", "INT"]]]))
      replies[0](.success(["rows": [["orders", "fk", "1", "user_id", "users", "id"]]]))
      precondition(keywords.choice?.kind == .condition)
      snapshot(surface, "suggest-join", folder)
      editor.assistant.move(1)
      let selected = keywords.choice
      replies[2](.success(["rows": [["id", "INT"], ["active", "INT"]]]))
      precondition(selected != nil && keywords.choice == selected)
      editor.complete(nil)
      precondition(reads.count == 3 && keywords.choice?.kind == .condition)
      type("\t", 48)
      precondition(editor.string.hasSuffix("ON `o`.`user_id` = `u`.`id`"))
      text("SELECT id FROM orders o JOIN users u ON o.user_id = u.id")
      editor.setSelectedRange(NSRange(location: 9, length: 0))
      editor.complete(nil)
      precondition(keywords.choice?.displayName == "o.id")
      editor.assistant.move(1)
      precondition(keywords.choice?.displayName == "u.id")
      type("\t", 48)
      precondition(editor.string.hasPrefix("SELECT u.id FROM"))
      text("SELECT x. FROM pending x")
      editor.setSelectedRange(NSRange(location: 9, length: 0))
      editor.complete(nil)
      precondition(reads.count == 4)
      ws.refreshID += 1
      editor.complete(nil)
      precondition(reads.count == 5)
      replies[3](.success(["rows": [["stale", "TEXT"]]]))
      precondition(!editor.assistant.hasChoices)
      replies[4](.success(["rows": [["fresh", "TEXT"]]]))
      precondition(keywords.choice?.name == "fresh" && tab.job.isEmpty)
      text("SELECT ph FROM users u JOIN Users v ON u.id = v.id")
      editor.setSelectedRange(NSRange(location: 9, length: 0))
      editor.complete(nil)
      precondition(reads.count == 7 && reads[5].hasSuffix("`main`.`users`") && reads[6].hasSuffix("`main`.`Users`"))
      replies[5](.success(["rows": [["email", "TEXT"]]]))
      replies[6](.success(["rows": [["phone", "TEXT"]]]))
      precondition(keywords.choice?.displayName == "v.phone")
      text("WITH totals(amount) AS (SELECT 1) SELECT TOTALS. FROM totals")
      editor.setSelectedRange(NSRange(location: (editor.string as NSString).range(of: "TOTALS.").upperBound, length: 0))
      editor.complete(nil)
      precondition(keywords.choice?.name == "amount" && reads.count == 7)
      text("SELECT * FROM not_visible.us")
      editor.complete(nil)
      precondition(reads.count == 7 && !editor.assistant.hasChoices)
      ws.schemaSender = nil
      ws.loadMode = oldMode
      print("QA: FROM, phrase suffix, local CTE, composite-aware ON, qualified columns, stale replies OK")
      text("SELECT ")
      type("c", 8)
      precondition(!editor.assistant.visible)
      type("o", 31)
      precondition(!editor.assistant.visible)
      waitForChoices()
      type("u", 32)
      precondition(editor.assistant.hasChoices)
      guard let popup = panel.contentView?.subviews.compactMap({ $0 as? SQLSuggestions }).first,
        let host = panel.contentView else { preconditionFailure() }
      precondition(host.bounds.contains(popup.frame) && popup.choice?.name == "COUNT")
      snapshot(host, "suggestions", folder)
      type("\t", 48)
      precondition(editor.string == "SELECT COUNT()" && editor.selectedRange().location == 13)
      precondition(editor.assistant.visible && !editor.assistant.hasChoices)
      snapshot(host, "function-hint", folder)
      type("\u{1B}", 53)
      precondition(!editor.assistant.visible)
      type(")", 30)
      precondition(editor.string == "SELECT COUNT()" && editor.selectedRange().location == 14)
      text("SELECT ")
      type("(", 33)
      precondition(editor.string == "SELECT ()" && editor.selectedRange().location == 8)
      type("\u{7F}", 51)
      precondition(editor.string == "SELECT ")
      type("(", 33)
      type("(", 33)
      type("1", 18)
      type(")", 30)
      type(")", 30)
      precondition(editor.string == "SELECT ((1))" && editor.selectedRange().location == 12)
      text("SELECT 'O''Reilly'")
      editor.setSelectedRange(NSRange(location: 10, length: 0))
      type("\u{7F}", 51)
      precondition(editor.string == "SELECT 'O'Reilly'")
      text("SELECT ()")
      editor.setSelectedRange(NSRange(location: 8, length: 0))
      type(")", 30)
      precondition(editor.string == "SELECT ())")
      print("QA: generated, nested, completed and literal SQL pairs, empty draft recovery OK")
      text("SELECT 'co")
      editor.complete(nil)
      precondition(!editor.assistant.visible)
      text("SELECT 1 -- co")
      editor.complete(nil)
      precondition(!editor.assistant.visible)
      text("SELECT ")
      editor.insertText("count", replacementRange: editor.selectedRange())
      precondition(!editor.assistant.visible)
      editor.setMarkedText("拼音", selectedRange: NSRange(location: 2, length: 0),
        replacementRange: editor.selectedRange())
      editor.complete(nil)
      precondition(!editor.assistant.visible)
      editor.unmarkText()
      text("SELECT cou")
      EditorOptions.current.automatic = false
      editor.assistant.schedule(immediate: true)
      precondition(!editor.assistant.visible)
      let prior = menuTestWindow
      menuTestWindow = owner
      defer { menuTestWindow = prior }
      let shortcuts = Shortcuts.shared
      let key = "ui.complete"
      guard let menu = NSApp.mainMenu else { preconditionFailure() }
      let manual = event("j", 38, .command)
      let alternate = event("j", 38, [.command, .control])
      let space = event(" ", 49, .control)
      precondition(shortcuts.primary(key) == "⌘J" && shortcuts.other(key) == ["⌃␣"])
      precondition(menu.performKeyEquivalent(with: manual) && editor.assistant.hasChoices)
      editor.assistant.dismiss()
      precondition(shortcuts.handleAlternate(space, workspace: ws) && editor.assistant.hasChoices)
      editor.assistant.dismiss()
      precondition(shortcuts.change(key, Chord(alternate)) == nil)
      precondition(!shortcuts.matches(key, Chord(manual)) && !shortcuts.handleAlternate(space, workspace: ws))
      precondition(menu.performKeyEquivalent(with: alternate) && editor.assistant.hasChoices)
      editor.assistant.dismiss()
      precondition(shortcuts.change(key, Shortcuts.clear) == nil)
      precondition(!shortcuts.matches(key, Chord(alternate)) && shortcuts.other(key).isEmpty)
      precondition(shortcuts.change(key, nil) == nil)
      let symbol = event("≥", 47, .option, base: ".")
      precondition(!shortcuts.handleAlternate(symbol, workspace: ws))
      editor.keyDown(with: symbol)
      precondition(editor.string == "SELECT cou≥" && !editor.assistant.visible, editor.string)
      text("SELECT cou")
      editor.complete(nil)
      precondition(editor.assistant.hasChoices)
      panel.makeFirstResponder(nil)
      precondition(!shortcuts.isAvailable(key) && !shortcuts.handleAlternate(space, workspace: ws))
      print("QA: completion via Command-J, Control-Space, rebind, clear, reset, focus and Option-period OK")
      precondition(!editor.assistant.visible)
      text("selall")
      editor.complete(nil)
      editor.insertTab(nil)
      precondition(editor.string == "SELECT *\nFROM \nLIMIT 100;")
      checkSnippetLibrary(tab, panel, folder)
      let source = "SELECT (\n  123 +\n  456\n) AS amount;"
      text(source)
      editor.setSelectedRange(NSRange(location: 9, length: 0))
      editor.toggleFold()
      precondition(!editor.folding.regions.isEmpty && editor.string == source)
      host.layoutSubtreeIfNeeded()
      guard let layout = editor.layoutManager, let span = editor.folding.regions.first else {
        preconditionFailure("Missing folded glyphs")
      }
      let marker = layout.glyphIndexForCharacter(at: span.location)
      precondition(!layout.propertyForGlyph(at: marker).contains(.null))
      let originalLayout = Preferences.editorLayout
      let editRevision = tab.editRevision
      let selection = editor.selectedRanges
      var wide = originalLayout
      wide.wraps = false
      wide.spacing = 8
      wide.tabWidth = 4
      Preferences.editorLayout = wide
      editor.applyEditorLayout()
      precondition(editor.folding.regions == [span] && editor.selectedRanges == selection)
      precondition(editor.string == source && tab.editRevision == editRevision)
      precondition(!layout.propertyForGlyph(at: layout.glyphIndexForCharacter(at: span.location)).contains(.null))
      Preferences.editorLayout = originalLayout
      editor.applyEditorLayout()
      let originalScript = SQLScript(source, lite: true)
      let actual = SQLScript(editor.string, lite: true)
      let run = try? actual.executable(editor.selectedRange())
      precondition(run != nil && run == (try? originalScript.executable(NSRange(location: 0, length: 0))))
      snapshot(host, "folded-sql", folder)
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      editor.setSelectedRange(NSRange(location: 0, length: source.utf16.count))
      precondition(editor.writeSelection(to: board, types: editor.writablePasteboardTypes))
      precondition(board.string(forType: .string) == source && !editor.folding.regions.isEmpty)
      editor.setSelectedRange(NSRange(location: span.location, length: 0))
      editor.toggleFold()
      precondition(editor.folding.regions.isEmpty && editor.string == source)
      let long = "SELECT " + String(repeating: "amount + ", count: 3000) + "42;\n\tSELECT 2;"
      wide.tabWidth = 0
      Preferences.editorLayout = wide
      editor.applyEditorLayout()
      text("SELECT " + String(repeating: "id,\t", count: 50) + "name;")
      layout.ensureLayout(for: editor.textContainer!)
      var fragments = 0
      layout.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs)) {
        _, _, _, _, _ in fragments += 1
      }
      precondition(fragments == 1 && editor.frame.width > tab.textBox.contentSize.width)
      text(long)
      editor.scrollToBeginningOfDocument(nil)
      editor.refreshVisibleLayout()
      let scroll = tab.textBox
      let last = (long as NSString).range(of: "42;")
      precondition(scroll.hasHorizontalScroller && scroll.rulersVisible && editor.isHorizontallyResizable)
      precondition(editor.bounds.width > scroll.contentSize.width && editor.lines.starts.count == 2)
      precondition(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: last.location, effectiveRange: nil) == nil)
      editor.setSelectedRange(NSRange(location: last.location, length: 0))
      editor.scrollRangeToVisible(last)
      precondition(scroll.contentView.bounds.minX > 0)
      editor.refreshVisibleLayout()
      precondition(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: last.location, effectiveRange: nil) != nil)
      let caret = editor.selectedRange()
      precondition(editor.caretIsVisible)
      snapshot(host, "editor-horizontal", folder)
      Preferences.editorLayout = originalLayout
      editor.applyEditorLayout()
      precondition(!scroll.hasHorizontalScroller && !scroll.rulersVisible && !editor.isHorizontallyResizable)
      precondition(editor.bounds.width <= scroll.contentSize.width && scroll.contentView.bounds.minX == 0)
      precondition(editor.string == long && editor.selectedRange() == caret && tab.job.isEmpty)
      precondition(editor.caretIsVisible)
      editor.scrollToBeginningOfDocument(nil)
      precondition(!editor.caretIsVisible)
      Preferences.editorLayout = wide
      editor.applyEditorLayout()
      precondition(!editor.caretIsVisible && scroll.contentView.bounds.minX <= 0)
      Preferences.editorLayout = originalLayout
      editor.applyEditorLayout()
      text("  SELECT 1")
      guard let undo = editor.undoManager else { preconditionFailure("Missing SQL undo manager") }
      editor.breakUndoCoalescing()
      EditorOptions.current.autoIndent = true
      undo.beginUndoGrouping()
      type("\r", 36)
      undo.endUndoGrouping()
      precondition(editor.string == "  SELECT 1\n  ")
      Preferences.editorLayout = wide
      editor.applyEditorLayout()
      undo.undoNestedGroup()
      precondition(editor.string == "  SELECT 1", "Layout must not add an undo step")
      Preferences.editorLayout = originalLayout
      editor.applyEditorLayout()
      print("QA: SQL spacing, horizontal viewport, input policies, independent folding and original text OK")
      print("QA: timed completion, acceptance, hint, pair deletion, IME, literals, focus, snippet and fold OK")
    }
  }
#endif
