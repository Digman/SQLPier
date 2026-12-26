#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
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
      ui.invalidate()
      owner.comparison = nil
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
            ui.panel.setContentSize(NSSize(width: 838, height: 484))
            ui.panel.appearance = NSAppearance(named: .darkAqua)
            self.snapshot(ui.root, "compare-dark", folder)
            ui.panel.setContentSize(NSSize(width: 1004, height: 640))
            ui.panel.appearance = NSAppearance(named: .aqua)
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
            ui.load()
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
