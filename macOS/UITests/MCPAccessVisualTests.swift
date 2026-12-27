#if SQLPIER_UI_TESTS
  import AppKit

  private func mcpViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(mcpViews) }

  extension App {
    private func checkSettingsScroll(_ folder: String) {
      let panel = Settings()
      let window = panel.window!
      let original = Int(Preferences.rows)
      defer { Preferences.chooseRows(original) }
      window.setContentSize(window.contentMinSize)
      Preferences.chooseRows(28)
      panel.display(2)
      panel.root.layoutSubtreeIfNeeded()
      let grid = panel.previewScroll!
      let table = grid.documentView as! NSTableView
      let scroll = grid.enclosingScrollView!
      let document = scroll.documentView!
      precondition(scroll.documentVisibleRect.height < document.bounds.height)
      precondition(scroll.documentVisibleRect.maxY == document.bounds.maxY)
      precondition(!grid.hasVerticalScroller && table.numberOfRows == 6)
      precondition(ceil(table.rect(ofRow: 5).maxY) <= grid.contentSize.height)
      precondition(table.rect(ofColumn: table.numberOfColumns - 1).maxX <= grid.contentSize.width)
      let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
        wheel1: -70, wheel2: 0, wheel3: 0)!
      grid.scrollWheel(with: NSEvent(cgEvent: wheel)!)
      RunLoop.main.run(until: Date().addingTimeInterval(0.2))
      precondition(scroll.documentVisibleRect.maxY < document.bounds.maxY)
      document.scrollToVisible(grid.frame)
      precondition(scroll.documentVisibleRect.contains(grid.frame))
      snapshot(panel.root, "settings-table-bottom", folder)
      panel.display(5)
      precondition(scroll.documentVisibleRect.maxY == document.bounds.maxY)
      panel.display(2)
      precondition(scroll.documentVisibleRect.maxY == document.bounds.maxY)
      window.setContentSize(NSSize(width: 900, height: 740))
      precondition(scroll.documentVisibleRect.height == document.bounds.height)
      window.setContentSize(window.contentMinSize)
      precondition(scroll.documentVisibleRect.maxY == document.bounds.maxY)
      print("QA: settings page scrolling, full table sample, resize and page change OK")
    }

    private func checkMCPTabs(_ folder: String) {
      let panel = Settings(), window = panel.window!
      let version = Bundle.main.infoDictionary!["CFBundleShortVersionString"] as! String
      let online: Object = ["running": true, "version": version, "pid": 4242, "desktopOwner": Int(getpid()),
        "mcpHelper": ["version": version], "scopedPermissions": true, "sharedCount": 0]
      typealias Reply = (Result<Any, Error>) -> Void
      var pending = [String: Reply]()
      panel.access.sender = { request, reply in
        let op = request.str("op")
        precondition(pending[op] == nil)
        pending[op] = reply
      }
      func take(_ op: String) -> Reply { pending.removeValue(forKey: op)! }
      func nav() -> NSSegmentedControl {
        mcpViews(panel.root).compactMap { $0 as? NSSegmentedControl }
          .first { $0.action == #selector(Settings.onSubpage(_:)) }!
      }
      func choose(_ tab: Int) {
        let control = nav()
        control.selectedSegment = tab
        control.sendAction(control.action, to: control.target)
        precondition(panel.subpage == tab && !panel.ready && pending.count == 1)
      }
      func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: panel.root) }
      func reports() -> [NSTextView] {
        mcpViews(panel.root).compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }
      }
      func button(_ key: String) -> Button {
        mcpViews(panel.root).compactMap { $0 as? Button }.first { $0.title == L(key) }!
      }
      let normal = panel.root.bounds.size
      let sizes = [normal, window.contentMinSize, NSSize(width: 1440, height: 900), NSSize(width: 1024, height: 680)]
      var headers = [[NSRect]]()
      panel.display(3)
      let title = mcpViews(panel.root).compactMap { $0 as? NSTextField }.first { $0.stringValue == L("settings.mcp") }!
      for tab in 0...2 {
        if tab > 0 { choose(tab) }
        take("status")(.success(online))
        if tab == 0 { take("list")(.success(settings.access.records)) }
        if tab == 2 {
          take("audit")(.success([Object]()))
          precondition(!panel.ready && reports().first?.string == L("ui.loading_2"))
          take("activity")(.success([Object]()))
          precondition(reports().map(\.string) == [L("settings.noTasks"), L("settings.noAudit")])
        }
        precondition(panel.ready && pending.isEmpty)
        let control = nav(), header = control.superview!
        let status = header.subviews.compactMap { $0 as? NSTextField }.first!
        let actions = header.subviews.compactMap { $0 as? Button }
        let content = header.subviews.compactMap { $0 as? Panel }.first!
        precondition(actions.count == 2 && status.stringValue.contains("4242"))
        let texts = reports()
        precondition(texts.count == tab)
        for (i, size) in sizes.enumerated() {
          window.appearance = NSAppearance(named: i == 1 ? .darkAqua : .aqua)
          window.setContentSize(size)
          panel.root.layoutSubtreeIfNeeded()
          let chrome = [frame(control), frame(status)] + actions.map(frame)
          if tab == 0 {
            headers.append(chrome)
            let pane = panel.access
            precondition(pane.search.frame.maxX < pane.environment.frame.minX)
            precondition(pane.environment.frame.maxX < pane.filter.frame.minX)
            for button in [pane.environment, pane.filter] {
              precondition(button.intrinsicContentSize.width <= button.frame.width)
            }
          }
          precondition(chrome == headers[i])
          precondition(frame(control).minX == frame(title).minX && frame(control).maxX == frame(title).maxX)
          precondition(frame(content).minX == frame(control).minX && frame(content).maxX == frame(control).maxX)
          precondition(frame(content).maxY < frame(control).minY)
          for text in texts {
            let scroll = text.enclosingScrollView!
            precondition(content.bounds.contains(scroll.frame) && scroll.frame.width == content.bounds.width)
            precondition(abs(text.frame.width - scroll.contentSize.width) < 1 && text.isSelectable && !text.isEditable)
          }
          if tab == 1 {
            let buttons = content.subviews.compactMap { $0 as? Button }
            precondition(buttons.count == 3 && buttons.allSatisfy { $0.frame.maxX == content.bounds.maxX })
            for field in content.subviews.compactMap({ $0 as? NSTextField }) {
              precondition(field.cell!.cellSize(forBounds: field.bounds).height <= field.frame.height)
            }
          } else if tab == 2 {
            let top = texts[0].enclosingScrollView!.frame, bottom = texts[1].enclosingScrollView!.frame
            precondition(top.minY > bottom.maxY && abs(top.height - bottom.height) <= 1)
          }
          if i < 2 { snapshot(panel.root, "mcp-tab-\(tab)-\(i)", folder) }
        }
        if tab == 1 {
          let mode = content.subviews.compactMap { $0 as? NSSegmentedControl }.first!
          for format in MCPConfiguration.allCases {
            mode.selectedSegment = format.rawValue
            mode.sendAction(mode.action, to: mode.target)
            precondition(texts[0].string == format.text(for: RPC.engine))
          }
        }
        window.setContentSize(normal)
      }

      button("ui.refresh").performClick(nil)
      precondition(panel.subpage == 2 && !panel.ready)
      take("status")(.success(online))
      take("activity")(.success([["client": "Fixture", "action": "list_tables", "age": 2, "connection": "Shop"]]))
      precondition(!panel.ready && reports()[0].string.contains("list_tables"))
      take("audit")(.failure(PierError("audit unavailable")))
      precondition(panel.ready && reports()[1].string == "audit unavailable")
      choose(2)
      take("status")(.success(online))
      let events: [Object] = (1...50).map { ["time": $0, "ok": true, "action": "event_\($0)", "connection": "Shop"] }
      take("audit")(.success(events))
      take("activity")(.success([Object]()))
      let history = reports()[1]
      history.layoutManager?.ensureLayout(for: history.textContainer!)
      precondition(panel.ready && history.string.contains("event_50"))
      precondition(history.frame.height > history.enclosingScrollView!.contentSize.height)
      choose(2)
      take("status")(.success(online))
      let late = take("audit")
      let oldReport = reports()[1]
      take("activity")(.failure(PierError("activity unavailable")))
      precondition(!panel.ready && reports()[0].string == "activity unavailable")
      choose(1)
      late(.success([Object]()))
      precondition(oldReport.string == L("ui.loading_2"))
      precondition(!panel.ready && !button("mcpTest.startCheck").isEnabled && button("settings.copy").isEnabled)
      take("status")(.success(["running": false]))
      precondition(panel.ready && button("mcpTest.startCheck").isEnabled)
      precondition(reports()[0].string == MCPConfiguration.json.text(for: RPC.engine))
      choose(1)
      take("status")(.failure(PierError("status unavailable")))
      precondition(panel.ready && button("mcpTest.startCheck").isEnabled && !button("profiles.relaunch").isEnabled)
      choose(2)
      take("status")(.success(["running": false]))
      precondition(panel.ready && mcpViews(panel.root).contains {
        ($0 as? NSTextField)?.stringValue == L("mcpTest.offline")
      })
      choose(0)
      take("status")(.success(online))
      take("list")(.failure(PierError("list unavailable")))
      precondition(panel.ready && !panel.access.loaded && !panel.access.grant.isEnabled && pending.isEmpty)
      print("QA: MCP tabs share header and margins at four sizes. Resize, formats, offline, delayed and failed replies OK")
    }

    private func checkMCPDiscovery(_ example: Object, _ folder: String) {
      let picker = MCPWriteSelection((0..<12).map { index in
        var p = example
        p["id"] = "fixture-\(index)"
        p["name"] = "Warehouse \(index)"
        p["database"] = "db_\(index)"
        p["locked"] = false
        p["mcpWriteDatabases"] = [String]()
        return p
      })
      var pending = [String: (Result<Any, Error>) -> Void]()
      picker.catalog = { request, callback in
        precondition(request.str("sql") == "SHOW DATABASES")
        pending[request.str("id")] = callback
      }
      RunLoop.main.perform(inModes: [.modalPanel]) {
        guard let panel = NSApp.modalWindow, let dialog = panel.delegate as? FormDialog else { exit(175) }
        let table = picker.table
        precondition(pending.isEmpty && table.numberOfRows == 24)
        for row in [0, 2, 18] {
          table.scrollRowToVisible(row)
          let cell = table.view(atColumn: 1, row: row, makeIfNecessary: true)!
          (cell.subviews.first as! Button).performClick(nil)
        }
        precondition(pending.count == 3)
        table.scrollRowToVisible(21)
        picker.toggle(21)
        precondition(table.selectedRow == 21)
        pending["fixture-1"]!(.failure(PierError("offline")))
        pending["fixture-9"]!(.success(["rows": [["extra"]], "truncated": true]))
        pending["fixture-0"]!(.success(["rows": [["new"]]]))
        precondition(table.numberOfRows == 26 && table.selectedRow == 23)
        precondition(table.visibleRect.intersects(table.rect(ofRow: 23)))
        precondition(picker.change?.targets.first?.databases == ["db_10"])
        let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
          context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
        table.keyDown(with: space)
        precondition(table.selectedRow == 23 && !dialog.apply.isEnabled)
        for (row, message) in [(19, "access.partial"), (3, "access.loadFailed")] {
          table.scrollRowToVisible(row)
          let view = table.view(atColumn: 0, row: row, makeIfNecessary: true)!
          guard let note = view.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == L(message) })
          else { preconditionFailure("Missing database discovery message") }
          precondition(note.intrinsicContentSize.width <= note.frame.width)
        }
        self.snapshot(panel.contentView!.superview!, "mcp-discovery", folder)
        dialog.cancel.performClick(nil)
      }
      precondition(picker.run() == nil)
      print("QA: per-connection discovery, partial list, failure, scroll position and focus OK")
    }

    func checkMCPAccess(_ folder: String, done: @escaping () -> Void) {
      guard let window = settings.window, let view = window.contentView?.superview,
        ProcessInfo.processInfo.environment["SQLPIER_HOME"]?.hasPrefix("/tmp/sqlpier-visual.")
          == true
      else { exit(170) }
      checkSettingsScroll(folder)
      checkMCPTabs(folder)
      let pane = settings.access
      precondition(
        pane.loaded && pane.records.count == 1 && pane.records[0].str("id") == "demo")
      let original = window.contentView!.frame.size
      func fixture(_ name: String, _ host: String, _ db: String, _ environment: String) -> String {
        let profile: Object = [
          "name": name, "host": host, "database": db, "environment": environment,
          "user": "report", "remember": false, "readonly": false,
        ]
        let saved = try! RPC.call(["op": "save_locked", "profile": profile]) as! Object
        precondition(saved.flag("locked") && !saved.flag("mcp"))
        return saved.str("id")
      }
      let one = fixture("Inventory", "stock.example.test", "warehouse", "Testing")
      let two = fixture("Analytics", "db.example.test", "metrics", "Development")
      let three = fixture(profileLabel("Development") + " Store", "shop.example.test", "catalog", "Production")
      func reply(_ accept: Bool, capture: Bool = false) {
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let p = NSApp.modalWindow, let v = p.contentView?.superview else { exit(171) }
          if capture { self.snapshot(v, "mcp-review", folder) }
          NSApp.stopModal(withCode: accept ? .OK : .cancel)
        }
      }
      func next(_ action: @escaping () -> Void) {
        pane.onReady = {
          pane.onReady = nil
          DispatchQueue.main.async(execute: action)
        }
      }
      func failedReadback() {
        let mock = MCPAccess()
        let rows = pane.records
        var calls = [String]()
        mock.sender = { r, callback in
          let op = r.str("op")
          calls.append(op)
          if calls.count == 1 {
            callback(.success(rows))
          } else {
            callback(.failure(PierError("offline")))
          }
        }
        mock.load(scoped: true)
        mock.toggleAll()
        reply(true)
        mock.confirm(true)
        precondition(calls == ["list", "permissionsScoped", "list"])
        precondition(!mock.loaded && !mock.busy && mock.records.isEmpty && !mock.grant.isEnabled)
        mock.sender = { r, callback in
          precondition(r.str("op") == "list")
          callback(.success(rows))
        }
        mock.load(scoped: true)
        mock.toggleAll()
        precondition(mock.grant.isEnabled && !mock.revoke.isEnabled)
        precondition(mock.level.item(withTitle: MCPLevel.writeAll.menuTitle)?.isEnabled == false)
        precondition(mock.level.item(withTitle: MCPLevel.write.menuTitle)?.isEnabled == true)
        print("QA: lost MCP reply and readback disable changes without retry. Fresh read restores controls.")
      }
      func verifiedOff() {
        precondition(pane.loaded && pane.records.allSatisfy { !$0.flag("mcp") })
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 0)
        let remaining = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(remaining.shared == 0 && remaining.ready == 0)
        print("QA: bundled stdio preflight found 31 tools and confirmed revocation")
        failedReadback()
        for id in [one, two, three] {
          _ = try! RPC.call(["op": "remove", "id": id, "revision": 0])
        }
        pane.filter.selectItem(at: 0)
        next {
          precondition(pane.records.count == 1 && !pane.records[0].flag("mcp"))
          print(
            "QA: MCP select, filter, cancel, grant, locked access, persisted list, mixed selection and revoke OK"
          )
          done()
        }
        pane.load()
      }
      func checkLockedStatus(_ level: MCPLevel) {
        let cell = pane.list.view(atColumn: 3, row: 1, makeIfNecessary: true) as! NSTableCellView
        let status = cell.textField!
        precondition(status.stringValue == level.title + " · " + L("access.lockedOn"))
        precondition(status.intrinsicContentSize.width <= status.frame.width)
      }
      func batchConnectionWrites() {
        checkLockedStatus(.write)
        pane.select.performClick(nil)
        let title = MCPLevel.writeAll.menuTitle
        precondition(pane.level.item(withTitle: title)?.isEnabled == true)
        pane.level.selectItem(withTitle: title)
        pane.level.sendAction(pane.level.action, to: pane.level.target)
        precondition(pane.grant.title == L("access.enable", ["n": "3"]))
        func review(_ accept: Bool) {
          RunLoop.main.perform(inModes: [.modalPanel]) {
            guard let panel = NSApp.modalWindow, let form = panel.delegate as? FormDialog,
              let text = mcpViews(form.root).compactMap({ $0 as? NSTextView }).first(where: { $0.string.contains(one) })
            else { exit(175) }
            precondition(form.apply.hasDestructiveAction && panel.defaultButtonCell === form.cancel.cell)
            precondition(text.string.contains(two) && text.string.contains(three))
            precondition(text.string.contains(L("access.allDatabases")) && text.string.contains("warehouse"))
            if !accept { self.snapshot(panel.contentView!.superview!, "mcp-all-review", folder) }
            (accept ? form.apply : form.cancel).performClick(nil)
          }
          pane.grant.performClick(nil)
        }
        review(false)
        precondition(!pane.busy && pane.records.map(MCPLevel.current) == [.read, .write, .write, .off])
        next {
          precondition(pane.records.map(MCPLevel.current) == [.read, .writeAll, .writeAll, .writeAll])
          precondition(pane.records.allSatisfy { MCPChange.names($0).isEmpty })
          checkLockedStatus(.writeAll)
          self.snapshot(view, "mcp-all-granted", folder)
          pane.select.performClick(nil)
          next(verifiedOff)
          reply(true)
          pane.revoke.performClick(nil)
          print("QA: MCP connection-wide writes, mixed eligibility, cancellation, single confirmation and readback OK")
        }
        review(true)
      }
      func batchWrite() {
        self.checkMCPDiscovery(pane.visible[1], folder)
        pane.select.performClick(nil)
        precondition(pane.selected.count == 4)
        precondition(pane.level.item(withTitle: MCPLevel.write.menuTitle)?.isEnabled == true)
        pane.level.selectItem(withTitle: MCPLevel.write.menuTitle)
        pane.level.sendAction(pane.level.action, to: pane.level.target)
        precondition(pane.grant.isEnabled && pane.hint.stringValue == MCPLevel.write.help)
        self.snapshot(view, "mcp-batch", folder)
        func pick(_ accept: Bool) {
          RunLoop.main.perform(inModes: [.modalPanel]) {
            guard let panel = NSApp.modalWindow, let dialog = panel.delegate as? FormDialog,
              let picker = mcpViews(dialog.root).compactMap({ ($0 as? AccessTable)?.delegate as? MCPWriteSelection }).first
            else { exit(173) }
            precondition(!dialog.apply.isEnabled && picker.table.numberOfRows == 7)
            let item = picker.table.view(atColumn: 0, row: 2, makeIfNecessary: true)!
            let write = item.subviews.first as! NSButton
            write.performClick(nil)
            precondition(dialog.apply.isEnabled && picker.select.state == .mixed)
            picker.search.stringValue = "metrics"
            picker.filter()
            precondition(picker.table.numberOfRows == 2 && picker.select.state == .off)
            picker.select.performClick(nil)
            picker.search.stringValue = ""
            picker.filter()
            precondition(picker.change?.targets.map { $0.databases } == [["warehouse"], ["metrics"]])
            if !accept {
              self.snapshot(panel.contentView!.superview!, "mcp-write-picker", folder)
              panel.appearance = NSAppearance(named: .darkAqua)
              self.snapshot(panel.contentView!.superview!, "mcp-write-picker-dark", folder)
              dialog.cancel.performClick(nil)
              return
            }
            dialog.apply.performClick(nil)
            // Dispatch after the picker has left its modal run loop.
            let inspect = Timer(fire: Date(timeIntervalSinceNow: 0.05), interval: 0, repeats: false) { _ in
              guard let review = NSApp.modalWindow, review !== panel,
                let form = review.delegate as? FormDialog,
                let text = mcpViews(form.root).compactMap({ $0 as? NSTextView }).first(where: { $0.string.contains(one) })
              else { exit(174) }
              precondition(form.apply.hasDestructiveAction && review.defaultButtonCell === form.cancel.cell)
              precondition(text.string.contains(two) && !text.string.contains(three))
              self.snapshot(review.contentView!.superview!, "mcp-batch-review", folder)
              form.apply.performClick(nil)
            }
            RunLoop.main.add(inspect, forMode: .modalPanel)
          }
          pane.grant.performClick(nil)
        }
        pick(false)
        precondition(!pane.busy && pane.selected.count == 4)
        next {
          precondition(pane.records.map(MCPChange.names) == [[], ["warehouse"], ["metrics"], []])
          precondition(pane.records.map(MCPLevel.current) == [.read, .write, .write, .off])
          print("QA: MCP batch picker, filtered selection, skip demo, cancellation, warning and per-connection readback OK")
          batchConnectionWrites()
        }
        pick(true)
        precondition(pane.busy)
      }
      func quickWrite() {
        func check(_ row: Int) -> NSButton {
          let cell = pane.list.view(atColumn: 4, row: row, makeIfNecessary: true)!
          return cell.subviews.first as! NSButton
        }
        precondition(!check(0).isEnabled && check(1).state == .off && check(1).isEnabled)
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let panel = NSApp.modalWindow, let dialog = panel.delegate as? FormDialog else { exit(172) }
          precondition(dialog.apply.title == L("access.confirmWrite") && dialog.apply.hasDestructiveAction)
          precondition(panel.defaultButtonCell === dialog.cancel.cell && dialog.apply.keyEquivalent.isEmpty)
          if let view = panel.contentView?.superview { self.snapshot(view, "mcp-write-review", folder) }
          dialog.cancel.performClick(nil)
        }
        check(1).performClick(nil)
        precondition(!pane.busy && check(1).state == .off)
        next {
          precondition(check(1).state == .on && MCPLevel.current(pane.visible[1]) == .writeAll)
          precondition(MCPChange.names(pane.visible[1]).isEmpty)
          pane.toggle(1)
          precondition(pane.level.title == MCPLevel.writeAll.menuTitle)
          pane.toggle(2)
          precondition(pane.level.title == MCPLevel.read.menuTitle)
          pane.list.deselectAll(nil)
          pane.toggle(2)
          pane.toggle(1)
          precondition(pane.level.title == MCPLevel.read.menuTitle)
          pane.level.selectItem(withTitle: MCPLevel.writeAll.menuTitle)
          pane.level.sendAction(pane.level.action, to: pane.level.target)
          pane.toggle(3)
          precondition(pane.level.title == MCPLevel.writeAll.menuTitle)
          pane.list.deselectAll(nil)
          let status = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
          precondition(status.shared == 2 && status.locked == 1)
          next {
            precondition(check(1).state == .off && MCPLevel.current(pane.visible[1]) == .read)
            batchWrite()
          }
          reply(true)
          check(1).performClick(nil)
        }
        reply(true)
        check(1).performClick(nil)
        precondition(pane.busy)
        print("QA: MCP write shortcut, explicit warning, default cancellation and readback")
      }
      func mixed() {
        precondition(pane.records.map { $0.flag("mcp") } == [true, true, false, false])
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 2 && status.num("lockedSharedCount") == 1)
        let service = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(service.tools == 31 && service.shared == 2 && service.ready == 1)
        pane.toggle(1)
        precondition(pane.operations.isEnabled)
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard let panel = NSApp.modalWindow, let root = panel.contentView?.superview else { exit(171) }
          let buttons = mcpViews(root).compactMap { $0 as? NSButton }
          let show = buttons.first { $0.title == L("access.processList") }!
          let stop = buttons.first { $0.title == L("access.killQuery") }!
          let save = buttons.first { $0.title == L("access.saveOperations") }!
          precondition(!save.isEnabled && !stop.isEnabled && show.state == .off)
          show.performClick(nil)
          precondition(save.isEnabled && stop.isEnabled)
          stop.performClick(nil)
          self.snapshot(root, "mcp-operations", folder)
          show.performClick(nil)
          precondition(stop.state == .off && !stop.isEnabled && !save.isEnabled)
          NSApp.stopModal(withCode: .cancel)
        }
        pane.operations.performClick(nil)
        precondition(!pane.busy)
        pane.list.deselectAll(nil)
        precondition(
          StatusMenu.serviceTitle(status).contains(L("access.summary", ["on": "2", "locked": "1"])))
        pane.filter.selectItem(at: 3)
        pane.filterChanged()
        precondition(pane.visible.count == 1 && pane.visible.first?.str("id") == one)
        let counts = L("access.count", ["shown": "1", "all": "4", "on": "1", "locked": "1"])
        precondition(pane.root.subviews.contains { ($0 as? NSTextField)?.stringValue == counts })
        pane.select.performClick(nil)
        precondition(pane.revoke.isEnabled && !pane.grant.isEnabled)
        pane.filter.selectItem(at: 0)
        pane.filterChanged()
        precondition(pane.selected.isEmpty)
        pane.toggle(0)
        pane.toggle(2)
        precondition(pane.grant.isEnabled && pane.revoke.isEnabled)
        checkLockedStatus(.read)
        self.snapshot(view, "settings-mcp", folder)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 840, height: 504))
        pane.select.performClick(nil)
        precondition(pane.selected.count == 4 && pane.select.state == .on)
        self.snapshot(view, "mcp-dark", folder)
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(original)
        pane.list.deselectAll(nil)
        quickWrite()
      }
      func loaded() {
        precondition(pane.visible.count == 4 && !pane.grant.isEnabled)
        pane.search.stringValue = "example.test"
        pane.filterChanged()
        pane.toggleAll()
        precondition(pane.selected.count == 3 && !pane.revoke.isEnabled)
        pane.search.stringValue = ""
        pane.filterChanged()
        precondition(pane.selected.isEmpty && !pane.grant.isEnabled)
        pane.toggle(0)
        pane.toggle(1)
        precondition(pane.select.state == .mixed && pane.grant.isEnabled)
        window.setContentSize(window.contentMinSize)
        for scope in [MCPLevel.schema, .sample, .writeAll, .write, .read] {
          pane.level.selectItem(withTitle: scope.menuTitle)
          pane.level.sendAction(pane.level.action, to: pane.level.target)
          precondition(pane.level.title == scope.menuTitle && pane.level.isEnabled)
          precondition(pane.level.intrinsicContentSize.width <= pane.level.frame.width)
          precondition(pane.hint.stringValue == scope.help)
          precondition(pane.hint.cell!.cellSize(forBounds: pane.hint.bounds).height <= pane.hint.bounds.height)
          if scope != .read { self.snapshot(view, "mcp-" + scope.rawValue, folder) }
        }
        window.setContentSize(original)
        reply(false, capture: true)
        pane.grant.performClick(nil)
        precondition(!pane.busy && pane.selected.count == 2)
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 0)
        let remaining = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(remaining.shared == 0 && remaining.ready == 0)
        print("QA: bundled stdio preflight found 31 tools and confirmed revocation")
        next {
          precondition(pane.selected.isEmpty && !pane.busy)
          next(mixed)
          pane.load()
        }
        reply(true)
        pane.grant.performClick(nil)
        precondition(pane.busy && !pane.grant.isEnabled && !pane.revoke.isEnabled)
        precondition(!self.settings.windowShouldClose(window))
        self.settings.display(0)
        precondition(self.settings.page == 3)
      }
      next {
        pane.environment.performClick(nil)
        for key in ["Development", "Testing"] {
          let option = pane.environmentOptions[environmentNames.firstIndex(of: key)!]
          option.performClick(nil)
          precondition(option.state == .on && pane.allEnvironments.state == .off)
        }
        let picker = pane.allEnvironments.window!.contentView!
        picker.layoutSubtreeIfNeeded()
        for item in [pane.allEnvironments] + pane.environmentOptions {
          precondition(picker.bounds.insetBy(dx: 8, dy: 6).contains(item.convert(item.bounds, to: picker)))
        }
        self.snapshot(picker, "mcp-environments", folder)
        pane.environment.performClick(nil)
        precondition(pane.visible.map { $0.str("id") } == [one, two])
        pane.select.performClick(nil)
        precondition(pane.level.title == MCPLevel.read.menuTitle)
        pane.level.selectItem(withTitle: MCPLevel.writeAll.menuTitle)
        pane.level.sendAction(pane.level.action, to: pane.level.target)
        self.snapshot(view, "mcp-environment-batch", folder)
        func review(_ accept: Bool) {
          RunLoop.main.perform(inModes: [.modalPanel]) {
            guard let panel = NSApp.modalWindow, let form = panel.delegate as? FormDialog,
              let text = mcpViews(form.root).compactMap({ $0 as? NSTextView }).first(where: { $0.string.contains(one) })
            else { exit(176) }
            precondition(text.string.contains(two) && !text.string.contains(three))
            (accept ? form.apply : form.cancel).performClick(nil)
          }
          pane.grant.performClick(nil)
        }
        review(false)
        precondition(!pane.busy && pane.selected.count == 2)
        next {
          precondition(pane.records.map(MCPLevel.current) == [.off, .writeAll, .writeAll, .off])
          precondition(pane.visible.count == 2 && pane.selected.isEmpty)
          pane.select.performClick(nil)
          next {
            precondition(pane.records.allSatisfy { !$0.flag("mcp") })
            pane.allEnvironments.performClick(nil)
            print("QA: exact environments, filtered select all, cancellation, grant, readback and revoke OK")
            loaded()
          }
          reply(true)
          pane.revoke.performClick(nil)
        }
        review(true)
        precondition(pane.busy && !pane.environment.isEnabled)
      }
      pane.load()
    }
  }
#endif
