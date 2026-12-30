#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// All metadata and execution responses are local fixtures. Manual mode
    /// prevents any catalog request even when the test switches databases.
    func checkWorkflows(_ folder: String) {
      let owner = MainWindow()
      guard let window = owner.window else { preconditionFailure() }
      window.alphaValue = 0
      window.ignoresMouseEvents = true
      window.setContentSize(NSSize(width: 1024, height: 680))
      func make(_ scope: String = "") -> Workspace {
        let p: Object = [
          "id": UUID().uuidString, "revision": 4, "name": "Studio",
          "host": "localhost", "port": 3306, "mode": "Manual", "database": scope,
        ]
        let ws = Workspace(p, owner: owner, restore: true)
        ws.catalogSender = { _, _ in preconditionFailure("Manual mode queried the catalog") }
        ws.directorySender = ws.catalogSender
        ws.database = "orders"
        ws.newTab(sql: "SELECT 1;\nSELECT 2;\n")
        owner.workspaces.append(ws)
        return ws
      }
      let left = make()
      owner.activate(left)
      window.contentView?.layoutSubtreeIfNeeded()
      guard let tab = left.current else { preconditionFailure() }
      let tabFrames = left.strip.buttons.map(\.frame)
      let stripWidth = left.strip.documentView!.frame.width
      guard let close = left.strip.documentView!.subviews.compactMap({ $0 as? Button }).first(where: {
        $0.symbol == "xmark"
      }) else { preconditionFailure("Expected a close button for every query tab") }
      precondition(close.isHidden == false && tab.tabButton?.frame == tabFrames[0])
      let mouse = NSEvent.mouseEvent(
        with: .mouseMoved, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
      tab.tabButton?.mouseExited(with: mouse)
      precondition(tab.tabButton?.frame == tabFrames[0])
      precondition(left.strip.buttons.map(\.frame) == tabFrames)
      precondition(left.strip.documentView!.frame.width == stripWidth)
      precondition(!owner.permits("ui.compare"))
      let right = make()
      owner.splitCompare()
      precondition(owner.peer === right && owner.active === left && window.attachedSheet == nil)
      owner.selectFocus(right)
      owner.splitCompare()
      precondition(owner.peer == nil && owner.active === right)
      let third = make("orders")
      let menu = owner.splitMenu(right)
      precondition(menu.items.count == 2 && Set(menu.items.map(\.title)).count == 2)
      let beside =
        owner.connectionMenu(left).items.first {
          $0.identifier?.rawValue == "split.beside"
        } as? CommandItem
      beside?.invoke()
      precondition(owner.active === right && owner.peer === left)
      owner.splitCompare()
      owner.activate(left)
      window.contentView?.layoutSubtreeIfNeeded()
      let original = tab.editor.string
      let tools = left.tableToolsMenu()
      let actions = tools.items.compactMap { $0.identifier?.rawValue }
      precondition(actions == Workspace.TableTool.allCases.map(\.rawValue))
      precondition(
        tools.items.contains { $0.identifier?.rawValue == "ui.create_table" && $0.isEnabled })
      precondition(
        !tools.items.contains { $0.identifier?.rawValue == "ui.add_column" && $0.isEnabled })
      tab.editor.goToLine()
      guard let jump = tab.top.subviews.compactMap({ $0 as? EditorLineJump }).first else {
        preconditionFailure("No in-editor line jump")
      }
      let key = #selector(NSResponder.insertNewline(_:))
      jump.entry.stringValue = "0"
      precondition(jump.control(jump.entry, textView: tab.editor, doCommandBy: key))
      tab.editor.goToLine()
      precondition(jump.superview === tab.top && jump.entry.currentEditor() != nil)
      jump.entry.stringValue = "2"
      precondition(jump.control(jump.entry, textView: tab.editor, doCommandBy: key))
      precondition(tab.editor.selectedRange().location == 10 && tab.editor.string == original)
      let old = tab.caption
      left.renameTab()
      guard let rename = tab.tabButton?.subviews.compactMap({ $0 as? InlineName }).first else {
        preconditionFailure("Expected tab rename in place")
      }
      precondition(rename.input.currentEditor()?.selectedRange.length == (old as NSString).length)
      rename.input.stringValue = "New"
      precondition(
        rename.control(
          rename.input, textView: tab.editor,
          doCommandBy: #selector(NSResponder.cancelOperation(_:))))
      precondition(tab.caption == old)
      left.renameTab()
      guard let editor = tab.tabButton?.subviews.compactMap({ $0 as? InlineName }).first else {
        preconditionFailure("Tab not editable after Escape")
      }
      editor.input.stringValue = "Research"
      precondition(editor.control(editor.input, textView: tab.editor, doCommandBy: key))
      precondition(tab.caption == "Research")
      let server = sampleCatalog()
      let defaults = CharacterOptions(charset: "latin1", collation: "latin1_swedish_ci")
      for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        for action in [DatabaseAction.create, .alter] {
          let sheet = DatabaseSheet(left, action: action, sender: { _, _ in preconditionFailure() })
          let dialog = sheet.dialog
          dialog.panel.appearance = NSAppearance(named: appearance)
          precondition(!dialog.apply.isEnabled)
          sheet.install(server, defaults: defaults)
          precondition(!dialog.apply.isEnabled)
          if action == .create {
            precondition(sheet.name.isEditable && sheet.encoding.value.inherit)
            precondition(sheet.encoding.collation.title.contains(defaults.collation))
            sheet.name.stringValue = "analytics"
            sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
          } else {
            precondition(!sheet.name.isEditable && sheet.name.stringValue == "orders")
            precondition(sheet.encoding.value == server.database)
          }
          precondition(dialog.apply.isEnabled == (action == .create))
          precondition(dialog.apply.frame.minX - dialog.cancel.frame.maxX == DialogActions.gap)
          precondition(dialog.apply.frame.maxX + DialogActions.inset == dialog.root.bounds.width)
          precondition(sheet.name.frame.minX == sheet.encoding.charset.frame.minX)
          precondition(sheet.encoding.charset.frame.minX == sheet.encoding.collation.frame.minX)
          for control: NSControl in [sheet.name, sheet.encoding.charset, sheet.encoding.collation] {
            let label = control.superview?.subviews.compactMap { $0 as? NSTextField }.first {
              $0.frame.maxX < control.frame.minX && abs($0.frame.midY - control.frame.midY) <= 0.5
            }
            precondition(
              label != nil && label!.frame.height == ceil(label!.intrinsicContentSize.height))
          }
          dialog.panel.effectiveAppearance.performAsCurrentDrawingAppearance {
            snapshot(
              dialog.root, (action == .create ? "create-database-" : "alter-database-") + mode,
              folder)
          }
          sheet.encoding.charset.selectItem(withTitle: action == .create ? "utf8mb4" : "latin1")
          sheet.encoding.selectCharset()
          precondition(dialog.apply.isEnabled && sheet.encoding.collation.isEnabled)
          precondition(
            sheet.encoding.collation.itemTitles.dropFirst().allSatisfy {
              $0.hasPrefix(sheet.encoding.value.charset + "_")
            })
        }
      }
      var writes = 0
      let rejected = DatabaseSheet(left, action: .create) { frame, reply in
        precondition(frame.str("op") == "start" && frame.str("session") != tab.session)
        writes += 1
        reply(.failure(PierError("Duplicate database name", serverReply: true)))
      }
      rejected.install(server)
      rejected.name.stringValue = "analytics"
      rejected.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
      rejected.submit()
      precondition(
        writes == 1 && rejected.name.isEditable && rejected.name.stringValue == "analytics")
      precondition(rejected.note.stringValue == "Duplicate database name")
      let stale = DatabaseSheet(left, action: .create) { _, _ in preconditionFailure() }
      stale.install(server)
      stale.name.stringValue = "stale"
      stale.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
      precondition(stale.dialog.apply.isEnabled)
      owner.activate(right)
      stale.submit()
      precondition(!stale.dialog.apply.isEnabled)
      owner.activate(left)
      let drop = DatabaseSheet(left, action: .drop) { _, _ in preconditionFailure() }
      drop.install(server)
      precondition(!drop.dialog.apply.isEnabled)
      drop.submit()
      let count = pendingCloses
      var calls = [String]()
      let lost = DatabaseSheet(left, action: .create) { frame, reply in
        let op = frame.str("op")
        calls.append(op)
        switch op {
        case "start": reply(.success(["job": "creation", "lease": "private"]))
        case "page": reply(.success(["done": true, "error": "IoError { Connection lost }"]))
        case "close":
          precondition(frame.str("lease") == "private" && self.pendingCloses == count + 1)
          reply(.success(true))
        default: preconditionFailure()
        }
      }
      lost.install(nil)
      lost.name.stringValue = "analytics"
      lost.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
      lost.submit()
      lost.submit()
      precondition(calls == ["start", "page", "close"] && pendingCloses == count)
      precondition(lost.dialog.apply.isHidden && !lost.dialog.apply.isEnabled)
      precondition(lost.dialog.cancel.isEnabled && !lost.name.isEditable && left.tabs.count == 1)
      checkCreateSheet(left, window: window, originalTab: tab)
      precondition(
        left.database == "analytics" && left.databases.titleOfSelectedItem == "analytics")
      precondition(
        left.tabs.count == 2 && left.current?.editor.string == "" && tab.editor.string == original)
      precondition(tab.dbName == "orders")
      left.databaseAction(.drop, target: "wrong")
      precondition(left.tabs.count == 2)
      left.databaseAction(.drop, target: "analytics")
      precondition(left.tabs.count == 3 && left.current?.changed == true)
      precondition(
        left.current?.editor.string.contains("DROP DATABASE " + SQL.ident("analytics")) == true)
      third.databaseCreated("outside")
      precondition(third.database == "orders" && third.tabs.count == 1)
      precondition(third.hint.stringValue.contains("outside"))
      window.orderOut(nil)
      checkSchemaTools(folder)
      print(
        "QA: split, inline name, line jump, database defaults, creation and scope, DROP draft OK")
    }

    private func checkCreateSheet(_ workspace: Workspace, window: NSWindow, originalTab: QueryPane)
    {
      let previous = workspace.catalogSender
      defer { workspace.catalogSender = previous }
      var calls = [String]()
      workspace.catalogSender = { request, reply in
        precondition(request.str("sql") == MySQLCatalog.query("orders"))
        calls.append("options")
        let rows: Cells = [
          ["engine", "InnoDB", "DEFAULT", NSNull()],
          ["encoding", "utf8mb4", "utf8mb4_bin", "Yes"],
          ["database", "utf8mb4", "utf8mb4_bin", NSNull()],
        ]
        reply(.success(["rows": rows]))
      }
      var complete: ((Result<Any, Error>) -> Void)?
      let sheet = DatabaseSheet(workspace, action: .create) { frame, reply in
        let op = frame.str("op")
        calls.append(op)
        switch op {
        case "query":
          precondition(frame.str("sql") == "SHOW VARIABLES")
          reply(
            .success([
              "rows": [["character_set_server", "utf8mb4"], ["collation_server", "utf8mb4_bin"]]
            ]))
        case "start":
          precondition(frame.str("session") != originalTab.session && frame.flag("confirmed"))
          precondition(frame.str("sql") == "CREATE DATABASE " + SQL.ident("analytics") + ";")
          reply(.success(["job": "create", "lease": "sheet"]))
        case "page": complete = reply
        case "close":
          precondition(frame.str("lease") == "sheet")
          reply(.success(true))
        default: preconditionFailure()
        }
      }
      sheet.dialog.panel.alphaValue = 0
      sheet.dialog.panel.ignoresMouseEvents = true
      sheet.present(on: window)
      precondition(sheet.encoding.charset.title.contains("utf8mb4"))
      sheet.name.stringValue = "analytics"
      sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
      precondition(sheet.dialog.apply.title == L("database.create") && sheet.dialog.apply.isEnabled)
      sheet.dialog.apply.performClick(nil)
      sheet.dialog.accept()
      precondition(!sheet.dialog.cancel.isEnabled && !sheet.dialog.apply.isEnabled)
      precondition(sheet.dialog.panel.closeState == .busy)
      precondition(window.attachedSheet == nil && workspace.current === originalTab)
      precondition(sheet.dialog.panel.host === workspace.owner && sheet.dialog.panel.isMovable)
      precondition(!sheet.dialog.panel.styleMask.contains(.resizable))
      sheet.dialog.panel.performClose(nil)
      precondition(sheet.dialog.panel.presented)
      precondition(calls == ["options", "query", "start", "page"] && complete != nil)
      complete?(.success(["done": true, "error": NSNull(), "sets": 1, "affected": 1]))
      let deadline = Date().addingTimeInterval(2)
      while (window.attachedSheet != nil || workspace.database != "analytics") && Date() < deadline
      {
        RunLoop.current.run(until: Date().addingTimeInterval(0.005))
      }
      precondition(window.attachedSheet == nil && workspace.database == "analytics")
      precondition(!sheet.dialog.panel.presented)
      precondition(calls == ["options", "query", "start", "page", "close"])
      precondition(workspace.current?.changed == false && originalTab.dbName == "orders")
    }
  }
#endif
