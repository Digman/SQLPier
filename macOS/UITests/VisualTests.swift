#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// 在 RunLoop 回调中等待，不能阻塞需要接收结果的主队列。
    func waitForControl(line: UInt = #line, _ condition: () -> Bool) {
      let end = Date(timeIntervalSinceNow: 5)
      while !condition() && Date() < end {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
      }
      precondition(condition(), "等待控件状态超时", line: line)
    }

    func respondToAlert(_ accept: Bool) {
      RunLoop.main.perform(inModes: [.modalPanel]) {
        guard NSApp.modalWindow != nil else { exit(44) }
        NSApp.stopModal(withCode: accept ? .alertFirstButtonReturn : .alertSecondButtonReturn)
      }
    }
    // Live, read-only regression on an isolated SQLPier profile. Only the test
    // target contains this entry point. Do not capture the server's other schemas.
    func checkLab(
      _ w: MainWindow, _ folder: String, _ id: String, _ phase: Int = 0, _ attempt: Int = 0
    ) {
      guard UUID(uuidString: id) != nil,
        ProcessInfo.processInfo.environment["SQLPIER_HOME"]?.hasPrefix("/tmp/sqlpier-lab.") == true
      else { exit(80) }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        guard attempt < 65 else {
          print("Lab timeout phase", phase)
          exit(81)
        }
        func wait() { self.checkLab(w, folder, id, phase, attempt + 1) }
        func next() { self.checkLab(w, folder, id, phase + 1) }
        if phase == 0 {
          guard w.tab?.running == false, let p = w.profiles.first(where: { $0.str("id") == id })
          else { return wait() }
          guard p.str("host") == "127.0.0.1", p.num("port") == 3306,
            p.str("database") == "sqlpier_lab",
            !p.flag("locked"), !p.flag("mcp"), !p.flag("remember"), !p.flag("tls"),
            !p.flag("readonly")
          else { exit(82) }
          w.window?.setContentSize(NSSize(width: 1350, height: 820))
          w.chooseConnection(id)
          next()
          return
        }
        if phase == 1 {
          guard let list = w.chooser, list.selected?.str("id") == id, let editor = list.editor
          else { return wait() }
          precondition(!editor.needsSave && editor.keep.state == .on)
          editor.test.performClick(nil)
          next()
          return
        }
        if phase == 2 {
          guard let editor = w.chooser?.editor, !editor.testing else { return wait() }
          guard editor.successful else { exit(83) }
          editor.connectButton.performClick(nil)
          next()
          return
        }
        guard let ws = w.active, ws.profile.str("id") == id, ws.database == "sqlpier_lab",
          w.window?.attachedSheet == nil
            || [5, 6, 9, 12, 14, 15, 16, 17, 18, 21, 24, 26, 27].contains(phase)
        else { return wait() }
        func pick(_ name: String) -> Bool {
          guard let node = ws.nodes.first?.children.first(where: { $0.title == name }),
            ws.tree.row(forItem: node) >= 0
          else { return false }
          ws.tree.selectRowIndexes([ws.tree.row(forItem: node)], byExtendingSelection: false)
          return ws.selected === node
        }
        switch phase {
        case 3:
          guard pick("orders") else { return wait() }
          guard ws.databaseNames == ["sqlpier_lab"], ws.databases.itemTitles == ["sqlpier_lab"],
            ws.server?.children.map(\.title) == ["sqlpier_lab"]
          else { exit(95) }
          print(
            "Lab: GUI test, reconnect, scoped schema load OK, first objects in", ws.firstBatchMS,
            "ms")
          guard let shape = ws.shape else { return wait() }
          ws.openTableResult(shape)
        case 4:
          guard let t = ws.current, !t.running, !t.fields.isEmpty, t.rows.count == 6 else {
            return wait()
          }
          precondition(t.cols.count == 8 && t.cols[2] == "customer_email" && t.pk == [0])
          precondition(t.rows.contains { cellText($0[3]) == "香港" })
          self.snapshot(ws.right, "lab-orders", folder)
          ws.showStructure()
        case 5:
          guard let sheet = ws.inspector, sheet.ready, !sheet.ddl.isEmpty else { return wait() }
          precondition(
            sheet.columns.count == 8 && sheet.columns[2] == "customer_email"
              && sheet.ddl.contains("idx_region_summary")
              && sheet.ddl.contains("fk_orders_customer"))
          self.snapshot(sheet.root, "lab-columns", folder)
          sheet.segment.selectedSegment = 1
          sheet.selectSection()
        case 6:
          guard let sheet = ws.inspector, sheet.ready else { return wait() }
          let rows = sheet.grid.rows.filter {
            $0.count >= 8 && cellText($0[2]) == "idx_region_summary"
          }
          precondition(
            rows.map { cellText($0[4]) } == ["region", "created_at", "status", "customer_id"]
              && cellText(rows[0][7]) == "12" && cellText(rows[1][5]) == "D")
          let headers = sheet.grid.table.tableColumns
          precondition(
            headers.prefix(6).map { $0.title }
              == [
                "structure.index", "structure.method", "structure.ordinal", "structure.column",
                "index.prefix", "index.direction",
              ].map { L($0) })
          self.snapshot(sheet.root, "lab-indexes", folder)
          guard sheet.grid.table.rect(ofColumn: 6).maxX < sheet.grid.boxView.bounds.width else {
            print(
              "Index viewport overflow", sheet.grid.table.rect(ofColumn: 6).maxX,
              sheet.grid.boxView.bounds.width)
            exit(86)
          }
          print(
            "Lab: real orders, PK, SHOW CREATE, SHOW FULL COLUMNS, SHOW INDEX, DESC, prefix 12 OK")
          sheet.dismiss()
        case 7:
          guard ws.inspector == nil, pick("wide_metrics") else { return wait() }
          guard let shape = ws.shape else { return wait() }
          ws.openTableResult(shape)
        case 8:
          guard let t = ws.current, !t.running, t.cols.count == 131, t.fields.count == 131 else {
            return wait()
          }
          precondition(
            t.rows.count == 1 && cellText(t.rows[0][130]) == "130" && t.cols.last == "c130")
          t.grid.scrollColumnToVisible(130)
          ws.showStructure(1, adding: true, preselect: "c130")
        case 9:
          guard let editor = ws.inspector?.indexDesigner else { return wait() }
          precondition(editor.remaining.count == 130 && editor.model.columns.first?.name == "c130")
          editor.search.stringValue = "c12"
          editor.reload()
          guard let i = editor.remaining.firstIndex(where: { $0.name == "c129" }) else { exit(84) }
          editor.left.selectRowIndexes([i], byExtendingSelection: false)
          editor.includeRows()
          editor.move(-1)
          precondition(editor.preview.string.contains("(`c129`, `c130`)"))
          self.snapshot(editor.root, "lab-wide", folder)
          editor.back()
          ws.inspector?.dismiss()
          print(
            "Lab: 131-column SELECT, last value, native picker order, SQL preview and cancel OK")
        case 10:
          guard ws.inspector == nil, pick("orders") else { return wait() }
          guard let shape = ws.shape else { return wait() }
          ws.openTableResult(shape)
        case 11:
          guard let t = ws.current, t.tableName == "orders", t.canUseGrid, !t.fields.isEmpty,
            let index = t.display.firstIndex(where: { cellText($0[7]) == "中文与 English" })
          else { return wait() }
          precondition(t.typedPage && FieldSelection(tab: t, row: index, column: 7)?.edit != nil)
          precondition(
            t.display.contains { $0[7] is NSNull }
              && t.display.contains { ($0[7] as? String) == "" })
          t.inspect(row: index, column: 7)
        case 12:
          guard let viewer = ws.current?.fieldSheet else { return wait() }
          precondition(viewer.selection.name == "notes" && viewer.value == .text("中文与 English"))
          precondition(viewer.text.isEditable && !viewer.dirty)
          self.snapshot(viewer.root, "lab-field", folder)
          viewer.cancel()
        case 13:
          guard ws.current?.fieldSheet == nil else { return wait() }
          w.compareStructures()
          guard let ui = w.comparison else { exit(96) }
          guard let index = ui.left.sources.firstIndex(where: { $0 === ws }),
            ui.left.sources[index].profile.str("id") == id
          else { exit(100) }
          ui.left.select(index, preferred: "orders")
          ui.right.select(index, preferred: "wide_metrics")
          guard ui.left.scope === ws, ui.right.scope === ws,
            ui.left.shape?.database == "sqlpier_lab", ui.right.shape?.database == "sqlpier_lab",
            ui.left.shape?.table == "orders", ui.right.shape?.table == "wide_metrics"
          else { exit(101) }
          ui.load()
        case 14:
          guard let ui = w.comparison, ui.loaded else { return wait() }
          precondition(ui.all.count == 138 && ui.all.last?.name == "c130")
          precondition(ui.all.filter { $0.status == .added }.count == 130)
          guard let row = ui.visible.firstIndex(where: { $0.name == "amount" }) else { exit(97) }
          ui.list.selectRowIndexes([row], byExtendingSelection: false)
          self.snapshot(ui.root, "lab-compare", folder)
          ui.pages.selectedSegment = 1
          ui.changePage()
        case 15:
          guard let ui = w.comparison, ui.loaded else { return wait() }
          guard let row = ui.visible.firstIndex(where: { $0.name == "idx_region_summary" }) else {
            exit(98)
          }
          let keys = ui.visible[row].left?.summary ?? ""
          precondition(keys.contains("`region`(12), `created_at` DESC, `status`, `customer_id`"))
          ui.list.selectRowIndexes([row], byExtendingSelection: false)
          self.snapshot(ui.root, "lab-compare-index", folder)
          ui.pages.selectedSegment = 2
          ui.changePage()
        case 16:
          guard let ui = w.comparison, ui.loaded else { return wait() }
          precondition(
            ui.all.contains {
              $0.name == "fk_orders_customer" && $0.left?.summary.contains("customer_id") == true
            })
          ui.pages.selectedSegment = 3
          ui.changePage()
        case 17:
          guard let ui = w.comparison, ui.loaded else { return wait() }
          precondition(ui.all.isEmpty)
          ui.pages.selectedSegment = 4
          ui.changePage()
        case 18:
          guard let ui = w.comparison, ui.loaded else { return wait() }
          precondition(
            ui.originals[0].string.contains("idx_region_summary")
              && ui.originals[1].string.contains("c130"))
          self.snapshot(ui.root, "lab-compare-ddl", folder)
          ui.close()
        case 19:
          guard w.comparison == nil else { return wait() }
          print(
            "Lab: typed cells, Unicode, NULL, empty string, 131-column compare, DESC prefix, foreign key, triggers and DDL OK"
          )
          guard pick("orders"), let orders = ws.selected else { return wait() }
          ws.tree.expandItem(orders)
        case 20:
          guard let orders = ws.nodes.first?.children.first(where: { $0.title == "orders" }),
            orders.loaded,
            let fields = orders.children.first(where: { $0.kind == "fields" }),
            let column = fields.children.first(where: { $0.title == "amount" })
          else { return wait() }
          ws.tree.expandItem(fields)
          let n = ws.tree.row(forItem: column)
          guard n >= 0 else { return wait() }
          ws.activateObject(at: n)
        case 21:
          guard let inspector = ws.inspector, inspector.ready else { return wait() }
          precondition(inspector.page == 0 && inspector.selectedName == "amount")
          inspector.dismiss()
        case 22:
          guard ws.inspector == nil,
            let orders = ws.nodes.first?.children.first(where: { $0.title == "orders" }),
            let indexes = orders.children.first(where: { $0.kind == "indexes" })
          else { return wait() }
          ws.tree.expandItem(indexes)
        case 23:
          guard let orders = ws.nodes.first?.children.first(where: { $0.title == "orders" }),
            let indexes = orders.children.first(where: { $0.kind == "indexes" }), indexes.loaded,
            let index = indexes.children.first(where: { $0.title == "idx_region_summary" })
          else { return wait() }
          let n = ws.tree.row(forItem: index)
          guard n >= 0 else { return wait() }
          ws.activateObject(at: n)
        case 24:
          guard let inspector = ws.inspector, inspector.ready else { return wait() }
          precondition(inspector.page == 1 && inspector.selectedName == "idx_region_summary")
          inspector.dismiss()
        case 25:
          guard ws.inspector == nil else { return wait() }
          print(
            "Lab: object tree opens column amount and selects compound index idx_region_summary OK")
          guard pick("orders") else { return wait() }
          ws.showStructure(5)
        case 26:
          guard let inspector = ws.inspector, let options = inspector.tableOptions else {
            return wait()
          }
          guard inspector.ready, let server = options.options.server,
            let original = options.options.original
          else {
            if attempt == 40 { print("Lab option failure", inspector.status.stringValue) }
            return wait()
          }
          precondition(server.charsets.contains("utf8mb4") && !original.encoding.charset.isEmpty)
          precondition(
            !options.dirty && !options.apply.isEnabled && server.supports(original.encoding))
          self.snapshot(inspector.root, "lab-table-options", folder)
          print(
            "Lab: table metadata read only", server.engines.count, "engines", server.charsets.count,
            "charsets", server.collations.values.reduce(0) { $0 + $1.count }, "collations",
            original.encoding.charset,
            original.encoding.collation)
          let control = options.options
          control.comment.stringValue = "Display only · O'Neil"
          control.change()
          precondition(
            options.text.string.hasSuffix("COMMENT='Display only · O''Neil';")
              && !options.text.string.contains("CHARACTER SET") && options.apply.isEnabled)
          control.comment.stringValue = original.comment
          let chosen =
            original.encoding.collation == "utf8mb4_bin" ? "utf8mb4_unicode_ci" : "utf8mb4_bin"
          control.encoding.collation.selectItem(withTitle: chosen)
          control.encoding.selectCollation()
          precondition(
            options.text.string.contains("DEFAULT CHARACTER SET utf8mb4 COLLATE " + chosen)
              && !options.text.string.contains("CONVERT"))
          self.snapshot(inspector.root, "lab-table-diff", folder)
          control.convert.state = .on
          control.change()
          precondition(
            options.text.string.contains("CONVERT TO CHARACTER SET utf8mb4 COLLATE " + chosen))
          self.snapshot(inspector.root, "lab-table-convert", folder)
          self.respondToAlert(true)
          options.revert()
          precondition(!options.dirty && !options.apply.isEnabled)
          inspector.segment.selectedSegment = 0
          inspector.selectSection()
        case 27:
          guard let inspector = ws.inspector, inspector.ready, inspector.page == 0,
            !inspector.ddl.isEmpty,
            let index = inspector.columns.firstIndex(of: "customer_email")
          else { return wait() }
          inspector.grid.table.selectRowIndexes([index], byExtendingSelection: false)
          inspector.editField()
          guard let column = inspector.columnDesigner, !column.full,
            column.encoding.charset.isEnabled, column.server != nil
          else { exit(195) }
          column.encoding.charset.selectItem(withTitle: "utf8mb4")
          column.encoding.selectCharset()
          column.encoding.collation.selectItem(withTitle: "utf8mb4_bin")
          column.encoding.selectCollation()
          precondition(
            column.preview.string.contains("MODIFY COLUMN `customer_email`")
              && column.preview.string.contains("CHARACTER SET utf8mb4 COLLATE utf8mb4_bin"))
          self.snapshot(column.root, "lab-edit-column", folder)
          column.back()
          inspector.dismiss()
          print(
            "Lab: table and field option previews, conversion opt-in, reset and cancel, no DDL submitted OK"
          )
        case 28:
          guard ws.inspector == nil else { return wait() }
          precondition(ws.tabs.allSatisfy { !$0.changed && !$0.closeRisk.mayRollback })
          NSApp.terminate(nil)
          return
        default: exit(85)
        }
        next()
      }
    }

    static var reviewGroup: String? { ProcessInfo.processInfo.environment["SQLPIER_UI_GROUP"] }

    func finishGroup() {
      guard let group = Self.reviewGroup else { preconditionFailure() }
      print("QA group OK: \(group) \(Language.current.locale)")
      NSApp.terminate(nil)
    }

    private func checkGroup(_ group: String, _ w: MainWindow, _ folder: String) {
      switch group {
      case "schema": checkSchemaTools(folder); finishGroup()
      case "mcp":
        settings.present(3)
        waitForLayout("MCP") { self.settings.ready } then: {
          self.checkMCPAccess(folder) { self.finishGroup() }
        }
      case "editor", "paging", "table", "compare":
        if group == "editor" { autoreleasepool { checkEditingSurface(folder) } }
        waitForLayout("sample") { w.startPage?.ready == true } then: {
          w.openSample()
          self.waitForLayout("sample result") {
            w.tab?.canUseGrid == true && w.active?.catalogBusy == false
          } then: {
            guard let ws = w.active, let tab = w.tab else { exit(180) }
            switch group {
            case "editor":
              self.checkSessionGuards(w, ws, tab)
              self.checkEditor(w, tab, folder)
            case "paging":
              // 悬停和缓存读取会派回主队列，先退出 waitForLayout 的主队列回调。
              RunLoop.main.perform {
                self.checkPaging(ws, folder)
                self.finishGroup()
              }
            case "table": self.checkWorkspaceLayout(w, folder)
            default:
              w.open(ws.profile)
              self.waitForLayout("second sample") {
                w.active !== ws && w.tab?.canUseGrid == true && w.active?.catalogBusy == false
              } then: {
                guard let other = w.active else { exit(180) }
                w.showPair(other, ws)
                self.compareResultPages(w, folder) { self.checkComparison(w, folder) }
              }
            }
          }
        }
      default: preconditionFailure("Unknown UI test group")
      }
    }

    func capture(_ w: MainWindow, _ folder: String, attempt: Int) {
      if attempt == 0 {
        setbuf(stdout, nil)
        if let group = Self.reviewGroup {
          guard backgroundTests, ProcessInfo.processInfo.environment["SQLPIER_HOME"]?.hasPrefix("/tmp/sqlpier-visual.") == true,
            Self.gridFixture == nil, ProcessInfo.processInfo.environment["SQLPIER_LAB_ID"] == nil else { exit(174) }
          RunLoop.main.perform { self.checkGroup(group, w, folder) }
          return
        }
        if !Self.layoutReview && ProcessInfo.processInfo.environment["SQLPIER_LAB_ID"] == nil {
          // Start modal checks after applicationDidFinishLaunching has unwound.
          RunLoop.main.perform {
            // 同步检查共享一次事件循环，分组归还隐藏窗口和位图。
            autoreleasepool { self.checkWorkflows(folder) }
            autoreleasepool { self.checkSchemaTools(folder) }
            autoreleasepool { self.checkEditingSurface(folder) }
            autoreleasepool { self.checkCellPreviews(folder) }
            self.capture(w, folder, attempt: 1)
          }
          return
        }
      }
      if Self.layoutReview {
        checkLayout(w, folder)
        return
      }
      if let id = ProcessInfo.processInfo.environment["SQLPIER_LAB_ID"] {
        checkLab(w, folder, id)
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
        guard let t = w.tab, !t.running, t.rows.count > 0, w.active?.catalogBusy == false else {
          if attempt < 40 { self.capture(w, folder, attempt: attempt + 1) } else { exit(2) }
          return
        }
        let previous = NSApp.appearance
        for (sw, sh) in [(1024, 680), (1440, 900)] {
          w.window?.setContentSize(NSSize(width: sw, height: sh))
          for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            self.prepareSnapshot(w, appearance)
            let name = "\(sw)-\(mode)"
            w.root.effectiveAppearance.performAsCurrentDrawingAppearance {
              self.snapshot(w.root, name, folder)
              if sw == 1440, let frame = w.root.superview {
                self.snapshot(frame, "window-" + mode, folder)
              }
            }
            print("snapshot", name, t.rows.count, t.grid.numberOfColumns, t.gridBox.bounds.width)
          }
        }
        NSApp.appearance = previous
        guard let profile = w.active?.profile else { exit(46) }
        let a = TableShape(database: "main", table: "orders", lite: true, view: false)
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            let queries = SchemaMap.queries(database: "main", lite: true)
            func rows(_ sql: String) throws -> Cells {
              let data = try RPC.call([
                "op": "query", "id": profile.str("id"), "revision": profile.num("revision"), "sql": sql,
              ]) as? Object
              guard let data, !data.flag("truncated") else { throw PierError(L("map.limited")) }
              return data.rows
            }
            let schema = try SchemaMap(columns: rows(queries.columns), foreignKeys: rows(queries.links))
            precondition(
              schema.names == ["customers", "orders"]
                && schema.fields["orders"]?.first?.primary == true)
            let result =
              try RPC.call([
                "op": "query", "id": profile.str("id"), "revision": profile.num("revision"),
                "sql": a.search("Seattle", fields: ["customer", "region"]),
              ]) as? Object
            precondition((result?.rows.count ?? 0) > 0)
            print("QA: live schema map and table data search OK")
            DispatchQueue.main.async {
              let sample = SchemaMap(
                columns: [
                  ["orders", "id", "INTEGER", 1], ["orders", "customer_id", "INTEGER", 0],
                  ["orders", "status", "TEXT", 0], ["orders", "total", "DECIMAL", 0],
                  ["customers", "id", "INTEGER", 1], ["items", "order_id", "INTEGER", 0],
                ],
                foreignKeys: [
                  ["orders", "customer_id", "customers", "id"],
                  ["items", "order_id", "orders", "id"],
                ])
              let panel = RelationshipBrowser(sample, table: "orders")
              precondition(panel.canvas.links.count == 2)
              guard let workspace = w.active, workspace.current === t else { exit(46) }
              panel.present(workspace, table: "orders")
              guard let page = workspace.activeTool, page.workKind == .relationships,
                page.toolContent === panel.body else { exit(46) }
              workspace.layoutSubtreeIfNeeded()
              precondition(panel.count.frame.width >= panel.count.intrinsicContentSize.width)
              self.snapshot(workspace.right, "relationships", folder)
              panel.canvas.navigate?("customers")
              precondition(panel.canvas.focus == "customers" && panel.canvas.links.count == 1)
              page.finishTool()
              precondition(workspace.current === t && workspace.activeTool == nil)
              print("QA: schema metadata, primary key, incoming and outgoing navigation OK")
              self.checkCatalog(w, t, folder)
            }
          } catch {
            print("Schema check failed", error)
            exit(47)
          }
        }
      }
    }
    func snapshot(_ view: NSView, _ name: String, _ folder: String) {
      view.layoutSubtreeIfNeeded()
      view.displayIfNeeded()
      checkDialogActions(view, name)
      if ProcessInfo.processInfo.environment["SQLPIER_ASSERT_ONLY"] == "1" { return }
      guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(5) }
      view.cacheDisplay(in: view.bounds, to: bitmap)
      let url = URL(fileURLWithPath: folder).appendingPathComponent(
        Language.current.locale + "-" + name + ".png")
      do {
        try bitmap.representation(using: .png, properties: [:])!.write(
          to: url, options: .withoutOverwriting)
      } catch {
        print("Snapshot failed", url.lastPathComponent, error.localizedDescription)
        exit(6)
      }
    }
    private func checkAbout(_ menu: NSMenu, _ folder: String) {
      guard let app = menu.items.first?.submenu,
        let item = app.item(withTitle: L("ui.about_sqlpier")),
        let help = menu.items.first(where: { $0.submenu?.title == L("ui.help") })?.submenu
      else { preconditionFailure("Missing application or help menu") }
      for (title, _) in ProjectInfo.links { precondition(help.item(withTitle: title) != nil) }
      let visible = Set(NSApp.windows.filter(\.isVisible))
      app.performActionForItem(at: app.index(of: item))
      guard let panel = NSApp.windows.first(where: { $0.isVisible && !visible.contains($0) }),
        let root = panel.contentView else { preconditionFailure("Missing About panel") }
      defer { panel.orderOut(nil) }
      func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
      let children = views(root)
      let info = Bundle.main.infoDictionary!
      let labels = children.compactMap { ($0 as? NSTextField)?.stringValue }
      precondition(labels.contains(info["NSHumanReadableCopyright"] as! String))
      precondition(labels.contains(L("about.version", ["version": info["CFBundleShortVersionString"] as! String,
        "build": info["CFBundleVersion"] as! String])))
      let credits = children.compactMap { $0 as? NSTextView }.first { $0.string.contains(L("about.license")) }!
      let text = credits.attributedString()
      var links = [URL]()
      text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
        if let url = value as? URL { links.append(url) }
      }
      precondition(links.prefix(3).map(\.absoluteString) == ["https://github.com/Digman/SQLPier",
        "https://github.com/Digman/SQLPier/issues", "https://github.com/Digman/SQLPier/releases"])
      precondition(links.dropFirst(3).map(\.lastPathComponent) == ["LICENSE.txt", "THIRD_PARTY_NOTICES.txt"])
      precondition(links.dropFirst(3).allSatisfy { $0.isFileURL && FileManager.default.isReadableFile(atPath: $0.path) })
      for (name, mode) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        panel.appearance = NSAppearance(named: mode)
        snapshot(root, "about-" + name, folder)
        precondition(credits.bounds.height <= credits.visibleRect.height + 1)
      }
      print("QA: About panel, five links, local notices and copyright OK")
    }

    private func checkCLIInstallation(_ folder: String) {
      func find(_ view: NSView) -> NSButton? {
        if view.identifier?.rawValue == "cliInstall" { return view as? NSButton }
        return view.subviews.lazy.compactMap(find).first
      }
      guard let button = find(settings.root), let window = settings.window, previewFolder == folder,
        let clip = button.enclosingScrollView?.contentView
      else { exit(239) }
      func checkLayout() {
        settings.root.layoutSubtreeIfNeeded()
        let frame = button.convert(button.bounds, to: clip)
        guard !button.isHiddenOrHasHiddenAncestor, button.window === window, clip.bounds.contains(frame),
          button.frame.width >= button.intrinsicContentSize.width, button.isEnabled
        else {
          print("QA: command button \(frame), intrinsic \(button.intrinsicContentSize), clip \(clip.bounds)")
          exit(239)
        }
      }
      let command = CLIShortcut(home: URL(fileURLWithPath: folder), helper: RPC.engine)
      precondition(command.state == .available && button.title == L("cli.install"))
      checkLayout()
      let appearance = window.appearance, size = settings.root.bounds.size
      window.setContentSize(NSSize(width: 840, height: 504))
      window.appearance = NSAppearance(named: .darkAqua)
      checkLayout()
      button.performClick(nil)
      precondition(command.state == .installed && button.title == L("cli.reveal"))
      precondition(button.accessibilityLabel() == button.title)
      checkLayout()
      snapshot(settings.root, "settings-cli-installed", folder)
      try! FileManager.default.removeItem(at: command.link)
      settings.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
      precondition(command.state == .available && button.title == L("cli.install"))
      window.appearance = appearance
      window.setContentSize(size)
      print("QA: command installation in isolated home, visible at minimum size, target and state refresh OK")
    }

    func checkWorkbench(_ w: MainWindow, _ t: QueryPane, _ folder: String) {
      guard let ws = w.active, ws.profile.str("id") == "demo", w.profiles.count == 1 else {
        exit(7)
      }
      guard let menu = NSApp.mainMenu else { exit(10) }
      let paths = menuPaths(menu)
      precondition(paths.count > 100 && paths.contains { $0.contains(L("settings.title")) })
      let file = URL(fileURLWithPath: folder).appendingPathComponent(
        Language.current.locale + "-menus.txt")
      do {
        try paths.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
      } catch { exit(11) }
      print("runtime menu entries", paths.count)
      checkAbout(menu, folder)
      precondition(displayError("已停止，之前已执行 3 条") == L("server.stopped", ["i": "3"]))
      precondition(displayError("缺少 id") == L("server.missing", ["k": "id"]))
      precondition(displayError("连接失败: 1045") == L("ui.connection_failed") + ": 1045")
      precondition(displayError("Session changed. Open a new query tab.") == L("server.session"))
      let sample = autoreleasepool { checkWorkbenchForms(w, ws, t, folder) }
      autoreleasepool { checkWorkbenchDialogs(w, ws, folder) }
      autoreleasepool { checkWorkbenchResults(w, ws, t, sample, folder) }
      autoreleasepool { checkWorkbenchSettings(folder) }
      guard let server = ws.server, let db = ws.selectedDB else { exit(9) }
      if !ws.directObjectGroups {
        ws.tree.expandItem(server)
        ws.tree.expandItem(db)
      }
      guard
        let group = db.children.first(where: {
          $0.children.contains(where: { $0.title == "orders" })
        }),
        let orders = group.children.first(where: { $0.title == "orders" })
      else { exit(9) }
      ws.tree.expandItem(group)
      let index = ws.tree.row(forItem: orders)
      precondition(index >= 0)
      ws.tree.selectRowIndexes([index], byExtendingSelection: false)
      precondition(ws.shape?.table == "orders")
      t.showSection("classic.table_data")
      self.checkDetails(w, t, folder, 0)
    }

    private func checkWorkbenchForms(_ w: MainWindow, _ ws: Workspace, _ t: QueryPane, _ folder: String) -> String {
      let types = [
        "BIGINT", "VARCHAR(64)", "VARCHAR(64)", "DECIMAL(10,2)", "DATETIME", "TEXT", "VARCHAR(32)",
        "VARCHAR(128)", "INT",
      ]
      let fields = zip(
        ["id", "customer", "region", "amount", "created_at", "notes", "status", "email", "units"],
        types
      ).map { IndexColumn(name: $0.0, type: $0.1) }
      let ix = IndexDesigner(
        shape: TableShape(database: "shop", table: "orders", lite: false, view: false),
        fields: fields, existing: [], primary: true)
      ix.name.stringValue = "idx_region_summary"
      ix.model.columns = [fields[2], fields[4], fields[6], fields[1]]
      ix.model.columns[0].prefix = "12"
      ix.model.columns[1].order = "DESC"
      ix.reload(1)
      precondition(ix.preview.string.contains("`region`(12), `created_at` DESC"))
      self.snapshot(ix.root, "index-mysql", folder)
      checkIndexFocus(ix)
      ix.kind.selectItem(at: 3)
      ix.changeKind()
      precondition(
        ix.model.columns[0].prefix == "12" && ix.model.columns[1].order == "DESC"
          && !ix.apply.isEnabled)
      ix.kind.selectItem(at: 0)
      ix.changeKind()
      precondition(ix.preview.string.contains("`region`(12), `created_at` DESC"))
      let designer = TableDesigner(database: "shop", lite: false)
      // 读取 layoutManager 本身会触发兼容模式，必须在首次定位字段前检查。
      precondition(designer.preview.textLayoutManager == nil && designer.preview.textStorage != nil)
      designer.tableName.stringValue = "products"
      designer.fields[1] = ColumnDraft(name: "title", type: "VARCHAR(150)", required: true)
      designer.fields.append(contentsOf: [
        ColumnDraft(name: "sku", type: "VARCHAR(64)", required: true, unique: true),
        ColumnDraft(name: "price", type: "DECIMAL(12,2)", required: true, value: "0.00"),
        ColumnDraft(name: "stock", type: "INT", value: "0"),
        ColumnDraft(name: "created_at", type: "DATETIME"), ColumnDraft(name: "notes", type: "TEXT"),
      ])
      designer.reload(3)
      designer.panel.orderFront(nil)
      for column in [1, 2, designer.grid.column(withIdentifier: .init("structure.default")),
                     designer.grid.column(withIdentifier: .init("structure.comment"))] {
        let input = checkInlineControl(designer.grid, 3, column)
        if column == 2 { precondition((input as? NSComboBox)?.isButtonBordered == false) }
        checkDesignerFocus(input)
      }
      checkTableOptions(designer, folder)
      checkOptionRecovery(w)
      designer.duplicateField()
      precondition(designer.fields[4].name == "price_copy")
      designer.move(-1)
      precondition(designer.fields[3].name == "price_copy")
      designer.removeField()
      precondition(designer.fields[3].name == "price")
      let wide = (1...512).map { "field_\($0)" }
      designer.select(designer.fields.count - 1)
      designer.pasteNames(wide.joined(separator: "\n"))
      precondition(designer.fields.count == 519 && designer.preview.string.contains("`field_512`"))
      guard
        let lastCell = designer.grid.view(atColumn: 1, row: 518, makeIfNecessary: true)
          as? InlineFieldCell,
        let last = lastCell.textField
      else { exit(70) }
      last.stringValue = "price"
      designer.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: last))
      precondition(!designer.apply.isEnabled)
      last.stringValue = "field_final"
      designer.controlTextDidChange(.init(name: NSControl.textDidChangeNotification, object: last))
      precondition(!designer.apply.isEnabled && designer.preview.string.isEmpty && designer.prepared == nil)
      designer.controlTextDidEndEditing(.init(name: NSControl.textDidEndEditingNotification, object: last))
      precondition(designer.apply.isEnabled && designer.preview.string.contains("`field_final`"))
      designer.panel.orderOut(nil)
      checkDefaultValueAppearance(ws, folder)
      let wideQuery = QueryComposer(
        TableShape(database: "main", table: "wide", lite: true, view: false), fields: wide)
      wideQuery.search.stringValue = "field_512"
      wideQuery.filterColumns()
      wideQuery.allShown.performClick(nil)
      wideQuery.search.stringValue = ""
      wideQuery.filterColumns()
      let deepIndex = IndexDesigner(
        shape: wideQuery.shape, fields: wide.map { IndexColumn(name: $0, type: "TEXT") },
        existing: ["idx_wide_field_512"], primary: false)
      deepIndex.search.stringValue = "field_512"
      deepIndex.reload()
      precondition(deepIndex.remaining.count == 1)
      deepIndex.left.selectRowIndexes([0], byExtendingSelection: false)
      deepIndex.includeRows()
      precondition(
        deepIndex.preview.string.contains("`idx_wide_field_512_2`")
          && deepIndex.preview.string.contains("(`field_512`)"))
      deepIndex.search.stringValue = ""
      deepIndex.reload()
      deepIndex.left.selectRowIndexes(IndexSet(integersIn: 0..<129), byExtendingSelection: false)
      deepIndex.includeRows()
      precondition(
        deepIndex.model.columns.count == 130 && deepIndex.preview.string.contains("`field_129`"))
      print(
        "QA: index search across 512 columns, automatic name collision, 130-column SQL preview OK")
      precondition((try? wideQuery.sql())?.contains("SELECT `field_512`") == true)
      print(
        "QA: 519 fields, duplicate, reorder, remove, correct duplicate at last row and 512-column query OK"
      )
      let query = QueryComposer(
        TableShape(database: "main", table: "orders", lite: true, view: false), fields: t.cols)
      query.columns[0].state = .on
      query.columns[1].state = .on
      query.conditions[0].0.selectItem(at: 3)
      query.conditions[0].2.stringValue = "Seattle"
      guard let sample = try? query.sql(), sample.contains("`region` = 'Seattle'") else { exit(31) }
      query.addConditionButton.performClick(nil)
      query.addConditionButton.performClick(nil)
      query.conditions[3].0.selectItem(at: 2)
      query.conditions[3].1.selectItem(at: 7)
      query.changeOperator(query.conditions[3].1)
      precondition(
        !query.conditions[3].2.isEnabled && (try? query.sql())?.contains(" IS NULL") == true)
      query.removeButtons[1].performClick(nil)
      precondition(query.conditions.count == 3)
      query.updateCount()
      let builder = FormDialog(
        L("menu.builder"), L("design.choices"), confirm: L("design.sql"), content: query.form)
      snapshot(builder.root, "builder", folder)
      let column = ColumnDesigner(shape: ix.model.shape, columns: fields.map(\.name))
      let container = NSPanel(
        contentRect: column.root.frame, styleMask: [.titled], backing: .buffered, defer: false)
      container.contentView = column.root
      column.install(sampleCatalog())
      column.name.stringValue = "customer_email"
      column.required.state = .on
      column.defaults.selectItem(at: 1)
      column.value.stringValue = "unknown"
      column.position.selectItem(at: 3)
      column.comment.stringValue = "Billing contact"
      column.refresh()
      precondition(
        column.preview.string.contains(
          "DEFAULT 'unknown' COMMENT 'Billing contact' AFTER `customer`"))
      for (title, style) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        container.appearance = NSAppearance(named: style)
        snapshot(column.root, "form-" + title, folder)
      }
      column.comment.stringValue = "a\\b"
      column.refresh()
      precondition(column.apply.isEnabled && column.preview.string.contains("COMMENT 'a\\\\b'"))
      column.comment.stringValue = "a\0b"
      column.refresh()
      precondition(!column.apply.isEnabled)
      let alter = ColumnDesigner(
        shape: ix.model.shape, columns: fields.map(\.name), existing: "customer",
        initial: "VARCHAR(64) NOT NULL COMMENT 'old'")
      precondition(
        alter.preview.string.contains("MODIFY COLUMN `customer` VARCHAR(64) NOT NULL COMMENT 'old'")
      )
      alter.install(sampleCatalog())
      precondition(!alter.full && alter.required.state == .on && !alter.apply.isEnabled)
      alter.type.selectItem(withObjectValue: "VARCHAR(191)")
      precondition(alter.apply.isEnabled && alter.preview.string.contains("`customer` VARCHAR(191)"))
      alter.type.selectItem(withObjectValue: "VARCHAR(64)")
      precondition(!alter.apply.isEnabled && !alter.preview.string.contains("VARCHAR(191)"))
      alter.encoding.charset.selectItem(withTitle: "utf8mb4")
      alter.encoding.selectCharset()
      alter.encoding.collation.selectItem(withTitle: "utf8mb4_bin")
      alter.encoding.selectCollation()
      precondition(
        alter.preview.string.contains(
          "CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL COMMENT 'old'"))
      for partial in ["", "V", "VARCHAR", "VARCHAR(9", "VARCHAR(96)"] {
        alter.type.stringValue = partial
        alter.refresh()
      }
      alter.encoding.selectCharset()
      precondition(alter.encoding.value.collation == "utf8mb4_bin")
      alter.position.selectItem(at: 1)
      alter.refresh()
      precondition(
        alter.preview.string.contains("VARCHAR(96) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin"))
      alter.style.selectedSegment = 1
      alter.switchStyle()
      precondition(
        alter.raw.string.contains("COLLATE utf8mb4_bin")
          && alter.preview.string.hasSuffix(" FIRST;"))
      alter.style.selectedSegment = 0
      alter.switchStyle()
      precondition(
        alter.encoding.value.collation == "utf8mb4_bin" && alter.comment.stringValue == "old")
      let short = ColumnDesigner(
        shape: ix.model.shape, columns: ["customer"], existing: "customer",
        initial: "varchar(64) COLLATE utf8mb4_bin DEFAULT NULL")
      short.install(sampleCatalog())
      precondition(!short.apply.isEnabled && !short.preview.string.contains("CHARACTER SET"))
      let integer = ColumnDesigner(
        shape: ix.model.shape, columns: ["id"], existing: "id",
        initial: "int NOT NULL AUTO_INCREMENT")
      integer.type.stringValue = "VARCHAR(64)"
      integer.refresh()
      precondition(!integer.apply.isEnabled)
      return sample
    }

    private func checkWorkbenchDialogs(_ w: MainWindow, _ ws: Workspace, _ folder: String) {
      let first = QueryPane(ws, L("ui.query") + "1", sql: "")
      let second = QueryPane(ws, L("ui.query") + "2", sql: "")
      first.history = ["SELECT * FROM orders"]
      first.closeRisk.willSend(confirmed: false)
      precondition(SessionCloseReview(tabs: [first], subset: true, connection: nil) == nil)
      first.closeRisk.willSend(confirmed: true)
      let onlyRisk = SessionCloseReview(tabs: [first], subset: true, connection: nil)!.dialog()
      onlyRisk.panel.appearance = .init(named: .aqua)
      precondition(onlyRisk.primary.hasDestructiveAction)
      snapshot(onlyRisk.root, "confirm-transaction", folder)
      first.changed = true
      let compact = SessionCloseReview(tabs: [first], subset: true, connection: nil)!.dialog()
      compact.panel.appearance = .init(named: .aqua)
      precondition(
        compact.cancel.keyEquivalent == "\r" && compact.primary.keyEquivalent.isEmpty
          && compact.primary.hasDestructiveAction && compact.root.bounds.height < 175)
      snapshot(compact.root, "confirm", folder)
      second.changed = true
      let many = SessionCloseReview(
        tabs: [first, second], subset: false, connection: "SQLPier Lab")!.dialog()
      many.panel.appearance = .init(named: .darkAqua)
      precondition(many.primary.hasDestructiveAction && many.panel.title.contains("SQLPier Lab"))
      snapshot(many.root, "confirm-dark", folder)
      let dirty = SessionCloseReview(tabs: [second], subset: true, connection: nil)!
      precondition(dirty.message == L("close.drafts"))
      let disconnect = SessionCloseReview(
        tabs: [second], subset: false, connection: "orders.sqlite3")!.dialog()
      disconnect.panel.appearance = .init(named: .aqua)
      checkNoticeType(disconnect)
      snapshot(disconnect.root, "disconnect", folder)
      disconnect.panel.appearance = .init(named: .darkAqua)
      snapshot(disconnect.root, "disconnect-dark", folder)
      checkNoticeType(many)
      for path in 0...2 {
        let probe = CompactAlert(
          L("ui.close_sessions"), L("close.transaction"), confirm: L("ui.close"), destructive: true)
        probe.panel.alphaValue = 0
        RunLoop.main.perform(inModes: [.modalPanel]) {
          guard NSApp.modalWindow === probe.panel else { exit(87) }
          switch path {
          case 0: probe.cancel.performClick(nil)
          case 1: probe.panel.cancelOperation(nil)
          default: probe.primary.performClick(nil)
          }
        }
        precondition(probe.run() == (path == 2))
      }
      print("QA: compact dialog cancel, Escape action, confirmation and default Return binding OK")
      let long = CompactAlert(
        "SQLPier", String(repeating: "Long description wrapped across lines. ", count: 150),
        confirm: nil)
      precondition(long.root.subviews.contains { $0 is NSScrollView })
      guide.select(0)
      snapshot(guide.root, "guide", folder)
      let list = Connections(w.profiles)
      list.panel.orderFront(nil)
      snapshot(list.root, "connections", folder)
      list.search.stringValue = "no-match-773"
      list.refresh()
      precondition(list.shown.isEmpty && !list.open.isEnabled)
      list.search.stringValue = "SQLite"
      list.refresh()
      precondition(list.shown.count == 1)
      list.panel.orderOut(nil)
      checkFavorites(folder)
    }

    private func checkWorkbenchResults(
      _ w: MainWindow, _ ws: Workspace, _ t: QueryPane, _ sample: String, _ folder: String
    ) {
      precondition(t.rows.count == 100 && t.grid.numberOfColumns == 6 && ws.tree.numberOfRows > 5)
      t.grid.selectRowIndexes([0], byExtendingSelection: false)
      t.tableView(t.grid, didClick: t.grid.tableColumns[0])
      precondition(t.grid.numberOfSelectedRows == 0 && t.display.count == 100)
      t.filter.stringValue = "Seattle"
      t.applyFilter()
      precondition(!t.display.isEmpty && t.display.count < 100)
      t.filter.stringValue = ""
      t.applyFilter()
      t.changeView(true)
      precondition(t.detail.string.contains("customer"))
      t.changeView(false)
      for key in ["ui.messages", "ui.history"] {
        t.showSection(key)
        precondition(!t.detailBox.isHidden && !t.detail.string.isEmpty)
      }
      checkMessageLog(t, folder)
      t.showSection("ui.history")
      let historyActions = Set(t.textOutputMenu().items.compactMap { $0.identifier?.rawValue })
      precondition(
        Set(["output.saveHistory", "output.copyAll", "output.clearHistory", "ui.find"]).isSubset(
          of: historyActions))
      t.showSection("ui.messages")
      precondition(
        t.textOutputMenu().items.contains { $0.identifier?.rawValue == "output.errorsOnly" })
      precondition(!t.textOutputMenu().items.contains { $0.identifier?.rawValue == "ctx.copySQL" })
      precondition(
        !t.outputMenu("ui.messages").items.contains { $0.identifier?.rawValue == "ctx.copySQL" })
      t.showSection("classic.profiler")
      precondition(
        t.profilerPane?.isHidden == false && t.detailBox.isHidden && t.queryReport.sql == t.lastSQL)
      t.profilerPane?.checkSectionTypography()
      t.profilerPane?.checkNoteLayout { self.snapshot(t.bottom, "profile-diagnostics", folder) }
      for enabled in [false, true] {
        let menu = t.reportMenu()
        let item = menu.items.first { $0.identifier?.rawValue == "menu.autoProfile" } as! CommandItem
        precondition(item.title == L("menu.autoProfile") && item.state == (enabled ? .on : .off))
        item.invoke()
        precondition(t.profileQueries != enabled && !t.askedForAnalysis)
      }
      precondition(!t.profileQueries)
      t.showResult(0)
      let before = ws.side.frame.width
      ws.split.setPosition(263, ofDividerAt: 0)
      ws.split.adjustSubviews()
      precondition(abs(ws.side.frame.width - before) > 1)
      ws.side.isHidden = true
      ws.split.adjustSubviews()
      ws.side.isHidden = false
      ws.split.adjustSubviews()
      checkSessionGuards(w, ws, t)
      let oldCopy = Progress(totalUnitCount: 2)
      t.selectionRead = (oldCopy, t.summary.stringValue)
      ws.newTab(sql: sample, draft: true)
      precondition(oldCopy.isCancelled && t.selectionRead == nil)
      precondition(
        ws.current !== t && ws.current?.changed == true
          && ws.current?.tabButton?.symbol == "circle.fill")
      respondToAlert(false)
      ws.closeCurrent()
      precondition(ws.current?.changed == true)
      ws.current?.changed = false
      if let q = ws.current {
        q.running = true
        q.job = "fixture"
        q.pageLoading = true
        q.sendCancellation = { _, reply in reply(.failure(PierError("offline"))) }
        q.stop()
        q.pageLoading = false
        q.showPage(["done": false, "columns": ["n"], "rows": [["1"]]])
        precondition(!q.canStop && q.summary.stringValue.contains("offline"))
        q.pageFailure(PierError("transport error"))
        precondition(q.running && q.statusUnknown && !q.checkStatus.isHidden && !q.canUseGrid)
        precondition(q.stopNotice == L("query.stopUnknown") && q.tabButton?.indicator == nil)
        q.pageFailure(PierError("结果已过期，请重新执行"))
        precondition(!q.stoppingQuery)
        precondition(!q.running && !q.statusUnknown && q.checkStatus.isHidden)
        q.lastSQL = "SELECT 42"
        q.showPage([
          "done": true, "sessionLost": true, "truncated": true,
          "rows": [["42"]], "columns": ["n"], "sets": 1, "count": 1, "pages": 2,
        ])
        precondition(q.sessionLost && !q.canToggleProfiling && q.completedReport)
        precondition(
          q.message.contains(L("perf.partial")) && q.message.contains(L("perf.lostAfter")))
        q.pageFailure(PierError("transport error"))
        precondition(q.canReadStatus && q.checkStatus.isEnabled && q.completedReport)
        precondition(q.queryReport.sql == "SELECT 42" && q.queryReport.truncated)
        precondition(!q.statusUnknown && !q.missingReceipt)
        precondition(SessionCloseReview(tabs: [q], subset: true, connection: nil) == nil)
      }
      ws.closeCurrent()
      precondition(ws.current === t)
      let start = Date()
      for row in stride(from: 0, to: t.rows.count, by: 3) {
        t.grid.scrollRowToVisible(row)
        t.grid.displayIfNeeded()
      }
      print("scroll programmatic ms", Int(Date().timeIntervalSince(start) * 1000))
      t.grid.scrollRowToVisible(0)
      w.open(ws.profile)
      guard let other = w.active, other !== ws else { exit(8) }
      precondition(other.info.stringValue.isEmpty)
      let tabs = w.strip.documentView!.subviews.compactMap { $0 as? Button }
      precondition(tabs.first?.toolTip?.contains(ws.connectionDetail) == true)
      w.showPair(other, ws)
      for side in [other, ws] {
        side.layoutPanels()
        precondition(!side.info.isHidden && side.info.stringValue == side.profile.str("name"))
        precondition(!side.strip.frame.intersects(side.info.frame))
      }
      guard
        let copy = ws.tabMenu(t).items.first(where: { $0.identifier?.rawValue == "ctx.duplicate" })
          as? CommandItem
      else { exit(45) }
      copy.invoke()
      precondition(
        w.active === ws && w.tab !== t && w.tab?.changed == true
          && w.tab?.editor.string == t.editor.string)
      w.tab?.changed = false
      ws.closeCurrent()
      precondition(w.active === ws && w.tab === t)
      checkNavigation(w, ws, t, other)
      print("QA: split right-click focus, draft close cancellation OK")
    }

    private func checkWorkbenchSettings(_ folder: String) {
      settings.present(0)
      for i in 0..<3 {
        settings.display(i)
        snapshot(settings.root, "settings-\(i)", folder)
        if i == 0 { checkCLIInstallation(folder) }
      }
      func zonePicker(_ view: NSView) -> NSPopUpButton? {
        if view.identifier?.rawValue == "timestampZone" { return view as? NSPopUpButton }
        return view.subviews.lazy.compactMap(zonePicker).first
      }
      guard let zones = zonePicker(settings.root) else {
        preconditionFailure("Missing timestamp time zone picker")
      }
      let identifiers = zones.itemArray.compactMap { $0.representedObject as? String }
      precondition(identifiers.prefix(2).elementsEqual(["system", "UTC"]))
      precondition(identifiers.contains("Asia/Hong_Kong") && identifiers.contains("America/New_York"))
      precondition(zones.frame.width >= 180 && zones.superview!.bounds.contains(zones.frame))
      guard let ip = zones.superview?.subviews.first(where: { $0.identifier?.rawValue == "ip.region" }) as? NSSwitch else {
        preconditionFailure("Missing offline IP switch")
      }
      precondition(ip.state == .off && ip.superview!.bounds.contains(ip.frame) && ip.frame.minY > zones.frame.maxY)
      guard let manage = zones.superview?.subviews.first(where: { $0.identifier?.rawValue == "ip.manage" }) as? NSButton
      else { preconditionFailure("Missing offline IP management") }
      precondition(manage.frame.minY > ip.frame.maxY && manage.superview!.bounds.contains(manage.frame))
      let confirm = CompactAlert(L("ip.confirm"), L("ip.source"), confirm: L("ip.install"))
      snapshot(confirm.root, "ip-download-confirm", folder)
      MainActor.assumeIsolated {
        let fixture = ProcessInfo.processInfo.environment["SQLPIER_TEST_IP_FILE"].map { URL(fileURLWithPath: $0) }
        let target = try! IPRegionTarget(fixture ?? IPRegionFile.location)
        let manager = IPRegionManager(destination: target.destination)
        let details = IPRegionStore.Details(version: .original, modified: Date(timeIntervalSince1970: 1_798_000_000))
        manager.show(details, message: L("ip.installed"))
        manager.checked(.original, target: target)
        precondition(manager.action.title == L("ip.check"))
        manager.panel.appearance = NSAppearance(named: .aqua)
        self.snapshot(manager.panel.contentView!, "ip-manager-current", folder)
        let other = IPRegionFile(version: 6, size: 38_000_000, blob: String(repeating: "b", count: 40), sha256: "")
        manager.checked(IPRegionVersion(ipv4: .ipv4, ipv6: other), target: target)
        precondition(manager.action.title == L("ip.update"))
        manager.panel.appearance = NSAppearance(named: .darkAqua)
        self.snapshot(manager.panel.contentView!, "ip-manager-update", folder)
        manager.show(nil, message: L("ip.missing"))
        manager.checked(.original, target: target)
        precondition(manager.action.title == L("ip.download"))
        let download = IPDownloadSheet()
        download.download.progress.completedUnitCount = Int64(IPRegionFile.byteCount / 2)
        download.update()
        snapshot(download.panel.contentView!, "ip-download-progress", folder)
        download.stop()
        precondition(download.download.progress.isCancelled)
      }
      checkFonts(folder)
      settings.display(4)
      let keys = Shortcuts.shared
      let id = "ui.run_selection_or_current"
      precondition(keys.conflict(id, Chord("c", .command)) != nil)
      precondition(keys.conflict(id, .function(5)) != nil)
      let keyboard = settings.keyboard
      precondition(
        keys.primary(id) == "⌘R" && keys.primary("ui.run_all_2") == "⇧⌘R"
          && keys.primary("ui.refresh") == "⌥⌘R")
      precondition(
        keys.owner(of: Chord("\r", .command)) == id && keys.owner(of: .function(9)) == id)
      precondition(keys.owner(of: Chord("r", [.command, .shift])) == "ui.run_all_2")
      precondition(keys.owner(of: Chord("h", [.command, .control])) == "export.HTML")
      precondition(keys.owner(of: Chord("x", [.command, .control])) == "export.XML")
      precondition(keys.owner(of: Chord("s", [.command, .shift, .option])) == "schema.export")
      precondition(keys.other("VIEW.object.rename") == ["F2"])
      precondition(keys.other("FUNCTION.object.alter") == ["F6"])
      precondition(keys.other("FUNCTION.object.rename").isEmpty)
      precondition(keys.search("Command+Shift+R", filter: 0).contains("ui.run_all_2"))
      precondition(keyboard.rows.count >= 80 && keyboard.current == id)
      keyboard.search.stringValue = "Command+R"
      keyboard.filterChanged()
      precondition(keyboard.rows.contains(id))
      checkShortcutRows(keyboard)
      keyboard.search.stringValue = ""
      keyboard.filterChanged()
      let record = keyboard.root.subviews.compactMap { $0 as? NSButton }.first { $0.title == L("keys.record") }
      precondition(record?.toolTip?.hasSuffix("↩") == true && keyboard.search.toolTip?.hasSuffix("⌘F") == true)
      keyboard.begin()
      precondition(record?.toolTip?.hasSuffix("⎋") == true && keyboard.search.toolTip == keyboard.search.placeholderString)
      keyboard.save(.function(15, .option))
      precondition(record?.toolTip?.hasSuffix("↩") == true)
      precondition(keys.label(id) == "⌥F15" && !keys.aliases.contains { $0.hasPrefix("F9 ") })
      precondition(keys.owner(of: Chord("\r", .command)) == nil)
      keyboard.filter.selectItem(at: 3)
      keyboard.filterChanged()
      precondition(keyboard.rows == [id])
      keyboard.clearOne()
      precondition(keys.label(id) == L("keys.none"))
      keyboard.resetOne()
      keyboard.filter.selectItem(at: 0)
      keyboard.filterChanged()
      precondition(keys.label(id).contains("⌘↩") && keys.label(id).contains("F9"))
      keyboard.reload(select: "ui.run_all_2")
      snapshot(settings.root, "settings-keys", folder)
      checkShortcutRows(keyboard)
      keyboard.reload(select: id)
      settings.window?.appearance = NSAppearance(named: .darkAqua)
      settings.window?.setContentSize(NSSize(width: 840, height: 504))
      keyboard.begin()
      snapshot(settings.root, "keys-dark", folder)
      checkShortcutRows(keyboard)
      keyboard.cancel()
      settings.window?.setContentSize(NSSize(width: 886, height: 544))
      settings.window?.appearance = NSAppearance(named: .aqua)
      print(
        "QA: searched", keys.ids.count,
        "commands, Mac defaults, compatibility keys, clear, reset and conflicts OK")
      settings.display(3)
    }

    func checkFavorites(_ folder: String) {
      let profiles: [Object] = ["Development", "Analytics", "Archive"].enumerated().map { i, name in
        [
          "name": name, "host": "db.example.test", "id": "local-\(i)", "port": 3306,
          "user": "db_user", "mode": "Auto", "environment": "Development", "mcp": true,
          "tls": true, "remember": true,
        ] as Object
      }
      let list = Connections(profiles)
      let group = list.library.create("Engineering", under: "")!
      let sub = list.library.create("Backend", under: group)!
      let more = list.library.create("Analytics", under: "")!
      list.refresh(group)
      precondition(list.currentNode?.group == true && list.editor == nil)
      precondition(list.moveNode("local-0", to: sub))
      precondition(list.moveNode("local-1", to: more))
      precondition(!list.moveNode(group, to: sub))
      list.search.stringValue = "Backend"
      list.refresh()
      precondition(list.shown.count == 1 && list.selected?.str("id") == "local-0")
      list.search.stringValue = ""
      list.refresh("local-0")
      list.panel.orderFront(nil)
      list.root.layoutSubtreeIfNeeded()
      snapshot(list.root, "folders", folder)
      list.copyButton.performClick(nil)
      guard let copy = list.editor, copy.original == nil, copy.isCopy,
        copy.password.stringValue.isEmpty, copy.remember.state == .off, copy.keep.state == .off,
        copy.tls.state == .on, list.pendingFolder == sub
      else { exit(62) }
      copy.name.stringValue = "Local Copy"
      respondToAlert(false)
      precondition(!list.moveNode("local-0", to: more) && copy.name.stringValue == "Local Copy")
      list.panel.orderOut(nil)
      print("QA: nested folders, move, search, draft protection and credential-free copy OK")
    }
    func checkDetails(_ w: MainWindow, _ t: QueryPane, _ folder: String, _ attempt: Int) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        if attempt > 40 {
          print(
            "QA: detail wait timed out", self.settings.ready, w.peer?.current?.running as Any,
            t.mode, t.preview.boxView.isHidden, t.workspace?.shape?.table == "orders")
          exit(9)
        }
        guard self.settings.ready, w.peer?.current?.running == false, t.previewActive,
          !t.previewLoading, !t.gridEditing.waitingFields
        else {
          self.checkDetails(w, t, folder, attempt + 1)
          return
        }
        precondition(self.settings.records.count == 1 && !self.settings.records[0].flag("mcp"))
        precondition(t.preview.rows.count == 100 && t.previewActive)
        precondition(t.workspace?.tableNode.flatMap { t.workspace?.counts.measurement($0)?.count } == .minimum(101))
        precondition(t.tableBar.total.title == "—")
        precondition(t.tableBar.total.toolTip?.contains(TableCount.minimum(101).title) == true)
        let headers = ["classic.table_data", "classic.info"].map { t.outputMenu($0) }
        let previewMenu = t.previewMenu(row: 0, column: 2)
        let previewCommands = Set(previewMenu.items.compactMap { $0.identifier?.rawValue })
        precondition(Set(["grid.copyCell", "grid.copyRow", "ui.find", "ui.inspect_field", "ui.edit_cell"])
          .isSubset(of: previewCommands))
        let rows = previewMenu.items.first { $0.identifier?.rawValue == "ui.row_actions" }!.submenu!
        precondition(Set(["ui.insert_row", "ui.duplicate_row", "ui.delete_selected_rows"])
          .isSubset(of: Set(rows.items.compactMap { $0.identifier?.rawValue })) && GridSource(t)?.keys == [0])
        let tableOnly = Set(["ctx.count", "structure.copy", "structure.open", "menu.stickyTab", "grid.refreshPreview"])
        precondition(previewCommands.isDisjoint(with: tableOnly))
        precondition(previewCommands.isSuperset(of: ["grid.copyRowsHeader", "grid.copyMarkdown", "grid.moreCopy"]))
        precondition(previewCommands.count == previewMenu.items.compactMap { $0.identifier }.count)
        precondition(t.previewMenu(row: -1, column: -1).items.contains { $0.identifier?.rawValue == "grid.refreshPreview" })
        precondition(tableOnly.isSubset(of: Set(headers[0].items.compactMap { $0.identifier?.rawValue })))
        let privateBoard = NSPasteboard.withUniqueName()
        defer { privateBoard.releaseGlobally() }
        t.preview.table.selectRowIndexes([0, 2], byExtendingSelection: false)
        _ = t.previewMenu(row: 2, column: 0)
        t.preview.copy(.rows(true), column: 0, to: privateBoard)
        guard let pasted = privateBoard.string(forType: .string),
          let data = try? SQL.csv(pasted, delimiter: 9)
        else { exit(9) }
        precondition(
          data.count == 3 && data.allSatisfy { $0.count == t.preview.table.numberOfColumns })
        t.previewFind.search.stringValue = "Seattle"
        t.previewFind.update()
        precondition(t.preview.table.selectedRow >= 0)
        let position = t.preview.table.selectedRow
        t.previewFind.step(1)
        precondition(t.preview.table.selectedRow != position)
        t.previewFind.search.stringValue = ""
        let extra = (headers + [previewMenu]).flatMap { self.menuPaths($0) }
        self.checkMCPAccess(folder) {
          self.settings.window?.orderOut(nil)
          self.snapshot(w.root, "split", folder)
          t.showResult(0)
          self.compareResultPages(w, folder) {
            if let ws = w.active { w.activate(ws) }
            print("QA: profiles, filter, sort, views, tabs, split, scroll, MCP defaults OK")
            w.window?.appearance = NSAppearance(named: .aqua)
            guard let ws = w.active,
              let orders = ws.nodes.flatMap(\.children).first(where: { $0.title == "orders" })
            else { exit(21) }
            ws.tree.selectRowIndexes([ws.tree.row(forItem: orders)], byExtendingSelection: false)
            let objectMenu = ws.objectMenu(orders)
            precondition(objectMenu.items.contains { $0.title == L("structure.copy") })
            t.grid.selectRowIndexes([0], byExtendingSelection: false)
            let commands = t.rowMenu(0, 0).items.compactMap { $0.identifier?.rawValue }
            precondition(
              Set(["grid.copyCell", "grid.copyRow", "grid.moreCopy", "grid.filter", "grid.sort"])
                .isSubset(of: Set(commands)))
            precondition(commands.count == Set(commands).count)
            precondition(
              !commands.contains("ctx.copyValue") && !commands.contains("ui.copy_selection"))
            let objectKeys = objectMenu.items.compactMap { $0.identifier?.rawValue }
            precondition(objectKeys.count == Set(objectKeys).count)
            precondition(Set(["menu.refresh", "ui.indexes", "menu.renameTable"]).isSubset(of: objectKeys))
            precondition(!objectKeys.contains("menu.columns") && !objectKeys.contains("menu.collapse"))
            let manage = objectMenu.items.first { $0.identifier?.rawValue == "ctx.manageTable" }!.submenu!
            precondition(!manage.items.contains { $0.identifier?.rawValue == "menu.check" })
            let tabs = ws.tabMenu(t).items.compactMap { $0.identifier?.rawValue }
            precondition(tabs.count == Set(tabs).count && tabs.contains("ui.close_tab") && tabs.contains("ctx.duplicate"))
            let connections = w.connectionMenu(ws).items.compactMap { $0.identifier?.rawValue }
            precondition(connections.contains("ui.disconnect") && connections.contains("menu.closeAll") == (w.workspaces.count > 1))
            let editorKeys = t.editorMenu(NSMenu()).items.compactMap { $0.identifier?.rawValue }
            precondition(editorKeys.count == Set(editorKeys).count)
            precondition(editorKeys.contains("ui.format") && !editorKeys.contains("ui.stop"))
            let contexts = [
              objectMenu, t.rowMenu(0, 0), ws.tabMenu(t), w.connectionMenu(ws), t.editorMenu(NSMenu()),
            ]
            self.checkContextDispatch(contexts, owner: w, workspace: ws)
            let fixture = Workspace(ws.profile, owner: w, restore: true)
            fixture.database = ws.database
            fixture.workPages = (1...3).map { WorkPage(QueryPane(fixture, "Tab \($0)", sql: "")) }
            let middle = fixture.pageMenu(fixture.workPages[1])
            precondition(middle.items.contains { $0.identifier?.rawValue == "work.detach" })
            precondition(middle.items.contains { $0.identifier?.rawValue == "ctx.closeGroup" })
            precondition(!fixture.pageMenu(fixture.workPages[0]).items.contains { $0.identifier?.rawValue == "ctx.closeGroup" })
            let mysql = Workspace(["id": UUID().uuidString, "name": "Studio", "database": "sales",
              "mode": "Manual", "host": "localhost", "port": 3306], owner: w, restore: true)
            let copyMenus = [w.connectionMenu(mysql), mysql.objectMenu(Node("sales", "database")),
              mysql.objectMenu(Node("orders", "table"))]
            let report = (contexts + copyMenus).flatMap { self.menuPaths($0) } + extra + self.menuPaths(middle)
            try! report.joined(separator: "\n").write(
              to: URL(fileURLWithPath: folder).appendingPathComponent(
                Language.current.locale + "-contexts.txt"), atomically: true, encoding: .utf8)
            self.checkFields(w, folder, original: t)
          }
        }
      }
    }
    func checkStructure(_ w: MainWindow, _ folder: String, _ page: Int, _ attempt: Int) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
        guard let panel = w.active?.inspector else { exit(22) }
        if attempt > 30 {
          print("structure failed", page, panel.status.stringValue)
          exit(23)
        }
        guard panel.ready, !panel.ddl.isEmpty else {
          self.checkStructure(w, folder, page, attempt + 1)
          return
        }
        if page == 0 {
          precondition(panel.grid.rows.count == 6 && panel.columns.first == "id")
          let fields = panel.metadataMenu(row: 2, column: panel.grid.table.column(withIdentifier: .init("0")))
          precondition(panel.grid.table.selectedRow == 2 && panel.selectionName == panel.columns[2])
          precondition(
            fields?.items.contains { $0.identifier?.rawValue == "grid.copyRowsHeader" } == true)
          precondition(fields?.items.contains { $0.identifier?.rawValue == "structure.rename" } == true)
          precondition(fields?.items.contains { $0.identifier?.rawValue == "inline.edit" } == false)
          precondition(
            fields?.items.contains { $0.identifier?.rawValue == "structure.moveTo" } == false)
          panel.renameField()
          guard let active = panel.activeCell, let input = active.textField, input.isEditable,
            let editor = input.currentEditor(), editor.string == panel.columns[2],
            editor.selectedRange == NSRange(location: 0, length: editor.string.utf16.count)
          else {
            print("Inline rename did not keep the column name selected")
            exit(71)
          }
          precondition(active.editing && input.focusRingType == .none && !input.drawsBackground)
          precondition(panel.grid.table.rowView(atRow: 2, makeIfNecessary: true) is CellRow)
          input.stringValue = "region_next"
          active.finish(cancel: false)
          precondition(
            panel.inlineColumns?.value(2, .name) == "region_next" && panel.hasInlineChanges)
          self.snapshot(panel.root, "inline-column", folder)
          precondition(panel.panel.presented && panel.panel.sheetParent == nil)
          precondition(!panel.sqlBox.isHidden && panel.text.string.contains("region_next"))
          panel.toggleColumnSQL()
          precondition(panel.sqlBox.isHidden && !panel.grid.boxView.isHidden && panel.hasInlineChanges)
          panel.revertAllColumns()
          precondition(!panel.hasInlineChanges && panel.activeCell == nil)
          panel.grid.table.selectRowIndexes([0], byExtendingSelection: false)
          self.snapshot(panel.root, "structure", folder)
          panel.addField()
          guard let field = panel.activeCell, let batch = panel.inlineColumns,
            let editor = field.textField?.currentEditor() as? NSTextView else { exit(71) }
          precondition(panel.panel.closeState == .clean && panel.panel.toolContent === panel.root)
          editor.insertText("id", replacementRange: editor.selectedRange())
          precondition(!panel.saveColumns.isEnabled && panel.panel.closeState != .clean)
          editor.selectAll(nil)
          editor.insertText("new_name", replacementRange: editor.selectedRange())
          field.finish(cancel: false)
          let id = batch.order.last!
          precondition(batch.set(id, .nullable, "NO"))
          panel.inlineChanged()
          precondition(!panel.saveColumns.isEnabled)
          precondition(batch.set(id, .defaultValue, "a'b"))
          panel.inlineChanged()
          panel.toggleColumnSQL()
          precondition(
            panel.text.string.contains("`new_name` TEXT NOT NULL DEFAULT 'a''b'")
              && panel.saveColumns.isEnabled)
          panel.revertSelectedColumn()
          precondition(panel.columnDesigner == nil && !panel.hasInlineChanges && panel.grid.rows.count == panel.columns.count)
          print("QA: add field, duplicate validation, SQLite default, escaping and cancel OK")
        }
        if page == 1 {
          guard let editor = panel.indexDesigner else {
            self.checkStructure(w, folder, page, attempt + 1)
            return
          }
          precondition(!editor.apply.isEnabled && editor.remaining.count == 6)
          precondition(panel.panel.closeState == .clean)
          editor.left.selectRowIndexes(IndexSet(integersIn: 0..<5), byExtendingSelection: false)
          editor.include.performClick(nil)
          precondition(editor.model.columns.count == 5 && editor.apply.isEnabled)
          self.respondToAlert(false)
          precondition(!w.canClose(w.workspaces) && panel.indexDesigner === editor)
          self.respondToAlert(true)
          precondition(w.canClose(w.workspaces) && panel.indexDesigner === editor)
          editor.move(-1)
          precondition(editor.model.columns[3].name == "status")
          editor.name.stringValue = "idx_orders_lookup"
          editor.refresh()
          self.snapshot(editor.root, "index", folder)
          editor.back()
          precondition(
            panel.indexDesigner == nil && panel.page == 1 && panel.panel.toolContent === panel.root)
          print("QA: embedded index editor, 5 columns, move and cancel OK")
        }
        if page == 4 {
          precondition(
            panel.text.string.hasPrefix("CREATE TABLE orders(") && panel.text.string.hasSuffix(";"))
          precondition(panel.status.stringValue.isEmpty && panel.copySQL.isEnabled)
          precondition(panel.text.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 0,
            effectiveRange: nil) as? NSColor == Design.keyword)
          if attempt == 0 {
            panel.refresh()
            self.checkStructure(w, folder, page, 1)
            return
          }
          self.snapshot(panel.root, "ddl", folder)
          panel.dismiss()
          print("QA: metadata, indexes, constraints, triggers, original DDL OK")
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.testConnection(w, folder) }
        } else {
          panel.segment.selectedSegment = page + 1
          panel.selectSection()
          if page == 0 { panel.addWhenReady = true }
          self.checkStructure(w, folder, page + 1, 0)
        }
      }
    }
    func testConnection(_ w: MainWindow, _ folder: String) {
      guard let port = ProcessInfo.processInfo.environment["SQLPIER_TEST_PORT"],
        let home = ProcessInfo.processInfo.environment["SQLPIER_HOME"],
        home.hasPrefix("/tmp/sqlpier-visual.")
      else {
        NSApp.terminate(nil)
        return
      }
      let source: Object = [
        "name": "Offline source", "id": "fixture", "user": "offline", "host": "127.0.0.1",
        "port": 3306, "tls": false, "remember": true, "mcp": true,
      ]
      let manager = Connections([source])
      let group = manager.library.create("Local", under: "")!
      precondition(manager.moveNode("fixture", to: group))
      manager.copyButton.performClick(nil)
      guard let editor = manager.editor, editor.isCopy, editor.dirty, editor.saveOnly.isEnabled
      else { exit(72) }
      editor.saveOnly.performClick(nil)
      self.verifyOffline(manager, group, 0) {
        self.checkSaveOnly(w, port: port) {
          w.reloadProfiles {
            w.window?.appearance = NSAppearance(named: .aqua)
            w.chooseConnection()
            self.chooseMySQL(w, folder, port, home, 0)
          }
        }
      }
    }
    func verifyOffline(
      _ manager: Connections, _ group: String, _ n: Int, _ done: @escaping () -> Void
    ) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
        if manager.busy && n < 60 {
          self.verifyOffline(manager, group, n + 1, done)
          return
        }
        guard manager.profiles.count == 2, let saved = manager.editor?.original,
          saved.flag("locked"), !saved.flag("mcp"),
          let id = saved["id"] as? String, UUID(uuidString: id) != nil,
          manager.library.parent(id) == group,
          manager.profiles[0].flag("mcp"), manager.profiles[0].flag("remember")
        else { exit(73) }
        do {
          guard let list = try RPC.call(["op": "list"]) as? [Object],
            list.contains(where: { $0.str("id") == id && $0.flag("locked") })
          else { exit(74) }
          let reopened = Connections(list, selectedID: id)
          reopened.library = try JSONDecoder().decode(
            FavoriteFolders.self, from: JSONEncoder().encode(manager.library))
          reopened.refresh(id)
          precondition(reopened.editor?.keep.state == .off && reopened.pendingFolder == group)
          _ = try RPC.call(["op": "remove", "id": id, "revision": saved.num("revision")])
          print(
            "QA: new copy dirty immediately, offline save and reopen in same folder, locked, MCP off, source intact OK"
          )
          done()
        } catch {
          print("QA: offline save failed", error)
          exit(75)
        }
      }
    }
    func chooseMySQL(
      _ w: MainWindow, _ folder: String, _ port: String, _ home: String, _ attempt: Int
    ) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        if attempt == 0 {
          guard let picker = w.chooser,
            let button = picker.side.subviews.compactMap({ $0 as? Button }).first(where: {
              $0.title == "MySQL / MariaDB"
            })
          else { exit(27) }
          button.performClick(nil)
        }
        guard let editor = w.connectionManager?.editor else {
          if attempt < 14 {
            self.chooseMySQL(w, folder, port, home, attempt + 1)
            return
          }
          print("picker did not open", w.chooser != nil, w.window?.attachedSheet != nil)
          exit(13)
        }
        precondition(editor.tls.state == .off && !editor.ca.isEnabled && editor.ro.state == .off)
        editor.env.selectItem(at: environmentNames.firstIndex(of: "Production")!)
        editor.environmentChanged()
        precondition(editor.ro.state == .on && editor.ro.isEnabled)
        editor.ro.performClick(nil)
        editor.toggleTLS()
        precondition(editor.ro.isEnabled && !editor.values().flag("readonly"))
        let saved = ConnectionEditor(manager: editor.manager!, path: "", source: editor.values(), duplicate: false)
        precondition(saved.ro.state == .off && saved.ro.isEnabled && !saved.dirty)
        editor.env.selectItem(at: 0)
        editor.environmentChanged()
        precondition(editor.ro.state == .off && editor.ro.isEnabled)
        editor.tls.performClick(nil)
        precondition(editor.ca.isEnabled)
        editor.tls.performClick(nil)
        precondition(editor.tls.state == .off && !editor.ca.isEnabled)
        editor.port.stringValue = port
        editor.user.stringValue = "local_test"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
          if let root = w.chooser?.root {
            self.checkConnectionFields(editor)
            self.snapshot(root, "connect-mysql", folder)
            precondition(editor.transportNote.isHidden)
            let local = editor.host.stringValue
            editor.host.stringValue = "db.example.test"
            editor.controlTextDidChange(
              Notification(name: NSControl.textDidChangeNotification, object: editor.host))
            precondition(
              !editor.transportNote.isHidden
                && !editor.transportNote.frame.intersects(editor.status.frame))
            self.snapshot(root, "connect-direct", folder)
            editor.tls.performClick(nil)
            precondition(editor.transportNote.isHidden)
            editor.tls.performClick(nil)
            precondition(!editor.transportNote.isHidden)
            editor.select(2)
            editor.ssh.stringValue = "db-dev"
            editor.controlTextDidChange(
              Notification(name: NSControl.textDidChangeNotification, object: editor.ssh))
            precondition(editor.transportNote.isHidden)
            editor.ssh.stringValue = ""
            editor.controlTextDidChange(
              Notification(name: NSControl.textDidChangeNotification, object: editor.ssh))
            precondition(!editor.transportNote.isHidden)
            editor.host.stringValue = local
            editor.select(0)
            precondition(editor.transportNote.isHidden)
            print(
              "QA: inline transport notice follows host, TLS and SSH without a confirmation panel OK"
            )
            editor.select(1)
            precondition(editor.modeButtons.count == 2 && editor.values().str("mode") == "Auto")
            self.snapshot(root, "connect-mode", folder)
            editor.modeButtons[1].performClick(nil)
            precondition(editor.values().str("mode") == "Manual")
            editor.modeButtons[0].performClick(nil)
            precondition(editor.values().str("mode") == "Auto")
            editor.select(2)
            self.snapshot(root, "connect-advanced", folder)
            editor.select(0)
          }
          editor.test.performClick(nil)
          self.waitForSheet(w, editor, home, 0, 0)
        }
      }
    }
    func waitForSheet(
      _ w: MainWindow, _ editor: ConnectionEditor, _ home: String, _ stage: Int, _ attempt: Int
    ) {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
        if attempt > 140 {
          print(
            "connection QA timeout", stage, w.chooser != nil, w.window?.attachedSheet != nil,
            w.reopening, w.workspaces.count)
          exit(14)
        }
        if editor.testing || editor.saving
          || ([3, 5].contains(stage) && w.active?.profile.str("sqlite").isEmpty == true)
          || (stage == 4 && w.chooser == nil)
        {
          self.waitForSheet(w, editor, home, stage, attempt + 1)
          return
        }
        if stage == 0 {
          precondition(
            !editor.successful && !editor.status.stringValue.isEmpty && editor.test.isEnabled)
          precondition(editor.user.stringValue == "local_test")
          print("Fixture response:", editor.status.stringValue)
          if let root = w.chooser?.root,
            let folder = ProcessInfo.processInfo.environment["SQLPIER_RENDER"]
          {
            self.snapshot(root, "connect-error", folder)
          }
          self.respondToAlert(false)
          editor.dismiss()
          precondition(!editor.dismissed && editor.dirty)
          self.respondToAlert(true)
          editor.dismiss()
          precondition(editor.dismissed)
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let file = URL(fileURLWithPath: home).appendingPathComponent(
              UUID().uuidString + ".sqlite")
            do { try Data().write(to: file, options: .withoutOverwriting) } catch { exit(15) }
            w.connectionForm(file.path)
            guard let form = w.connectionManager?.editor else { exit(16) }
            self.waitForSheet(w, form, home, 1, 0)
          }
        } else if stage == 1 {
          precondition(editor.ro.state == .off)
          editor.ro.performClick(nil)
          precondition(editor.ro.state == .on)
          editor.saveAndConnect()
          precondition(editor.testing && editor.pendingSave)
          self.respondToAlert(false)
          editor.dismiss()
          precondition(!editor.dismissed && !editor.pendingSave && !editor.saving)
          self.waitForSheet(w, editor, home, 2, 0)
        } else if stage == 2 {
          precondition(
            !editor.successful && editor.status.stringValue == L("profiles.saveCancelled")
              && editor.connectButton.isEnabled && !editor.saving && !editor.dismissed)
          print("QA: cancelling save during connection test prevents commit")
          editor.saveAndConnect()
          self.waitForSheet(w, editor, home, 3, 0)
        } else if stage == 3 {
          guard let ws = w.active else { exit(117) }
          ws.newTab(sql: "SELECT 4")
          ws.current?.run()
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
            w.reloadProfiles {
              w.chooseConnection(ws.profile.str("id"))
              self.waitForSheet(w, editor, home, 7, 0)
            }
          }
        } else if stage == 7 {
          guard let ws = w.active, let active = w.chooser?.editor, let tab = ws.current,
            !tab.running && !tab.lease.isEmpty
          else {
            self.waitForSheet(w, editor, home, 7, attempt + 1)
            return
          }
          let lease = tab.lease
          active.name.stringValue = "Live " + active.name.stringValue
          active.select(1)
          active.modeButtons.first { $0.tag == 1 }?.performClick(nil)
          precondition(active.presentationOnly && active.attached && active.saveOnly.isEnabled)
          if let folder = ProcessInfo.processInfo.environment["SQLPIER_RENDER"],
            let root = w.chooser?.root
          {
            self.snapshot(root, "active-metadata", folder)
          }
          active.saveOnly.performClick(nil)
          precondition(active.saving && !active.testing)
          func saved(_ count: Int) {
            guard count < 60 else { exit(118) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
              if active.saving || ws.profile.num("viewRevision") == 0 {
                saved(count + 1)
                return
              }
              guard let edit = w.chooser?.editor else { exit(119) }
              precondition(w.active === ws && tab === ws.current && tab.lease == lease)
              precondition(tab.profile.num("revision") == 0 && tab.profile.num("viewRevision") == 1)
              precondition(tab.profile.str("name").hasPrefix("Live ") && ws.loadMode == "Manual")
              precondition(ws.tabs.allSatisfy { $0.profile.str("name") == tab.profile.str("name") })
              precondition(edit.original?.num("viewRevision") == 1 && edit.attached && !edit.dirty)
              edit.ro.performClick(nil)
              precondition(!edit.presentationOnly && edit.saveOnly.isEnabled && !edit.saveOnly.isHidden)
              precondition(edit.connectionActions().items.first?.title == L("ui.save_connect"))
              precondition(edit.saveOnly.toolTip == L("profiles.saveOnly"))
              precondition(edit.status.stringValue == L("profiles.futureOnly"))
              precondition(!edit.isCopy && edit.original != nil && ws.profile.flag("readonly"))
              precondition(w.connectionMenu(ws).items.contains { $0.identifier?.rawValue == "start.reconnect" })
              print("QA: presentation stays in sync; pending access edits never replace live sessions.")
              self.respondToAlert(true)
              edit.dismiss()
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                w.disconnect()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                  w.connections()
                  self.waitForSheet(w, editor, home, 4, 0)
                }
              }
            }
          }
          saved(0)
        } else if stage == 4 {
          guard let list = w.chooser else { exit(26) }
          list.search.stringValue = URL(fileURLWithPath: editor.path).lastPathComponent
          list.refresh()
          precondition(list.shown.count == 1 && list.open.isEnabled)
          guard let edit = list.editor, let profile = edit.original else { exit(28) }
          precondition(edit.ro.state == .on && !edit.dirty)
          let actions = list.context(true)
          for key in ["ui.open", "ui.test", "profiles.edit", "profiles.copy"] {
            precondition(actions.item(withTitle: L(key)) != nil)
          }
          list.duplicate(profile)
          precondition(
            list.editor?.original == nil && list.editor?.keep.state == .off
              && list.editor?.password.stringValue == "")
          list.refresh(profile.str("id"))
          guard let update = list.editor else { exit(29) }
          precondition(!update.saveOnly.isEnabled && update.connectButton.title == L("ui.connect"))
          update.storeOnly()
          precondition(!update.testing && !update.saving)
          update.name.stringValue = "Fixture Renamed"
          update.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
          precondition(
            update.dirty && update.saveOnly.isEnabled && update.connectButton.title == L("ui.connect"))
          list.activate()
          precondition(
            !update.testing && !update.saving && !update.dismissed
              && update.status.stringValue == L("profiles.unsavedOpen"))
          self.respondToAlert(false)
          precondition(!w.canClose(w.workspaces))
          print("QA: unsaved connection dismissal, no-op save and double-click guard OK")
          update.saveOnly.performClick(nil)
          self.waitForSheet(w, editor, home, 6, 0)
        } else if stage == 6 {
          guard let form = w.chooser?.editor else { exit(30) }
          if form.original?.num("viewRevision") != 2 || form.original?.num("revision") != 0 {
            if attempt == 18 { print("edit feedback", form.status.stringValue) }
            self.waitForSheet(w, editor, home, 6, attempt + 1)
            return
          }
          precondition(form.name.stringValue == "Fixture Renamed" && !form.dirty)
          if let root = w.chooser?.root,
            let folder = ProcessInfo.processInfo.environment["SQLPIER_RENDER"]
          {
            self.snapshot(root, "connections-edit", folder)
          }
          form.connectButton.performClick(nil)
          self.waitForSheet(w, editor, home, 5, 0)
        } else {
          precondition(
            URL(fileURLWithPath: w.active?.profile.str("sqlite") ?? "").resolvingSymlinksInPath()
              == URL(fileURLWithPath: editor.path).resolvingSymlinksInPath() && editor.dismissed)
          guard let p = w.active?.profile else { exit(17) }
          w.disconnect()
          RPC.doCall([
            "op": "remove", "id": p.str("id"), "revision": p.num("revision"),
            "viewRevision": p.num("viewRevision"),
          ]) { _ in
            guard URL(fileURLWithPath: editor.path).deletingLastPathComponent().path == home,
              UUID(
                uuidString: URL(fileURLWithPath: editor.path).deletingPathExtension()
                  .lastPathComponent) != nil
            else { exit(18) }
            do { try FileManager.default.removeItem(atPath: editor.path) } catch { exit(19) }
            print(
              "QA: TLS off, read/write default, explicit Production access, MySQL rejection, SQLite test, save, open, duplicate, edit, picker reopen, remove OK"
            )
            self.checkMenuBar(w)
          }
        }
      }
    }
  }
#endif
