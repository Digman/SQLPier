#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkMCPAccess(_ folder: String, done: @escaping () -> Void) {
      guard let window = settings.window, let view = window.contentView?.superview,
        ProcessInfo.processInfo.environment["SQLPIER_HOME"]?.hasPrefix("/tmp/sqlpier-visual.")
          == true
      else { exit(170) }
      let pane = settings.access
      precondition(
        pane.loaded && pane.records.count == 1 && pane.records[0].str("id") == "demo")
      let original = window.contentView!.frame.size
      func fixture(_ name: String, _ host: String, _ db: String) -> String {
        let profile: Object = [
          "name": name, "host": host, "database": db, "environment": "Testing",
          "user": "report", "remember": false,
        ]
        let saved = try! RPC.call(["op": "save_locked", "profile": profile]) as! Object
        precondition(saved.flag("locked") && !saved.flag("mcp"))
        return saved.str("id")
      }
      let one = fixture("Inventory", "stock.example.test", "warehouse")
      let two = fixture("Analytics", "db.example.test", "metrics")
      let three = fixture("Storefront", "shop.example.test", "catalog")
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
        mock.load()
        mock.toggleAll()
        reply(true)
        mock.confirm(true)
        precondition(calls == ["list", "permissions", "list"])
        precondition(!mock.loaded && !mock.busy && mock.records.isEmpty && !mock.grant.isEnabled)
        mock.sender = { r, callback in
          precondition(r.str("op") == "list")
          callback(.success(rows))
        }
        mock.load()
        mock.toggleAll()
        precondition(mock.grant.isEnabled && !mock.revoke.isEnabled)
        print("QA: lost MCP reply and readback disable changes without retry. Fresh read restores controls.")
      }
      func verifiedOff() {
        precondition(pane.loaded && pane.records.allSatisfy { !$0.flag("mcp") })
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 0)
        let remaining = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(remaining.shared == 0 && remaining.ready == 0)
        print("QA: bundled stdio preflight found 17 tools and confirmed revocation")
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
      func mixed() {
        precondition(pane.records.map { $0.flag("mcp") } == [true, true, false, false])
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 2 && status.num("lockedSharedCount") == 1)
        let service = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(service.tools == 17 && service.shared == 2 && service.ready == 1)
        precondition(
          StatusMenu.serviceTitle(status).contains(L("access.summary", ["on": "2", "locked": "1"])))
        pane.filter.selectItem(at: 3)
        pane.filterChanged()
        precondition(pane.visible.count == 1 && pane.visible.first?.str("id") == one)
        pane.select.performClick(nil)
        precondition(pane.revoke.isEnabled && !pane.grant.isEnabled)
        pane.filter.selectItem(at: 0)
        pane.filterChanged()
        precondition(pane.selected.isEmpty)
        pane.toggle(0)
        pane.toggle(2)
        precondition(pane.grant.isEnabled && pane.revoke.isEnabled)
        self.snapshot(view, "settings-mcp", folder)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 840, height: 504))
        pane.select.performClick(nil)
        precondition(pane.selected.count == 4 && pane.select.state == .on)
        self.snapshot(view, "mcp-dark", folder)
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(original)
        next(verifiedOff)
        reply(true)
        pane.revoke.performClick(nil)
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
        reply(false, capture: true)
        pane.grant.performClick(nil)
        precondition(!pane.busy && pane.selected.count == 2)
        let status = try! RPC.call(["op": "status"]) as! Object
        precondition(status.num("sharedCount") == 0)
        let remaining = try! MCPProbe.run(progress: Progress(totalUnitCount: -1))
        precondition(remaining.shared == 0 && remaining.ready == 0)
        print("QA: bundled stdio preflight found 17 tools and confirmed revocation")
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
      next(loaded)
      pane.load()
    }
  }
#endif
