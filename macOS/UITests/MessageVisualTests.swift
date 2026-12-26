#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkMessageLog(_ tab: QueryPane, _ folder: String) {
      let original = tab.messages
      let view = tab.detail
      let appearance = tab.window?.appearance
      defer {
        tab.window?.appearance = appearance
        tab.messages = original
        tab.showSection("ui.messages")
      }
      var log = QueryMessages()
      let success = L("result.read", ["rows": "100", "ms": "15"])
      let sql = "SELECT id, customer FROM orders WHERE status = 'paid' LIMIT 100;"
      log.record(job: "1", text: success, sql: sql, failed: false)
      log.record(job: "2", text: L("ui.verify_outcome")
        + "MySqlError { ERROR 1064 (42000): You have an error in your SQL syntax; check the manual "
        + "that corresponds to your server version for the right syntax to use near 'GROUP BY' at line 1 }",
        sql: "SELECT * FROM orders LIMIT GROUP BY customer;", failed: true)
      log.record(job: "3", text: L("query.unknown"), sql: "UPDATE orders SET status = 'paid' WHERE id = 12;",
        failed: true, warning: true)
      log.record(job: "4", text: success, sql: sql, failed: false)
      log.record(job: "5", text: L("ui.verify_outcome")
        + "MySqlError { ERROR 1146 (42S02): Table 'demo.items' doesn't exist }",
        sql: "SELECT id, price FROM items\nWHERE price > 20 ORDER BY price DESC;", failed: true)
      tab.messages = log
      tab.showSection("ui.messages")
      guard let storage = view.textStorage, let lm = view.layoutManager, let container = view.textContainer
      else { preconditionFailure("Message text system missing") }
      func layout() {
        tab.layoutSubtreeIfNeeded()
        lm.ensureLayout(for: container)
        view.viewWillDraw()
      }
      layout()
      let firstSQL = view.messageRows[0].sql!
      let code = (view.string as NSString).range(of: "ERROR 1146")
      precondition(view.string == log.text() && !view.isEditable && view.isSelectable && view.usesFindBar)
      precondition(container.widthTracksTextView && !view.isHorizontallyResizable)
      precondition(storage.attribute(.foregroundColor, at: code.location, effectiveRange: nil) as? NSColor == OutputText.messageError)
      precondition(lm.temporaryAttribute(.foregroundColor, atCharacterIndex: firstSQL.location,
        effectiveRange: nil) as? NSColor == Design.keyword)
      precondition(lm.temporaryAttribute(.foregroundColor, atCharacterIndex: code.location, effectiveRange: nil) == nil)
      for (name, theme) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        tab.window?.appearance = NSAppearance(named: theme)
        view.needsDisplay = true
        view.effectiveAppearance.performAsCurrentDrawingAppearance { snapshot(tab.detailBox, "messages-" + name, folder) }
      }
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      view.setSelectedRange(firstSQL)
      tab.applyPreferences()
      precondition(view.selectedRange() == firstSQL)
      precondition(!view.isRichText && view.writeSelection(to: board, types: view.writablePasteboardTypes))
      precondition(board.data(forType: .rtf) == nil)
      precondition(board.string(forType: .string) == (view.string as NSString).substring(with: firstSQL))
      tab.messages.errorsOnly = true
      tab.showSection("ui.messages")
      precondition(!view.string.contains(success) && view.string.contains("ERROR 1064") && view.messageRows.count == 3)
      checkHistoryLog(tab, folder, board)
      precondition(view.messageRows.isEmpty && view.historyRows.isEmpty && view.highlightedRows.isEmpty)
      precondition(view.isRichText && view.font == TextRole.result.font)
      precondition((storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.headIndent ?? 0 == 0)
      let long = String(repeating: "SELECT '🍎', 1 FROM orders; ", count: 48)
      for i in 0..<100 { log.record(job: "wide-\(i)", text: success, sql: long, failed: false) }
      tab.messages = log
      let start = DispatchTime.now().uptimeNanoseconds
      tab.showSection("ui.messages")
      view.viewWillDraw()
      let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1000
      precondition(view.messageRows.count == 100 && view.highlightedRows.contains(0) && !view.highlightedRows.contains(99))
      print("QA messages: 100 records, initial visible SQL", view.highlightedRows.count, "layout + highlight µs", elapsed)
      view.scrollRangeToVisible(view.messageRows[99].sql!)
      view.viewWillDraw()
      precondition(view.highlightedRows.contains(99))
      tab.showResult(0)
      tab.changeView(true)
      precondition(view.messageRows.isEmpty && view.string.contains("customer") && view.font == TextRole.result.font)
      tab.changeView(false)
    }

    private func checkHistoryLog(_ tab: QueryPane, _ folder: String, _ board: NSPasteboard) {
      let original = tab.timeline, view = tab.detail, box = tab.detailBox
      let editor = tab.editor, selection = editor.selectedRange()
      // 独立保存插入前的字节，避免复用 NSTextStorage 的可变字符串。
      let sql = String(decoding: Array(editor.string.utf8), as: UTF8.self)
      let changed = tab.changed, job = tab.job, lease = tab.lease
      guard let lm = view.layoutManager, let container = view.textContainer, let storage = view.textStorage,
        let window = tab.window, let ws = tab.workspace, ws.current === tab else { exit(182) }
      defer {
        tab.timeline = original
        tab.changed = changed
        editor.setSelectedRange(selection)
        tab.showResult(0)
        tab.changeView(true)
        tab.changeView(false)
      }
      let multi = "SELECT id, customer, '🌊' AS icon\nFROM orders WHERE status = 'paid'\nORDER BY id DESC LIMIT 50;"
      let records: [(String, QueryRecord.State, Int)] = [
        ("SELECT COUNT(*) FROM orders;", .success, 12), ("SELECT CURRENT_TIMESTAMP;", .success, 3),
        ("SELECT CURRENT_TIMESTAMP;", .success, 1), ("SELECT * FROM missing_table;", .failed, 4),
        (multi, .success, 102), ("SELECT * FROM orders;", .partial, 127568),
        ("UPDATE orders SET status = 'paid' WHERE id = 42;", .unknown, 0),
        ("SELECT 'unclosed", .failed, 4), ("SELECT 8;", .success, 5),
      ]
      tab.timeline = QueryTimeline()
      for (i, record) in records.enumerated().reversed() {
        let key = String(i)
        tab.timeline.begin(record.0, job: key, profile: tab.profile, database: "main",
          date: Date(timeIntervalSince1970: 1_700_000_000 - Double(i * 13)))
        if record.1 == .unknown { tab.timeline.markUnknown(job: key) }
        else { tab.timeline.finish(job: key, state: record.1, milliseconds: record.2) }
      }
      tab.showSection("ui.history")
      func layout() {
        box.layoutSubtreeIfNeeded()
        lm.ensureLayout(for: container)
        view.viewWillDraw()
      }
      layout()
      precondition(view.string == records.map { $0.0 }.joined(separator: "\n"))
      precondition(view.messageRows.isEmpty && view.historyRows.map(\.state) == records.map { $0.1 })
      precondition(!view.isRichText && !view.isEditable && view.isSelectable && view.usesFindBar)
      let rows = view.historyRows
      func frame(_ offset: Int) -> NSRect {
        lm.lineFragmentUsedRect(forGlyphAt: lm.glyphIndexForCharacter(at: offset), effectiveRange: nil)
      }
      for row in rows {
        let rect = frame(row.sql.location)
        let at = view.historyOffset(at: NSPoint(x: 16, y: view.textContainerOrigin.y + rect.midY))
        precondition(at.map { HistoryLog.record(at: $0, in: rows) } == row.id)
      }
      precondition(view.historyOffset(at: NSPoint(x: 4, y: view.textContainerOrigin.y + frame(rows.last!.sql.location).maxY + 22)) == nil)
      let middle = (view.string as NSString).range(of: "FROM orders WHERE").location
      precondition(abs(frame(middle).minX - frame(rows[4].sql.location).minX) < 1)
      precondition(lm.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) as? NSColor == Design.keyword)
      precondition((storage.attribute(.toolTip, at: rows[3].sql.location, effectiveRange: nil) as? String)?.contains(L("history.failed")) == true)
      for (name, theme) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        window.appearance = NSAppearance(named: theme)
        view.needsDisplay = true
        view.effectiveAppearance.performAsCurrentDrawingAppearance { snapshot(box, "history-" + name, folder) }
      }
      let full = box.frame
      box.setFrameSize(.init(width: 279, height: full.height))
      layout()
      precondition(view.historyIndent < 100 && view.historyIndent > 22)
      let wrapped = frame(NSMaxRange(rows[4].sql) - 1)
      let hit = view.historyOffset(at: NSPoint(x: 100, y: view.textContainerOrigin.y + wrapped.midY))
      precondition(hit.map { HistoryLog.record(at: $0, in: rows) } == rows[4].id)
      snapshot(box, "history-narrow", folder)
      box.frame = full
      layout()
      precondition(view.historyIndent > 100)
      view.setSelectedRange(rows[1].sql)
      tab.applyPreferences()
      precondition(view.selectedRange() == rows[1].sql && view.writeSelection(to: board, types: view.writablePasteboardTypes))
      precondition(board.string(forType: .string) == records[1].0 && board.data(forType: .rtf) == nil)
      let range = NSRange(location: 0, length: min(6, editor.string.utf16.count))
      editor.setSelectedRange(range)
      window.makeFirstResponder(view)
      let menu = tab.textOutputMenu(at: middle, to: board)
      let keys = menu.items.compactMap { $0.identifier?.rawValue }
      precondition(Array(keys.prefix(4)) == ["ctx.copySQL", "library.insert", "history.openSQL", "library.pin"])
      func invoke(_ key: String, in menu: NSMenu) {
        guard let command = menu.items.first(where: { $0.identifier?.rawValue == key }) as? CommandItem else { exit(183) }
        command.invoke()
      }
      invoke("ctx.copySQL", in: menu)
      precondition(board.string(forType: .string) == multi)
      invoke("output.copyAll", in: menu)
      precondition(board.string(forType: .string) == view.string)
      guard let undo = editor.undoManager else { exit(184) }
      undo.beginUndoGrouping()
      invoke("library.insert", in: menu)
      undo.endUndoGrouping()
      precondition(window.firstResponder === editor && editor.string == (sql as NSString).replacingCharacters(in: range, with: multi))
      undo.undoNestedGroup()
      precondition(editor.string == sql && tab.job == job && tab.lease == lease && !tab.running)
      editor.setSelectedRange(NSRange(location: sql.utf16.count, length: 0))
      let insert = tab.textOutputMenu(at: rows[3].sql.location, to: board)
      undo.beginUndoGrouping()
      invoke("library.insert", in: insert)
      undo.endUndoGrouping()
      precondition(editor.string == sql + records[3].0)
      undo.undoNestedGroup()
      precondition(editor.string == sql)
      window.makeFirstResponder(view)
      tab.findInOutputOrEditor(next: false)
      precondition(box.isFindBarVisible)
      let hide = NSMenuItem()
      hide.tag = NSTextFinder.Action.hideFindInterface.rawValue
      view.performTextFinderAction(hide)
      let stale = tab.textOutputMenu(at: 0, to: board)
      let previous = board.changeCount
      tab.showSection("ui.messages")
      invoke("ctx.copySQL", in: stale)
      invoke("library.insert", in: stale)
      precondition(board.changeCount == previous && editor.string == sql && view.historyRows.isEmpty)
      let long = String(repeating: "SELECT '🍎', 1 FROM orders; ", count: 48)
      tab.history = Array(repeating: long, count: 100)
      let start = DispatchTime.now().uptimeNanoseconds
      tab.showSection("ui.history")
      view.viewWillDraw()
      let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1000
      precondition(view.historyRows.count == 100 && view.highlightedRows.contains(0) && !view.highlightedRows.contains(99))
      print("QA history: 100 records, visible SQL", view.highlightedRows.count, "layout + highlight µs", elapsed)
      view.scrollRangeToVisible(view.historyRows[99].sql)
      view.viewWillDraw()
      precondition(view.highlightedRows.contains(99))
      let huge = String(repeating: "1", count: SQLPreview.highlightLimit + 1)
      tab.history = [huge]
      tab.showSection("ui.history")
      view.viewWillDraw()
      precondition(view.string == huge && view.highlightedRows.isEmpty)
      tab.history = []
      tab.showSection("ui.history")
      precondition(view.string.isEmpty && view.historyRows.isEmpty && !tab.canSaveHistory)
      print("QA history: copy, insert, undo, find, narrow layout, stale menu and large SQL OK")
    }
  }
#endif
