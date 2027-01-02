#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    private func checkManagementRecovery(_ ws: Workspace) {
      let previous = ws.catalogSender
      defer { ws.catalogSender = previous }
      var starts = 0
      var delayed: ((Result<Any, Error>) -> Void)?
      ws.catalogSender = { request, reply in
        switch request.str("op") {
        case "start":
          starts += 1
          if starts == 3 { delayed = reply }
          else if starts == 2 { reply(.failure(PierError("refresh offline"))) }
          else { reply(.success(["job": "report"])) }
        case "page":
          reply(.success(["done": true, "pages": 1, "columns": ["item"], "rows": [["one"], ["two"]]] as Object))
        case "release": reply(.success(true))
        default: preconditionFailure(request.str("op"))
        }
      }
      ws.manage(.version)
      let page = ws.activeTool?.controller as! ManagementPage
      let views = page.root.subviews.flatMap(\.subviews)
      let search = views.compactMap { $0 as? NSSearchField }.first!
      let scroll = page.root.subviews.compactMap { $0 as? NSScrollView }.first!
      let table = scroll.documentView as! NSTableView
      precondition(table.numberOfRows == 2)
      page.reload()
      let status = views.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("refresh offline") }!
      search.stringValue = "one"
      page.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
      page.tableView(table, didClick: table.tableColumns[0])
      precondition(table.numberOfRows == 1 && starts == 2 && status.stringValue.contains("refresh offline"))
      page.reload()
      page.stop()
      delayed?(.failure(PierError("late")))
      page.tableView(table, didClick: table.tableColumns[0])
      precondition(starts == 3 && status.stringValue.contains(L("manage.stopped")))
      page.reload()
      precondition(starts == 4 && status.stringValue == L("diff.count", ["shown": "1", "total": "2"]))
      page.close()
    }

    private func checkLegacyComparison() {
      let owner = MainWindow()
      defer { owner.window?.orderOut(nil) }
      let ws = Workspace(["id": "legacy", "name": "Test", "mode": "Manual", "host": "fixture.invalid",
        "database": "shop", "revision": 1], owner: owner, restore: true)
      ws.database = "shop"
      let tables = Node("Tables", "tables")
      tables.children = [Node("a", "table"), Node("b", "table")]
      ws.nodes = [tables, Node("Views", "views")]
      owner.workspaces = [ws]
      let ui = ComparisonSheet(owner, sources: [ws])
      owner.comparison = ui
      ui.left.select(0, preferred: "a")
      ui.right.select(0, preferred: "b")
      let missing = "MySqlError { ERROR 1054 (42S22): Unknown column 'GENERATION_EXPRESSION' in 'field list' }"
      var reads = [String](), releases = 0
      var failure = missing
      ws.catalogSender = { req, reply in
        switch req.str("op") {
        case "start":
          precondition(req.flag("transient") && !req.flag("confirmed"))
          reads.append(req.str("sql"))
          reply(.success(["job": String(reads.count)]))
        case "page":
          let sql = reads[Int(req.str("job"))! - 1]
          let fallback = !sql.contains("GENERATION_EXPRESSION")
          if sql.contains("TABLE_NAME='a'") && !fallback {
            reply(.success(["done": true, "error": failure]))
          } else {
            var row: [Any] = ["n", "int", NSNull(), "YES", "", NSNull(), "VIRTUAL GENERATED", "1", ""]
            if !fallback { row.append("id+1") }
            reply(.success(["done": true, "pages": 1, "rows": [row]]))
          }
        case "release": releases += 1; reply(.success(true))
        default: preconditionFailure("Unexpected comparison operation")
        }
      }
      ui.load()
      precondition(ui.loaded && reads.count == 3 && releases == 3)
      precondition(ui.visible.first?.status == .unverified && !ui.sync.isEnabled)
      precondition(reads.filter { !$0.contains("GENERATION_EXPRESSION") }.count == 1)
      ui.swapSides()
      precondition(ui.visible.first?.status == .unverified && reads.count == 3)
      failure = "ERROR 1142 (42000): denied"
      ui.load()
      precondition(!ui.loaded && ui.status.stringValue.contains("1142") && reads.count == 5)
      precondition(releases == reads.count)
      ui.right.select(0, preferred: "b")
      ui.load()
      precondition(ui.loaded && reads.count == 6 && releases == 6)
      ui.swapSides()
      precondition(reads.count == 6)
      ui.load()
      precondition(reads.count == 7 && releases == 7)
      ui.invalidate()
      owner.comparison = nil
      var suggestions = [String]()
      var deliver: ((String) -> Void)?
      let directory = CatalogBrowser(workspace: ws, refresh: false) { frame, reply in
        switch frame.str("op") {
        case "catalogOpen": reply(.success(["catalog": "names"]))
        case "catalogPage":
          suggestions.append(frame.str("query"))
          deliver = { name in
            let result: Object = ["names": [name], "start": 0, "total": 1]
            let empty: Object = ["names": [String](), "start": 0, "total": 0]
            reply(.success(["groups": [result, empty, empty], "version": 1, "count": 1,
              "finished": true, "cached": false, "namesReady": true, "verified": true] as Object))
          }
        case "catalogRelease": reply(.success(true))
        default: preconditionFailure(frame.str("op"))
        }
      }
      ws.directory = directory
      directory.service.start()
      let picker = ComparisonSource("fixture", [ws])
      picker.select(0)
      func typeName(_ query: String) {
        picker.table.stringValue = query
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: picker.table))
      }
      ["a", "ab", "a"].forEach(typeName)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        precondition(picker.table.stringValue == "a" && suggestions == ["a"])
        let stale = deliver!
        ["ab", "a"].forEach(typeName)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
          precondition(suggestions == ["a", "a"])
          deliver?("active")
          stale("abandoned")
          precondition(picker.comboBox(picker.table, completedString: "a") == "active")
          deliver = nil
          directory.close()
        }
      }
      print("QA: legacy column fallback, release, side swap, unknown formula and permission error OK")
    }

    func checkComparison(_ w: MainWindow, _ folder: String, _ phase: Int = 0, _ attempt: Int = 0) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
        func retry() {
          if attempt > 100 {
            print("Comparison timeout", phase, w.comparison?.status.stringValue ?? "")
            exit(143)
          }
          self.checkComparison(w, folder, phase, attempt + 1)
        }
        guard let ws = w.active else { exit(144) }
        if phase == 0 {
          guard w.window?.attachedSheet == nil else { return retry() }
          self.checkLegacyComparison()
          self.checkManagementRecovery(ws)
          w.compareStructures()
          guard let sheet = w.comparison else { exit(145) }
          sheet.left.select(0, preferred: "orders")
          sheet.right.select(0, preferred: "customers")
          sheet.load()
        } else if phase == 8 {
          guard w.comparison == nil, w.window?.attachedSheet == nil else { return retry() }
          // Closing a sample session replaces its in-memory schema. The preceding
          // comparison can also target a view unrelated to the next inspection.
          guard !ws.catalogBusy,
            let orders = ws.nodes.first?.children.first(where: { $0.title == "orders" }),
            ws.tree.row(forItem: orders) >= 0 else { return retry() }
          ws.tree.selectRowIndexes([ws.tree.row(forItem: orders)], byExtendingSelection: false)
          precondition(ws.shape?.table == "orders")
          print("QA: schema diff, stale read cancellation, search, swap, empty groups, same table, DDL and close OK")
          if Self.reviewGroup == "compare" { self.finishGroup(); return }
          ws.showStructure()
          self.checkStructure(w, folder, 0, 0)
          return
        } else {
          guard let ui = w.comparison else { exit(146) }
          guard ui.loaded else { return retry() }
          func select(_ item: SchemaSection) {
            ui.pages.selectedSegment = item.rawValue
            ui.changePage()
          }
          switch phase {
          case 1:
            precondition(ui.panel.surface != nil && w.permits("ui.find"))
            precondition(ui.panel.focus(ui.list) && w.viewRefreshTarget != nil)
            precondition(ui.panel.focus(ui.left.table))
            let field = ui.left.table.currentEditor() as! NSTextView
            field.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
              replacementRange: NSRange(location: field.string.utf16.count, length: 0))
            ui.left.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: ui.left.table))
            precondition(field.hasMarkedText() && ui.loaded && !w.permits("ui.find"))
            field.insertText("", replacementRange: field.markedRange())
            precondition(!field.hasMarkedText() && ui.left.table.stringValue == "orders" && ui.loaded)
            let prior = self.menuTestWindow
            self.menuTestWindow = w
            precondition(self.menuKey(w, "f", 3, .command))
            self.menuTestWindow = prior
            precondition(ui.search.currentEditor() != nil && ui.search.currentEditor() === w.window?.firstResponder)
            precondition(ui.panel.focus(ui.list))
            precondition(ui.all.count == 8 && ui.visible.count == 7 && ui.list.numberOfRows == 7)
            precondition(ui.all.first?.status == .same && ui.all.first?.name == "id")
            precondition(ui.all.last?.status == .added && ui.details.count == 5)
            precondition(ui.left.comboBox(ui.left.table, completedString: "ord") == "orders")
            ui.panel.appearance = NSAppearance(named: .aqua)
            self.snapshot(ui.root, "compare-light", folder)
            ui.search.stringValue = "region"
            ui.filterRows()
            precondition(ui.visible.map(\.name) == ["region"])
            ui.swapSides()
            precondition(ui.visible.count == 1 && ui.visible[0].status == .added)
            ui.filter.selectItem(at: 1)
            ui.search.stringValue = ""
            ui.filterRows()
            precondition(ui.visible.count == 8)
            let original = ui.root.frame.size
            ui.root.setFrameSize(ui.panel.contentMinSize)
            ui.root.appearance = NSAppearance(named: .darkAqua)
            ui.layout()
            precondition(ui.root.bounds.width == 838 && ui.pages.frame.maxX < ui.filter.frame.minX)
            precondition(ui.search.frame.minX > ui.filter.frame.maxX && ui.search.frame.maxX < ui.refresh.frame.minX)
            precondition(ui.count.frame.minX > ui.pages.frame.maxX && ui.count.frame.maxX < ui.filter.frame.minX)
            precondition(ui.count.stringValue.contains("8") && ui.count.intrinsicContentSize.width <= ui.count.frame.width)
            let normal = ui.count.stringValue
            ui.count.stringValue = "100000/100000"
            precondition(ui.count.intrinsicContentSize.width <= ui.count.frame.width && ui.search.frame.width >= 90)
            ui.count.stringValue = normal
            let row = ui.list.rect(ofRow: ui.list.selectedRow)
            precondition(row.minY >= ui.list.visibleRect.minY && row.maxY <= ui.list.visibleRect.maxY)
            self.snapshot(ui.root, "compare-dark", folder)
            ui.root.setFrameSize(original)
            ui.root.appearance = nil
            ui.layout()
            precondition(ui.count.stringValue == L("diff.count", ["shown": "8", "total": "8"]))
            ui.swapSides()
            select(.indexes)
          case 2:
            precondition(ui.all.isEmpty && !ui.empty.isHidden)
            select(.references)
          case 3:
            precondition(ui.all.isEmpty)
            select(.triggers)
          case 4:
            precondition(ui.all.isEmpty)
            select(.ddl)
          case 5:
            precondition(!w.permits("ui.find") && ui.search.isHidden)
            precondition(
              ui.originals[0].string.contains("CREATE TABLE orders")
                && ui.originals[1].string.contains("CREATE TABLE customers"))
            self.snapshot(ui.root, "compare-ddl", folder)
            ui.right.select(0, preferred: "orders")
            select(.columns)
          case 6:
            precondition(
              ui.all.count == 6 && ui.all.allSatisfy { $0.status == .same } && ui.visible.count == 6
            )
            ui.left.table.stringValue = "missing"
            let prior = self.menuTestWindow
            self.menuTestWindow = w
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
              windowNumber: w.window!.windowNumber, context: nil, characters: "r", charactersIgnoringModifiers: "r",
              isARepeat: false, keyCode: 15)!
            precondition(ui.panel.focus(ui.list) && self.routeViewShortcut(event))
            self.menuTestWindow = prior
            precondition(!ui.loaded && ui.visible.isEmpty && !ui.copy.isEnabled)
            ui.left.select(0, preferred: "customers")
            ui.load()
            ui.left.select(0, preferred: "sales")
            ui.load()
          case 7:
            precondition(
              ui.all.contains(where: { $0.name == "revenue" })
                && !ui.all.contains(where: { $0.name == "city" }))
            ui.close()
          default: exit(147)
          }
        }
        self.checkComparison(w, folder, phase + 1)
      }
    }
  }
#endif
