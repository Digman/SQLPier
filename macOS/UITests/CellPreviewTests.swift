#if SQLPIER_UI_TESTS
  import AppKit

  private final class HoverFixtureWindow: NSWindow {
    var pointer = NSPoint.zero
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    override var isKeyWindow: Bool { true }
  }

  extension App {
    /// Offscreen AppKit window, synthetic pointer, private pasteboard and an offline table.
    func checkCellPreviews(_ folder: String) {
      let owner = MainWindow()
      let profile: Object = [
        "id": UUID().uuidString, "name": "Fixture", "revision": 1, "mode": "Manual",
        "sqlite": "/fixture/offline.sqlite", "database": "main",
      ]
      let ws = Workspace(profile, owner: owner, restore: true)
      ws.catalogSender = { _, _ in preconditionFailure("Unexpected catalog fetch") }
      ws.database = "main"
      ws.newTab(sql: "SELECT id, part_time, create_time, customer, details FROM orders")
      owner.workspaces.append(ws)
      owner.activate(ws)
      let tab = ws.current!
      let frame = NSRect(x: 0, y: 0, width: 840, height: 526)
      let window = HoverFixtureWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
      window.alphaValue = 0
      window.ignoresMouseEvents = true
      window.appearance = NSAppearance(named: .aqua)
      tab.removeFromSuperview()
      window.contentView = tab
      let board = NSPasteboard.withUniqueName()
      defer {
        tab.cellHover.dismiss()
        tab.requestNumber += 1
        board.releaseGlobally()
        window.contentView = nil
        window.orderOut(nil)
        owner.window?.orderOut(nil)
      }
      let titles = ["id", "part_time", "create_time", "customer", "details"]
      let rows: Cells = [
        ["101", "1797997900", "1798082100", "Mira", #"{"status":"paid","amount":68,"currency":"HKD"}"#],
        ["102", "1797989899", "1798082100", "Lin", "Ready | Processing\nSecond line"],
        ["103", "1798020986", "1798082100", "Alex", NSNull()],
        ["104", "1797985524", "1798082100", "Sam", ""],
        ["105", "1797955786", "1798082100", "Jo", "OK"],
      ]
      tab.job = "hover-fixture"
      tab.showPage(["done": true, "columns": titles, "rows": rows, "count": rows.count, "pages": 1])
      tab.layoutSubtreeIfNeeded()
      tab.divider.setPosition(108, ofDividerAt: 0)
      tab.layoutRegions()
      // The workspace applies its saved split geometry on the first AppKit layout pass.
      // Place the pointer after that pass, just as it would be in a visible window.
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))
      window.setContentSize(tab.bounds.size)
      tab.layoutSubtreeIfNeeded()
      func waitFor(line: UInt = #line, _ predicate: () -> Bool) {
        let end = Date(timeIntervalSinceNow: 2)
        while !predicate() && Date() < end {
          RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(predicate(), "Timed out waiting for the grid", line: line)
      }
      func move(_ table: NSTableView, _ row: Int, _ column: Int) {
        tab.layoutSubtreeIfNeeded()
        let frame = table.frameOfCell(atColumn: column, row: row)
        let point = NSPoint(x: frame.midX, y: frame.midY)
        precondition(table.visibleRect.contains(point))
        window.pointer = table.convert(point, to: nil)
        guard let event = NSEvent.mouseEvent(
          with: .mouseMoved, location: window.pointer, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 0, pressure: 0)
        else { preconditionFailure("Cannot create pointer event") }
        precondition(table.trackingAreas.contains { $0.owner === tab.cellHover && $0.options.contains(.mouseMoved) })
        tab.cellHover.mouseMoved(with: event)
      }
      func hover(_ table: NSTableView, _ row: Int, _ column: Int, _ shot: String) {
        let responder = window.firstResponder
        move(table, row, column)
        precondition(tab.cellHover.card == nil)
        waitFor { tab.cellHover.card != nil }
        let card = tab.cellHover.card!
        precondition(card.hitTest(.zero) == nil && window.firstResponder === responder)
        precondition(tab.bounds.contains(card.frame) && !card.frame.intersects(table.convert(table.rect(ofRow: row), to: tab)))
        snapshot(tab, shot, folder)
      }
      let grid = tab.grid
      let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
      let imageData = bitmap.representation(using: .png, properties: [:])!
      let binary = BinaryCell(description: "base64:" + imageData.base64EncodedString())
      let thumbnail = CellPreview(binary, name: "icon", zone: .current, prettyJSON: true)
      precondition(thumbnail.image != nil && thumbnail.body.isEmpty)
      let ref = DeferredCell(row: 0, column: 0, bytes: 16 << 20, kind: .text)
      let deferred = CellPreview(ref, name: "payload", zone: .current, prettyJSON: true)
      precondition(deferred.body == ref.description && deferred.footnote == L("preview.open"))
      grid.tableColumns.last?.width = 295
      grid.selectRowIndexes([0, 2], byExtendingSelection: false)
      grid.cellColumns = [1]
      move(grid, 1, 0)
      hover(grid, 0, 1, "hover-time")
      let menu = tab.rowMenu(0, 1)
      func keys(_ menu: NSMenu, _ key: String) -> [String] {
        menu.items.first { $0.identifier?.rawValue == key }?.submenu?.items.compactMap { $0.identifier?.rawValue } ?? []
      }
      func checkFormats(_ menu: NSMenu) {
        let formats = ["grid.copyJSON", "grid.copyMarkdown"]
        let top = menu.items.compactMap { $0.identifier?.rawValue }
        precondition(top.filter(formats.contains) == ["grid.copyMarkdown"])
        precondition(keys(menu, "grid.moreCopy").filter(formats.contains) == ["grid.copyJSON"])
      }
      checkFormats(menu)
      let all = menu.items.first { $0.identifier?.rawValue == "grid.all" }!
      precondition(all.title == L("grid.all", ["n": tab.resultRows.formatted()]))
      precondition(all.title == all.submenu?.title && keys(menu, "grid.all").contains("grid.allMarkdown"))
      precondition(!keys(menu, "grid.moreCopy").contains("grid.all"))
      let truncated = tab.resultTruncated
      tab.resultTruncated = true
      let clipped = tab.rowMenu(0, 1)
      let options = keys(clipped, "grid.moreCopy")
      precondition(options.contains("grid.clipped") && !options.contains("grid.all"))
      precondition(!clipped.items.contains { $0.identifier?.rawValue == "grid.all" })
      precondition(!options.contains("ui.export_results") && clipped.items.filter {
        $0.identifier?.rawValue == "ui.export_results"
      }.count == 1)
      tab.resultTruncated = truncated
      tab.copyFormattedResult(.json, scope: .rows, to: board)
      waitFor { tab.selectionRead == nil }
      func copiedJSON() -> Object {
        let text = board.string(forType: .string)!
        return try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! Object
      }
      let copied = copiedJSON()
      precondition(copied.columns == titles && copied.rows.count == 2)
      precondition(cellText(copied.rows[0][1]) == "1797997900" && copied.rows[1][4] is NSNull)
      grid.cellColumns = [1, 2]
      tab.copyFormattedResult(.markdown, scope: .selection, to: board)
      waitFor { tab.selectionRead == nil }
      precondition(board.string(forType: .string)!.hasPrefix("| part\\_time | create\\_time |"))
      tab.copyFormattedResult(.json, scope: .rows, to: board)
      QueryPane.publishText("other", to: board)
      waitFor { tab.selectionRead == nil }
      precondition(board.string(forType: .string) == "other")
      tab.renderGrid()
      precondition(tab.cellHover.card == nil)
      grid.selectRowIndexes([0], byExtendingSelection: false)
      window.appearance = NSAppearance(named: .darkAqua)
      hover(grid, 0, 4, "hover-json-dark")
      NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: tab.gridBox.contentView)
      precondition(tab.cellHover.card == nil)

      let fixture = ProcessInfo.processInfo.environment["SQLPIER_TEST_IP_FILE"].map { URL(fileURLWithPath: $0) }
      let regions = MainActor.assumeIsolated { () -> IPRegionStore in
        precondition(previewFolder != nil && IPRegionSettings.current == nil)
        if fixture != nil {
          let preferences = Settings()
          preferences.window?.alphaValue = 0
          preferences.window?.ignoresMouseEvents = true
          preferences.present(2)
          defer { preferences.window?.orderOut(nil) }
          func findSwitch(_ view: NSView) -> NSSwitch? {
            if view.identifier?.rawValue == "ip.region" { return view as? NSSwitch }
            return view.subviews.lazy.compactMap(findSwitch).first
          }
          let control = findSwitch(preferences.root)!
          let manager = IPRegionManager(destination: fixture!)
          manager.present(in: preferences.window!)
          waitFor { manager.action.isEnabled }
          manager.checked(.original, target: try! IPRegionTarget(fixture!))
          precondition(manager.action.title == L("ip.check") && IPRegionSettings.current == nil)
          preferences.window?.endSheet(manager.panel)
          waitFor { preferences.window?.attachedSheet == nil }
          for _ in 0..<2 {
            precondition(control.state == .off && control.isEnabled)
            control.state = .on
            preferences.changeIPRegion(control)
            waitFor { control.isEnabled }
            precondition(IPRegionSettings.current != nil && control.state == .on)
            control.state = .off
            preferences.changeIPRegion(control)
            precondition(IPRegionSettings.current == nil)
          }
          print("QA IP: toggling verified local data twice without a download OK")
        }
        let regions = IPRegionStore(url: fixture ?? IPRegionFile.location)
        IPRegionSettings.select(regions)
        return regions
      }
      let ipRows: Cells = [["3232235876", "fd00::1"], ["223.5.5.5", "2402:4e00::"]]
      tab.showPage(["done": true, "columns": ["login_ip", "ipv6"], "rows": ipRows, "count": 2, "pages": 1])
      hover(grid, 0, 0, "hover-ip-private")
      tab.copyGrid(.cell, row: 0, column: 0, to: board)
      waitFor { tab.selectionRead == nil }
      precondition(board.string(forType: .string) == "3232235876")
      if fixture != nil {
        hover(grid, 1, 1, "hover-ipv6")
        precondition((try? regions.lookup([223, 5, 5, 5]))?.isp == "阿里")
      }
      tab.cellHover.dismiss()
      tab.showPage(["done": true, "columns": titles, "rows": rows, "count": rows.count, "pages": 1])
      // Hold the read so the loading frame is observable without a database connection.
      window.appearance = NSAppearance(named: .aqua)
      var releaseRead: PreviewReadQueue.Completion?
      ws.previewReads.enqueue(current: { true }, receive: { _ in }) { releaseRead = $0 }
      tab.bindTable(TableShape(database: "main", table: "orders", lite: true, view: false))
      tab.showSection("classic.table_data")
      let table = tab.preview.table
      precondition(tab.previewLoading && !tab.previewActive && tab.detailBox.isHidden)
      precondition(tab.detail.string.isEmpty && !tab.preview.boxView.isHidden && !table.isEnabled)
      precondition(table.numberOfRows == 0 && table.numberOfColumns > 0 && tab.gridEditing.status.stringValue.isEmpty)
      waitFor { tab.tableBar.activity != nil }
      snapshot(tab, "table-loading-empty", folder)
      tab.preview.prepareTable(titles)
      precondition(table.tableColumns.map(\.title) == titles && table.numberOfRows == 0)
      snapshot(tab, "table-loading-fields", folder)
      let request = tab.tableBar.request!
      precondition(tab.canStop && tab.tabButton?.indicator != nil)
      tab.stop()
      tab.reconcilePreview()
      precondition(!tab.canStop && !tab.previewLoading && tab.tabButton?.indicator == nil)
      precondition(tab.detail.string == L("query.stoppedPreview") && tab.job == "hover-fixture")
      tab.requestNumber += 1
      tab.refreshOutput()
      tab.tableSnapshot = TablePreview(request: request, columns: titles, rows: rows, more: false)
      tab.showSection("classic.table_data")
      precondition(tab.previewActive && table.isEnabled && !tab.previewLoading && tab.tableBar.activity == nil)
      table.moveColumn(4, toColumn: 1)
      table.tableColumns[1].width = 276
      table.selectRowIndexes([1, 2], byExtendingSelection: false)
      hover(table, 1, 1, "hover-table")
      let previewMenu = tab.previewMenu(row: 1, column: 1)
      checkFormats(previewMenu)
      tab.copyFormattedPreview(.json, to: board)
      waitFor { tab.selectionRead == nil }
      precondition(copiedJSON().columns == table.tableColumns.map(\.title))
      precondition(copiedJSON().rows.count == 2 && cellText(copiedJSON().rows[0][1]) == cellText(rows[1][4]))
      tab.copyFormattedPreview(.markdown, to: board)
      waitFor { tab.selectionRead == nil }
      precondition(board.string(forType: .string)!.contains("Ready \\| Processing<br>Second line"))
      tab.copyFormattedPreview(.json, to: board)
      let previous = board.changeCount
      table.deselectAll(nil)
      precondition(tab.selectionRead == nil && board.changeCount == previous)
      if fixture != nil {
        tab.preview.rows[0][3] = "223.5.5.5"
        table.reloadData()
        let position = table.visualIndex(3)
        table.scrollColumnToVisible(position)
        hover(table, 0, position, "hover-ipv4")
        tab.preview.copy(.cell, row: 0, column: position, to: board)
        precondition(board.string(forType: .string) == "223.5.5.5")
        tab.preview.rows[0][3] = rows[0][3]
        table.reloadData()
      }
      MainActor.assumeIsolated { IPRegionSettings.select(nil) }
      tab.cellHover.dismiss()
      let preserved = board.changeCount
      print("QA IP: offline hover, private integer, original copy and switch off OK")
      let visible = tab.tableSnapshot!.snapshotID
      tab.showSection("classic.table_data", refresh: true, offset: request.limit)
      precondition(tab.canStop && tab.previewActive && tab.tableBar.interactiveRequest == nil)
      precondition(!tab.canExportPreview && tab.previewMenu(row: 1, column: 1).items.isEmpty)
      tab.preview.copy(.cell, row: 1, column: 1, to: board)
      precondition(board.changeCount == preserved)
      tab.stop()
      precondition(tab.previewActive && !tab.previewLoading && tab.tableSnapshot?.snapshotID == visible)
      precondition(tab.tableBar.request == request && tab.gridEditing.status.stringValue == L("query.stoppedPreview"))
      // An offline sample with no lease fails locally before any operation can reach the helper.
      tab.sampleChanged = true
      tab.bindTable(TableShape(database: "main", table: "customers", lite: true, view: true))
      tab.showSection("classic.table_data")
      precondition(tab.cellHover.card == nil && tab.previewLoading && !tab.previewActive)
      precondition(tab.preview.rows.isEmpty && table.tableColumns.allSatisfy { $0.title.isEmpty })
      releaseRead?(.success(true))
      waitFor { !tab.previewLoading }
      precondition(tab.tableBar.activity == nil && !tab.detailBox.isHidden && tab.preview.boxView.isHidden)
      precondition(tab.detail.string == L("tableChange.busy") && tab.summary.textColor == .systemRed)
      // 模拟借用事务的读取：先取消，后收到任务号，只能释放这次读取，不能关闭会话。
      tab.sampleChanged = false
      tab.lease = "fixture-lease"
      tab.closeRisk.willSend(confirmed: true)
      var start: PreviewReadQueue.Completion?
      var actions = [String]()
      tab.sendTableRead = { request, reply in
        let op = request.str("op")
        actions.append(op)
        if op == "start" {
          precondition(request.str("lease") == "fixture-lease" && !request.flag("transient"))
          start = reply
        } else {
          precondition(request.str("job") == "preview-job")
          if op == "page" { reply(.success(["done": true])) }
          else { reply(.success(true)) }
        }
      }
      tab.showSection("classic.table_data", refresh: true)
      waitFor { start != nil }
      tab.stop()
      tab.stop()
      precondition(!tab.canStop && tab.gridEditing.borrowed != nil && !tab.canRunEditor)
      let originalPage = ws.selectedPage!
      ws.newTab(sql: "SELECT 2")
      let other = ws.current!
      start?(.success(["job": "preview-job", "lease": "fixture-lease"]))
      start = nil
      precondition(actions == ["start", "cancel", "page", "release"])
      precondition(ws.current === other && other.job.isEmpty && !other.canStop)
      ws.display(originalPage)
      precondition(tab.detail.string == L("query.stoppedPreview") && actions.count == 4)
      precondition(tab.gridEditing.borrowed == nil && !tab.previewLoading && !tab.sessionLost)
      precondition(tab.job == "hover-fixture" && tab.closeRisk.mayRollback)
      weak var cancelledReader: CatalogReader?
      autoreleasepool {
        tab.showSection("classic.table_data", refresh: true)
        waitFor { start != nil }
        cancelledReader = tab.gridEditing.borrowed
        precondition(cancelledReader != nil)
        tab.stop()
        start?(.failure(PierError("lost receipt")))
        start = nil
      }
      precondition(cancelledReader == nil)
      precondition(tab.sessionLost && !tab.canRunEditor && !tab.previewLoading)
      precondition(tab.detail.string == L("catalog.unconfirmed") && actions.last == "start")
      tab.lease = ""
      // 借用事务取数断线，只释放预览任务，旧查询的状态不应变成未知。
      let lost = QueryPane(ws, "Borrowed", sql: "SELECT 1")
      lost.dbName = request.shape.database
      lost.lease = "fixture-lease"
      lost.job = "previous"
      lost.closeRisk.willSend(confirmed: true)
      actions.removeAll()
      lost.sendTableRead = { frame, reply in
        let op = frame.str("op")
        actions.append(op)
        switch op {
        case "start":
          precondition(!frame.flag("transient") && frame.str("lease") == lost.lease)
          reply(.success(["job": "borrowed", "lease": lost.lease]))
        case "page":
          precondition(frame.flag("typed"))
          reply(.success(["done": true, "error": "offline", "sessionLost": true, "outcomeUnknown": true]))
        case "release":
          precondition(frame.str("job") == "borrowed")
          reply(.success(true))
        default: preconditionFailure(op)
        }
      }
      lost.readTablePage(request) { result in
        if case .success = result { preconditionFailure("unexpected rows") }
      }
      lost.sendTableRead = RPC.catalog
      precondition(actions == ["start", "page", "release"] && lost.gridEditing.borrowed == nil)
      precondition(lost.sessionLost && !lost.canRunEditor && lost.closeRisk.mayRollback)
      precondition(lost.job == "previous" && lost.disconnect == nil && !lost.queryReport.outcomeUnknown)
      print("QA: cell previews, copy guards, queued and borrowed reads, loss and missing receipts OK")
    }
  }
#endif
