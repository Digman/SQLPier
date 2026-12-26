#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// Run only with tests/catalog.py. No visible windows or user profiles.
    func checkCatalogFixture(_ id: String, _ folder: String) {
      setbuf(stdout, nil)
      let env = ProcessInfo.processInfo.environment
      guard let home = env["SQLPIER_HOME"], env["SQLPIER_PREVIEW_BACKGROUND"] == "1",
        URL(fileURLWithPath: home).lastPathComponent.hasPrefix("pier-catalog-"),
        let count = Int(env["SQLPIER_FIXTURE_COUNT"] ?? ""), count >= 1000,
        let profiles = try? RPC.call(["op": "list"]) as? [Object],
        let profile = profiles.first(where: { $0.str("id") == id }),
        profile.str("host") == "127.0.0.1", profile.str("database") == "fixture",
        profile.str("user") == "fixture", profile.flag("readonly"),
        !profile.flag("remember"), !profile.flag("mcp")
      else { exit(91) }
      let owner = MainWindow(window: nil)
      // Exercise draft eligibility in the UI only. The isolated service
      // stays read-only and the fixture never submits a mutation.
      var displayProfile = profile
      displayProfile["readonly"] = false
      let ws = Workspace(displayProfile, owner: owner, restore: true)
      let panel = NSPanel(
        contentRect: .init(x: 0, y: 0, width: 1050, height: 640),
        styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
      panel.contentView = ws
      panel.isReleasedWhenClosed = false
      panel.appearance = NSAppearance(named: .aqua)
      ws.newTab()
      func tick() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.003))
        ws.layoutSubtreeIfNeeded()
        ws.displayIfNeeded()
      }
      func wait(_ stage: String, until condition: () -> Bool) {
        let until = Date().addingTimeInterval(12)
        while !condition() {
          guard Date() < until else {
            print(
              "Timeout", stage, ws.hint.stringValue, ws.sourceLabel.stringValue,
              ws.tree.numberOfRows, ws.directory?.service.page?.version ?? -1)
            exit(92)
          }
          tick()
        }
      }
      func search(_ query: String) {
        ws.search.stringValue = query
        ws.controlTextDidChange(
          Notification(
            name: NSControl.textDidChangeNotification,
            object: ws.search))
      }
      func found(_ text: String) -> Node? {
        ws.selectedDB?.children.lazy.flatMap(\.children).first { SQL.sameName($0.title, text) }
      }
      func makeDraft(_ object: Node) -> QueryPane {
        ws.newTab()
        let tab = ws.current!
        ws.tree.selectRowIndexes([ws.tree.row(forItem: object)], byExtendingSelection: false)
        precondition(tab.tableName.isEmpty && ws.selected === object)
        let request = TablePreviewRequest(
          shape: ws.shape!, revision: profile.num("revision"), refresh: ws.refreshID,
          offset: 0, limit: 100)
        let page = TablePreview(
          request: request, columns: ["id"], rows: [["1"]], more: false, typed: true,
          fields: [["id", "int", "NO", "PRI", NSNull(), ""]])
        tab.mode = "classic.table_data"
        tab.previewTarget = request.shape.target
        tab.tableSnapshot = page
        tab.tableBar.show(request, page: page)
        tab.preview.boxView.isHidden = false
        let source = GridSource(tab)!
        var edit = try! source.mutation(.update, row: page.rows[0])
        edit.stage(.init(mode: .text, text: "2"), at: 0)
        tab.gridEditing.draft = .init(source: source, row: 0, model: edit)
        precondition(tab.gridEditing.hasEdits && source.matches(tab))
        ws.select(0)
        return tab
      }
      func ms(_ start: Double) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      }
      ws.startBrowser()
      let needle = "order'_%?特殊"
      let exact = ProcessInfo.processInfo.systemUptime
      search(needle)
      wait("uncached lookup") { found(needle)?.kind == "view" }
      precondition(ws.objectCount == 0 && ws.catalogBusy && ws.catalogIncomplete)
      print("Exact including input pause", ms(exact), "ms")
      snapshot(ws.side, "cold-exact", folder)
      let submit = ProcessInfo.processInfo.systemUptime
      search("orders_shard_000179")
      precondition(
        ws.control(
          ws.search, textView: NSTextView(),
          doCommandBy: #selector(NSResponder.insertNewline(_:))))
      wait("return lookup") { found("orders_shard_000179")?.kind == "table" }
      print("Return exact match", ms(submit), "ms")
      let early = ws.current!
      early.tableName = "orders_shard_000179"
      early.tableResult = true
      early.cols = ["id"]
      early.fields = [["id", "int", "NO", "PRI", NSNull(), ""]]
      ws.directory?.bindCurrentTab()
      precondition(early.baseTableMetadata && !early.isView)
      let changedDraft = makeDraft(found(early.tableName)!)
      search("shard_000249")
      print("GATE first")
      wait("first batch") { ws.objectCount == 250 && found("orders_shard_000249") != nil }
      precondition(ws.catalogBusy && ws.catalogIncomplete && !ws.catalogSpinner.isHidden)
      let pending = found("orders_shard_000249")!
      precondition(pending.kind == "pending")
      let commands = Set(ws.objectMenu(pending).items.compactMap { $0.identifier?.rawValue })
      precondition(commands.isSuperset(of: ["ctx.count", "structure.open", "menu.tablePreview"]))
      precondition(!commands.contains("menu.dropTable") && !commands.contains("menu.drop"))
      owner.active = ws
      ws.activateObject(at: ws.tree.row(forItem: pending))
      ws.newTab()
      wait("pending activation") { pending.kind == "table" }
      precondition(ws.current?.mode != "classic.table_data")
      owner.active = nil
      let emptyTab = ws.index
      let unchangedDraft = makeDraft(pending)
      let last = String(format: "orders_shard_%06d", count - 2)
      search("no-such-match")
      wait("pending search") {
        ws.server?.children.first?.title == L("browser.pending")
      }
      snapshot(ws.side, "cold-pending", folder)
      search(last)
      print("GATE tail")
      wait("full search") { !ws.catalogBusy && found(last)?.kind == "table" }
      wait("early result changed to view") {
        early.isView && changedDraft.tableSnapshot?.catalogState == .changed
          && unchangedDraft.tableSnapshot?.catalogState == .current
      }
      precondition(!early.baseTableMetadata && early.fields.count == 1)
      precondition(!early.catalogAllowsTable(early.tableName, in: early.dbName))
      precondition(changedDraft.gridEditing.hasEdits && GridSource(changedDraft) == nil)
      precondition(unchangedDraft.gridEditing.draft?.source.matches(unchangedDraft) == true)
      ws.select(emptyTab)
      precondition(ws.objectCount == count && ws.catalogLoadError == nil && !ws.catalogIncomplete)
      precondition(ws.tree.numberOfRows < 12 && ws.catalogSpinner.isHidden)
      snapshot(ws.side, "complete-match", folder)
      search(String(repeating: "长", count: 1366))
      wait("oversized term") { ws.sourceLabel.stringValue == L("catalog.longQuery") }
      search("missing_final_name")
      wait("final miss") { ws.server?.children.first?.title == L("browser.noMatch") }
      precondition(ws.catalogLoadError == nil && !ws.catalogIncomplete)
      print("Type change, tab switch during activation and corrected search input OK")
      precondition(ws.hasCatalogObjects)
      let source = ComparisonSource("", [ws])
      source.select(0, preferred: last)
      ws.directory?.service.lookup(last) { _ in }
      wait("offscreen comparison") { source.shape?.table == last }
      search("")
      wait("unfiltered") { ws.tree.numberOfRows >= 250 }
      precondition(ws.tree.numberOfRows < 300)
      let focused = found("orders_shard_000000")!
      ws.tree.selectRowIndexes([ws.tree.row(forItem: focused)], byExtendingSelection: false)
      ws.tree.scrollRowToVisible(ws.tree.row(forItem: found("orders_shard_000231")!))
      wait("scroll next") { (ws.directory?.service.page?.groups.first?.start ?? 0) > 0 }
      ws.performFilter(retain: true)
      wait("keep viewport") { ws.searchReady }
      precondition((ws.directory?.service.page?.groups.first?.start ?? 0) > 0)
      precondition(ws.selected === focused && ws.tree.numberOfRows < 300)
      snapshot(ws.side, "scroll-next", folder)
      ws.tree.scrollRowToVisible(1)
      wait("scroll previous") { ws.directory?.service.page?.groups.first?.start == 0 }
      precondition(ws.selected === focused)
      let lookup = ProcessInfo.processInfo.systemUptime
      search(last)
      wait("late table") { found(last)?.kind == "table" && ws.tree.numberOfRows < 12 }
      print("AppKit search including debounce", ms(lookup), "ms")
      var options: [String]?
      let completion = ProcessInfo.processInfo.systemUptime
      ws.directory?.service.complete("ORDERS_SHARD_0002") { options = $0 }
      wait("completion") { options != nil }
      precondition(options?.count == 100 && options?.last == "orders_shard_000299")
      print("Completion round trip", ms(completion), "ms")
      let selected = found(last)!
      ws.tree.selectRowIndexes([ws.tree.row(forItem: selected)], byExtendingSelection: false)
      ws.current?.tableName = last
      ws.directory?.bindCurrentTab()
      precondition(ws.current?.catalogObject === selected)
      ws.tree.expandItem(selected)
      wait("expand fields") { selected.loaded && selected.children.first?.children.count == 1 }
      let warm = ProcessInfo.processInfo.systemUptime
      ws.refresh()
      wait("warm cache") { ws.directory?.service.page?.cached == true }
      precondition(ws.objectCount == count && found(last) === selected)
      precondition(changedDraft.gridEditing.hasEdits && GridSource(changedDraft) == nil)
      precondition(unchangedDraft.gridEditing.draft?.source.matches(unchangedDraft) == true)
      print("Inactive drafts preserved across refresh, only reclassified object blocked")
      print("Warm cache to AppKit", ms(warm), "ms")
      snapshot(ws.side, "warm-cache", folder)
      print("GATE refresh")
      wait("refresh") { !ws.catalogBusy && ws.selected === selected }
      wait("restore expansion") {
        ws.tree.isItemExpanded(selected) && selected.loaded
          && selected.children.first?.children.count == 1
      }
      precondition(ws.catalogLoadError == nil && ws.tree.numberOfRows < 12)
      precondition(selected.children[0].children[0].title != "id_1")
      search("")
      wait("offscreen tab") { ws.tree.numberOfRows >= 250 && found(last) == nil }
      ws.tree.deselectAll(nil)
      let pinned = ws.tableNode
      precondition(pinned != nil && pinned === ws.tableNode && pinned?.title == last)
      owner.active = ws
      ws.counts.exact()
      wait("offscreen count") { pinned?.measurement?.count == .exact(872) }
      owner.active = nil
      ws.current?.tableName = ""
      ws.current?.catalogObject = nil
      let trigger = ws.visible.first { $0.detail == "ui.triggers" }!
      let item = found("orders_shard_000001")!
      ws.tree.expandItem(trigger)
      ws.tree.expandItem(item)
      wait("columns and triggers") { item.loaded && trigger.loaded }
      let oldColumn = item.children[0].children[0].title
      ws.tree.expandItem(item.children[1])
      wait("indexes") { item.children[1].children.first?.title == "index_1" }
      precondition(trigger.children.first?.title == "trigger_1")
      ws.refresh()
      wait("refresh expanded details") {
        !ws.catalogBusy && trigger.children.first?.title == "trigger_2"
          && item.children.count == 2 && item.children[0].children.first?.title != oldColumn
          && item.children[1].children.first?.title == "index_2"
      }
      precondition(ws.tree.isItemExpanded(trigger) && ws.tree.isItemExpanded(item.children[1]))
      print("Preserved selection, offscreen count, refreshed columns, triggers and indexes OK")
      // Keep a fully loaded directory idle without the 3 ms polling used to wait for fixture events.
      RunLoop.current.run(until: Date().addingTimeInterval(0.2))
      print("GATE idle-start")
      RunLoop.current.run(until: Date().addingTimeInterval(1))
      print("GATE idle-end")
      var usage = rusage()
      precondition(getrusage(RUSAGE_SELF, &usage) == 0)
      print("AppKit peak RSS (KiB)", usage.ru_maxrss / 1024)
      ws.loadMode = "Manual"
      ws.startBrowser()
      search("not-yet-loaded")
      wait("manual hint") { ws.server?.children.first?.title == L("ui.press_f5_to_load_objects") }
      precondition(!ws.catalogBusy && ws.directory == nil && ws.catalogIncomplete)
      ws.stopBrowser()
      ws.loadMode = "Auto"
      ws.search.stringValue = ""
      var requests = [String]()
      ws.directorySender = { request, reply in
        requests.append(request.str("op"))
        reply(.failure(PierError("Catalog unavailable")))
      }
      ws.startBrowser()
      wait("catalog error") { ws.catalogLoadError != nil && !ws.catalogBusy }
      precondition(requests == ["catalogOpen"] && ws.hint.stringValue == "Catalog unavailable")
      ws.stopBrowser()
      print("Manual search stayed offline and a failed catalog open was not replayed")
      let manager = Connections([profile], owner: owner)
      let editor = ConnectionEditor(manager: manager, path: "", source: profile, duplicate: false)
      editor.select(1)
      precondition(editor.modeButtons.count == 2 && editor.modeIndex == 0 && !editor.dirty)
      panel.contentView = editor.root
      snapshot(editor.group, "modes", folder)
      precondition(!panel.isVisible)
      print("Catalog fixture OK", Language.current.locale)
    }
  }
#endif
