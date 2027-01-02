#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// Exercise the real validation and routing closures with inert leaves. No action
    /// in this pass may open a panel, change a preference or issue a database request.
    private func commandLeaves(_ menu: NSMenu) -> [CommandItem] {
      var result = [CommandItem]()
      for item in menu.items {
        if let child = item.submenu { result += commandLeaves(child) }
        else if let command = item as? CommandItem { result.append(command) }
      }
      return result
    }

    @discardableResult
    private func verifyDispatch(_ commands: [CommandItem]) -> Int {
      var disabled = 0
      for item in commands {
        let saved = item.handler
        defer { item.handler = saved }
        var calls = 0
        item.handler = { calls += 1 }
        let allowed = item.validateMenuItem(item)
        if !allowed { disabled += 1 }
        item.invoke()
        precondition(calls == (allowed ? 1 : 0), item.identifier?.rawValue ?? "menu")
      }
      return disabled
    }

    func checkTransactionMenu(_ owner: MainWindow, enabled: Bool) {
      let prior = menuTestWindow
      menuTestWindow = owner
      defer { menuTestWindow = prior }
      let menu = NSApp.mainMenu!.items.first { $0.identifier?.rawValue == "menu.transactions" }!.submenu!
      let entries = commandLeaves(menu)
      let keys = Set(entries.compactMap { $0.identifier?.rawValue })
      precondition(keys.isSuperset(of: [
        "classic.commit", "menu.spCreate", "SET SESSION autocommit = 1", "READ COMMITTED", "COMMIT AND CHAIN",
      ]))
      precondition((owner.transactionTarget != nil) == enabled)
      precondition(verifyDispatch(entries) == (enabled ? 0 : entries.count))
    }

    func checkCommandMatrix(_ owner: MainWindow, ws: Workspace, tab: QueryPane) {
      guard let menu = NSApp.mainMenu, let window = owner.window else { preconditionFailure() }
      let prior = menuTestWindow
      menuTestWindow = owner
      defer { menuTestWindow = prior }
      let editor = tab.editor
      precondition(!editor.isRichText && !editor.importsGraphics)
      precondition(!editor.isAutomaticQuoteSubstitutionEnabled && !editor.isAutomaticDashSubstitutionEnabled)
      precondition(!editor.isAutomaticTextReplacementEnabled && !editor.isAutomaticSpellingCorrectionEnabled)
      precondition(!editor.isAutomaticDataDetectionEnabled && !editor.isAutomaticLinkDetectionEnabled)
      let shortcuts = Shortcuts.shared
      let all = commandLeaves(menu)
      let mapped = Dictionary(grouping: all.filter { $0.identifier != nil }) {
        $0.identifier!.rawValue
      }
      precondition(mapped["grid.previousMatch"]?.first?.title == L("grid.previousMatch"))
      let registered = Set(shortcuts.ids)
      precondition(registered.count > 190 && registered.isSubset(of: Set(mapped.keys)))
      let explain = "ui.explain_2"
      precondition(mapped[explain]?.count == 1 && shortcuts.standard(explain) == "⌥⌘E")
      precondition(L("ui.explain") == L(explain))
      precondition(!all.contains { $0.title.uppercased() == "EXPLAIN EXTENDED" })
      for key in ["menu.focusObjects", "menu.focusEditor", "menu.focusOutput"] {
        precondition(mapped[key]?.map { $0.menu?.title } == [L("ui.view")])
      }
      for (first, next) in [("ui.save_sql_2", "menu.saveAs"), ("ui.find", "menu.next"),
        ("menu.next", "grid.previousMatch"), ("grid.previousMatch", "menu.replace"), ("ui.format", "menu.formatCurrent")] {
        guard let item = mapped[first]?.first, let parent = item.menu,
          let index = parent.items.firstIndex(of: item)
        else { preconditionFailure(first) }
        precondition(parent.items.dropFirst(index + 1).first?.identifier?.rawValue == next, next)
      }
      for key in ["ui.indexes", "structure.open", "structure.show", "ui.add_column",
        "ui.create_index", "menu.renameTable"] {
        precondition(mapped[key]?.map { $0.menu?.title } == [L("menu.table")])
      }
      for key in ["menu.analyzeTable", "menu.optimizeTable", "menu.emptyTable", "menu.dropTable"] {
        precondition(mapped[key]?.map { $0.menu?.title } == [L("ctx.manageTable")])
      }
      precondition(mapped["ui.query_favorites"]?.count == 1 && mapped["menu.builder"]?.count == 1)
      precondition(mapped["menu.relationships"]?.count == 2 && mapped["ui.import_csv"]?.count == 2)
      for item in all where !item.keyEquivalent.isEmpty {
        precondition(item.toolTip?.contains(Chord(item).label) == true, item.title)
      }
      let shortLabels = [
        "ui.open_sql": L("ui.open"), "ui.save_sql": L("ui.save"), "ui.import_csv": L("transfer.add"),
        "ui.export_results": L("toolbar.export"), "ui.query_favorites": L("library.favorites"),
        "classic.begin": L("toolbar.begin"), "classic.commit": L("transaction.commit"),
        "classic.rollback": L("transaction.rollback"), "structure.copy": L("toolbar.copyDDL"),
      ]
      for action in MainWindow.actions where action.key != "ui.database" {
        guard let item = owner.toolbar(owner.nativeBar, itemForItemIdentifier: .init(action.key),
                willBeInsertedIntoToolbar: true), let button = item.view as? ToolButton,
          let template = ToolbarIcon.image(for: action.key)
        else { preconditionFailure(action.key) }
        precondition(template.isTemplate && template.size == NSSize(width: 18, height: 18), action.key)
        precondition(button.templateSize == 18, action.key)
        precondition(item.label == (shortLabels[action.key] ?? L(action.key)) && !item.label.hasSuffix("…"), action.key)
        precondition(item.paletteLabel == L(action.key) && button.accessibilityLabel() == item.paletteLabel)
        precondition(button.frame.size == NSSize(width: 28, height: 28) && button.image != nil)
        let id = action.key == "ui.history" ? "ui.query_history" : action.key
        let expected = shortcuts.help([id], title: L(action.key))
        precondition(item.toolTip == expected && button.toolTip == expected
          && button.accessibilityHelp() == expected, action.key)
      }
      let enhanced = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
      let sidebar = ToolButton(sidebar: "catalog.options") {}
      let primary = ToolButton(image: ToolbarIcon.image(for: "ui.format")!, target: nil, action: nil)
      let local = Button(icon: "arrow.clockwise", tip: L("ui.refreshView")) {}
      for button in [primary, local, sidebar] {
        let resting = button === sidebar && !enhanced ? Design.muted.withAlphaComponent(0.8) : Design.glyph
        precondition(button.actionTint == resting && button.actionOpacity == 1)
        button.hover = true
        precondition(button.actionTint == Design.glyph && button.actionOpacity == 1)
        button.hover = false
        button.isHighlighted = true
        precondition(button.actionTint == Design.glyph && button.actionOpacity == 0.65)
        button.isHighlighted = false
        for selected in [true, false] {
          button.selected = selected
          let tint = selected ? Design.accent : resting
          precondition(button.actionTint == tint)
          button.isEnabled = false
          precondition(button.actionTint == Design.glyph && button.actionOpacity == (enhanced ? 0.6 : 0.38))
          button.isEnabled = true
          precondition(button.actionTint == tint && button.actionOpacity == 1)
        }
      }
      let run = owner.toolbar(owner.nativeBar, itemForItemIdentifier: .init("ui.run"),
        willBeInsertedIntoToolbar: true)!
      let button = run.view as! NSButton
      let entry = mapped[Shortcuts.run]!.first!
      let find = tab.previewFind.subviews.compactMap { $0 as? Button }
      let next = find.first { $0.symbol == "chevron.down" }
      precondition(find.first { $0.symbol == "chevron.up" }?.toolTip?.hasSuffix("↑ / ⇧↩") == true)
      precondition(find.first { $0.symbol == "xmark" }?.toolTip?.hasSuffix("⎋") == true)
      precondition(next?.toolTip?.hasSuffix("⌘G / F3 / ↓ / ↩") == true)
      precondition(shortcuts.change("menu.next", Shortcuts.clear) == nil)
      precondition(next?.toolTip == ShortcutHints.text(L("menu.next"), ["↓", "↩"]))
      precondition(shortcuts.change("menu.next", nil) == nil)
      precondition(next?.toolTip?.hasSuffix("⌘G / F3 / ↓ / ↩") == true)
      let longTitle = String(repeating: L("ui.run_selection_or_current") + " ", count: 4)
      precondition(ShortcutHints.text(longTitle, ["⌘R", "F9", "⌘R"]) == longTitle + "\n⌘R / F9")
      precondition(ShortcutHints.text("Run", ["⌘R", "⌘R", ""]) == "Run    ⌘R")
      precondition(ShortcutHints.text("Run\nSelection", ["⌘R"]) == "Run\nSelection\n⌘R")
      precondition(ShortcutHints.text("", ["⌘R"]) == "⌘R")
      let originalTip = button.toolTip
      precondition(originalTip?.contains("⌘R") == true && originalTip?.contains("F9") == true)
      precondition(originalTip?.contains("⇧⌘R") == false)
      for value in [Chord.function(15, [.control, .option]), Shortcuts.clear, nil] {
        precondition(shortcuts.change(Shortcuts.run, value) == nil)
        let test = NSMenu()
        test.entry("ui.run") {}
        let context = test.items[0]
        let tip = shortcuts.help([Shortcuts.run], title: run.label)
        precondition(run.toolTip == tip && button.toolTip == tip && button.accessibilityHelp() == tip)
        precondition(Chord(entry) == Chord(context) && Chord(entry) == (value ?? Chord("r", .command)))
        if value == Shortcuts.clear {
          precondition(tip == run.label && entry.toolTip == nil && context.toolTip == nil)
        } else {
          precondition(entry.toolTip?.contains(Chord(entry).label) == true && context.toolTip == tip)
        }
      }
      precondition(button.toolTip == originalTip)
      precondition(ws.addTab.toolTip?.contains(shortcuts.primary("ui.new_query")) == true)
      for binding in [Chord.function(16, .control), Shortcuts.clear, nil] {
        precondition(shortcuts.change("ui.create_table", binding) == nil)
        ws.updateCreateTable()
        let create = ws.createTableButton
        let expected = shortcuts.help(["ui.create_table"], title: L("design.createHere", ["database": ws.database]))
        precondition(create.isEnabled && create.toolTip == expected && create.accessibilityHelp() == expected)
      }
      precondition(ws.createTableButton.accessibilityHelp()?.contains("F4") == true)
      let connectionButtons = [Button("1") {}, Button("2") {}]
      shortcuts.hints.navigation(connectionButtons, connections: true)
      precondition(connectionButtons[0].toolTip?.contains("⌘1") == true)
      precondition(connectionButtons[1].toolTip?.hasSuffix("⌘2 / ⌘9") == true)
      let outputButtons = [Button("1") {}, Button("2") {}]
      shortcuts.hints.navigation(outputButtons, connections: false)
      precondition(outputButtons[1].toolTip?.hasSuffix("⌥⌘2 / ⌥⌘9") == true)
      let cell = NSMenu()
      let header = cell.addGridCopies(selected: 1, visible: 3, block: false, cell: true, singleCell: true) { _ in }
      precondition(Chord(cell.items[0]) == Chord("c", .command))
      precondition(Chord(cell.items[1]) == Chord("c", [.control, .command]))
      precondition(cell.items[2].identifier?.rawValue == "grid.copyBlockHeader")
      precondition(Chord(cell.items[2]) == Chord("c", [.command, .shift]))
      precondition(header.items.allSatisfy { $0.keyEquivalent.isEmpty })
      let block = NSMenu()
      let copyBlock = block.addGridCopies(selected: 2, visible: 3, block: true, cell: true) { _ in }
      precondition(copyBlock.items.allSatisfy { $0.keyEquivalent.isEmpty })
      precondition(block.items.filter { Chord($0) == Chord("c", [.command, .shift]) }.map { $0.identifier?.rawValue }
        == ["grid.copyBlockHeader"])
      let close = NSButton(title: "Close", target: nil, action: nil)
      close.useLocalKey("\u{1b}")
      precondition(close.toolTip?.hasSuffix("⎋") == true)
      close.useLocalKey("\r", .command)
      precondition(close.toolTip?.hasSuffix("⌘↩") == true && close.toolTip?.contains("⎋") == false)
      close.useLocalKey("")
      precondition(close.toolTip == close.title)
      print("QA: menu and toolbar shortcuts, accessibility hints, rebind, reset, clear and local keys OK")
      let saved = all.map { $0.handler }
      var routed = [String]()
      defer {
        for (item, handler) in zip(all, saved) { item.handler = handler }
      }
      for item in all {
        let key = item.identifier?.rawValue ?? ""
        item.handler = { routed.append(key) }
      }
      owner.focus(.editor)
      precondition(owner.editorHasFocus)
      let idle = verifyDispatch(all)
      if ws.profile.lite {
        precondition(shortcuts.isAvailable("classic.begin") && shortcuts.isAvailable("menu.spCreate"))
        for key in WorkbenchCommand.mysqlTransactions {
          precondition(mapped[key] != nil && !shortcuts.isAvailable(key), key)
        }
      }
      for id in shortcuts.ids {
        let allowed = shortcuts.isAvailable(id)
        let matching = mapped[id]!
        precondition(matching.contains { $0.validateMenuItem($0) == allowed }, id)
        routed.removeAll()
        shortcuts.invoke(id)
        precondition(routed == (allowed ? [id] : []), id)
      }
      precondition(shortcuts.isAvailable(Shortcuts.run) && !shortcuts.isAvailable("ui.stop"))
      precondition(!shortcuts.isAvailable("menu.formatSelection"))
      let original = tab.editor.selectedRange()
      tab.editor.setSelectedRange(NSRange(location: 0, length: 6))
      precondition(shortcuts.isAvailable("menu.formatSelection"))
      tab.editor.setSelectedRange(original)
      for (key, flags, code, expected) in [
        ("r", NSEvent.ModifierFlags.command, UInt16(15), Shortcuts.run),
        ("R", [.command, .shift], 15, "ui.run_all_2"),
        ("P", [.command, .shift], 35, "command.palette"),
      ] {
        let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: key,
          charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        routed.removeAll()
        precondition(menu.performKeyEquivalent(with: event) && routed == [expected], expected)
      }
      let commandR = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
        isARepeat: false, keyCode: 15)!
      routed.removeAll()
      precondition(routeViewShortcut(commandR) && routed == [Shortcuts.run])
      routed.removeAll()
      owner.focus(.output)
      precondition(routeViewShortcut(commandR) && routed.isEmpty && !shortcuts.isAvailable(Shortcuts.run))
      precondition(shortcuts.change(Shortcuts.refreshView, .function(16, .option)) == nil)
      precondition(routeViewShortcut(commandR) && routed.isEmpty && shortcuts.primary(Shortcuts.refreshView) == "⌥F16")
      precondition(shortcuts.change(Shortcuts.refreshView, Shortcuts.clear) == nil)
      precondition(routeViewShortcut(commandR) && routed.isEmpty && shortcuts.primary(Shortcuts.refreshView).isEmpty)
      precondition(shortcuts.change(Shortcuts.refreshView, nil) == nil)
      precondition(shortcuts.primary(Shortcuts.refreshView) == "⌘R" && shortcuts.primary(Shortcuts.run) == "⌘R")
      owner.focus(.editor)
      let previous = tab.job
      tab.job = "fixture"
      tab.running = true
      let busy = verifyDispatch(all)
      precondition(!shortcuts.isAvailable(Shortcuts.run) && shortcuts.isAvailable("ui.stop"))
      precondition(!owner.permits("ui.run") && !owner.permits("ui.run_all"))
      tab.running = false
      tab.job = previous
      precondition(ws.current === tab)
      print("QA: \(registered.count) commands, \(all.count) menu actions, \(idle)/\(busy) disabled at rest/running, Command-R, Shift-Command-R/P OK")
    }

    func checkAIReviews(_ ws: Workspace, _ tab: QueryPane, _ folder: String) {
      let view = TableShape(database: ws.database, table: "cached_view", lite: true, view: true)
      let key = ws.schemaKey(view, tab: tab)
      let columns: Object = ["columns": ["name", "type", "null", "key", "default", "extra"],
        "rows": [["id", "INTEGER", "NO", "", NSNull(), ""] as [Any]]]
      SchemaStore.shared.read(key, .fields, serialized: false, cache: true, valid: { true },
        start: { $0(.success(columns)) }) { if case .failure = $0 { preconditionFailure() } }
      let schema = tab.relatedSchema("SELECT * FROM cached_view a JOIN cached_view b ON a.id=b.id", in: ws)
      precondition(schema.count == 1 && schema[0].flag("view") && schema[0].str("table") == view.table)
      precondition(tab.relatedSchema("SELECT * FROM no_cache", in: ws).isEmpty)
      let before = (tab.editor.string, tab.changed, tab.job, ws.pageCount)
      let sql = "/*+ route(1) */ UPDATE t SET v = '测试';\n"
      let input = "```sql\nSELECT 2;\n```\n~~~sqlite\n" + sql + "~~~"
      func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }
      func respond(_ accept: Bool, draft: Bool) {
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let view = NSApp.modalWindow?.contentView?.superview,
            let preview = views(view).compactMap({ $0 as? SQLPreview }).first
          else { preconditionFailure() }
          precondition(!preview.isEditable)
          if draft {
            guard let picker = views(view).compactMap({ $0 as? NSComboBox }).first else { preconditionFailure() }
            precondition(picker.numberOfItems == 2 && preview.string == "SELECT 2;\n")
            picker.selectItem(at: 1)
            precondition(preview.string == sql)
            if accept { self.snapshot(view, "ai-draft", folder) }
          } else {
            precondition(preview.string.contains("SELECT ?") && !preview.string.contains("SELECT 1"))
            let buttons = views(view).compactMap { $0 as? NSButton }
            guard let sql = buttons.first(where: { $0.title == L("ai.part.sql") }),
              let dialect = buttons.first(where: { $0.title == L("ai.part.dialect") }),
              let apply = buttons.first(where: { $0.title == L("ui.copy") })
            else { preconditionFailure() }
            precondition(sql.state == .on && dialect.state == .on && apply.isEnabled)
            sql.performClick(nil)
            precondition(!preview.string.contains("SELECT ?"))
            dialect.performClick(nil)
            precondition(preview.string.isEmpty && !apply.isEnabled)
            dialect.performClick(nil)
            sql.performClick(nil)
            precondition(apply.isEnabled && preview.string.contains("SELECT ?"))
            self.snapshot(view, "ai-context", folder)
          }
          NSApp.stopModal(withCode: accept ? .OK : .cancel)
        }
      }
      tab.editor.setSelectedRange(NSRange(location: 0, length: 0))
      respond(false, draft: false)
      tab.copyAIContext()
      let sample = AIContext(dialect: SQLDialect(lite: true), database: "fixture_db", query: "SELECT ?",
        tables: [AIContext.schema(view, sections: [0: columns,
          1: ["columns": ["name"], "rows": [["idx_view"]]],
          2: ["columns": ["table", "from", "to"], "rows": [["items", "id", "item_id"]]]])],
        issue: AIContext.Issue("no such column: hidden_value", lite: true))
      var expected = ""
      RunLoop.main.perform(inModes: [.modalPanel]) {
        guard let view = NSApp.modalWindow?.contentView?.superview,
          let preview = views(view).compactMap({ $0 as? SQLPreview }).first else { preconditionFailure() }
        let buttons = views(view).compactMap { $0 as? NSButton }
        let checks = sample.available.map { part -> NSButton in
          guard let button = buttons.first(where: { $0.title == part.title }) else { preconditionFailure() }
          precondition(button.intrinsicContentSize.width <= button.frame.width)
          precondition((button.state == .on) == sample.defaults.contains(part))
          return button
        }
        for (i, button) in checks.enumerated() {
          precondition(!checks.prefix(i).contains { $0.frame.intersects(button.frame) })
        }
        precondition(!preview.string.contains("fixture_db") && !preview.string.contains("hidden_value"))
        self.snapshot(view, "ai-context-sections", folder)
        buttons.first { $0.title == L("ai.part.database") }?.performClick(nil)
        buttons.first { $0.title == L("ai.part.indexes") }?.performClick(nil)
        expected = preview.string
        precondition(expected.contains("fixture_db") && !expected.contains("idx_view"))
        NSApp.stopModal(withCode: .OK)
      }
      let reviewed = AIReview(context: sample).run()
      precondition(reviewed == expected && !expected.isEmpty)
      respond(false, draft: true)
      ws.importAIDraft(from: input)
      precondition(ws.current === tab && ws.pageCount == before.3)
      respond(true, draft: true)
      ws.importAIDraft(from: input)
      guard let draft = ws.current, draft !== tab else { preconditionFailure() }
      precondition(ws.pageCount == before.3 + 1 && draft.editor.string == sql && draft.changed)
      precondition(draft.job.isEmpty && !draft.running && !draft.pendingStart && draft.lastSQL.isEmpty)
      precondition(tab.editor.string == before.0 && tab.changed == before.1 && tab.job == before.2)
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      draft.job = "completed-fixture"
      draft.lastSQL = "SELECT 42"
      for drift in [true, false] {
        QueryPane.publishText("unchanged", to: board)
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let view = NSApp.modalWindow?.contentView?.superview,
            let preview = views(view).compactMap({ $0 as? SQLPreview }).first
          else { preconditionFailure() }
          expected = preview.string
          precondition(expected.contains("SELECT ?") && expected.contains("serverMs"))
          if drift { draft.requestNumber += 1 }
          NSApp.stopModal(withCode: .OK)
        }
        draft.copyAIContext(report: true, to: board)
        precondition(board.string(forType: .string) == (drift ? "unchanged" : expected))
      }
      // A later stopped job must never inherit a diagnostic from the preceding one.
      draft.job = "failed-fixture"
      draft.showPage(["done": true, "error": "no such table: hidden_value", "rows": [], "columns": []])
      precondition(draft.queryIssue?.summary == "no such table")
      draft.job = "stopped-fixture"
      draft.stopRequest = QueryStop()
      draft.stopRequest?.job = draft.job
      draft.showPage(["done": true, "error": "已停止", "rows": [], "columns": []])
      precondition(draft.queryIssue == nil)
      draft.job = ""
      draft.changed = false
      ws.closeCurrent()
      precondition(ws.current === tab && ws.pageCount == before.3)
      print("QA: AI section selection, preview parity, stopped job, canceled and imported drafts OK")
    }

    func checkContextDispatch(_ menus: [NSMenu], owner: MainWindow, workspace: Workspace) {
      let commands = menus.flatMap(commandLeaves)
      let disabled = verifyDispatch(commands)
      precondition(commands.count > 50)
      let prior = menuTestWindow
      menuTestWindow = owner
      defer { menuTestWindow = prior }
      guard let menu = NSApp.mainMenu, let window = owner.window else { preconditionFailure() }
      let previous = window.firstResponder
      window.makeFirstResponder(workspace.tree)
      defer { window.makeFirstResponder(previous) }
      let leaves = commandLeaves(menu)
      let handlers = leaves.map { $0.handler }
      var routed = [String]()
      defer {
        for (item, handler) in zip(leaves, handlers) { item.handler = handler }
      }
      for item in leaves {
        let key = item.identifier?.rawValue ?? ""
        item.handler = { routed.append(key) }
      }
      for (n, code, expected) in [(2, UInt16(120), "menu.renameTable"), (6, 97, "menu.alterTable")] {
        let key = Chord.function(n).key
        let event = NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [.function], timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: key,
          charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        routed.removeAll()
        precondition(Shortcuts.shared.handleAlternate(event, workspace: workspace))
        let enabled = Shortcuts.shared.isAvailable(expected)
        precondition(owner.permits(expected) == enabled, expected)
        if workspace.profile.lite && n == 6 { precondition(!enabled) }
        precondition(routed == (enabled ? [expected] : []), expected)
      }
      print("QA: \(commands.count) context actions, \(disabled) disabled, table F2 and F6 routed OK")
    }
  }
#endif
