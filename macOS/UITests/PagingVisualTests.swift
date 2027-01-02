#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    private func checkTabClose(_ owner: MainWindow, mouse: NSEvent) {
      func closer(_ ws: Workspace, _ target: Int) -> Button {
        let document = ws.strip.documentView!
        let button = ws.strip.buttons[target]
        let close = document.subviews.compactMap { $0 as? Button }.first {
          $0.symbol == "xmark" && button.frame.contains($0.frame)
        }!
        button.mouseEntered(with: mouse)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        let center = NSPoint(x: close.frame.midX, y: close.frame.midY)
        precondition(document.hitTest(document.convert(center, to: document.superview)) === close)
        return close
      }
      func pair() -> Workspace {
        let ws = Workspace(["id": "close-fixture", "mode": "Manual"], owner: owner, restore: true)
        ws.newTab(sql: "SELECT 1", title: "A")
        ws.newTab(sql: "SELECT 2", title: "B")
        return ws
      }
      for (selected, target) in [(0, 1), (1, 0), (0, 0)] {
        let ws = pair()
        ws.select(selected)
        let pages = ws.workPages
        let kept = pages[1 - target]
        let range = NSRange(location: 2, length: 3)
        kept.tab.editor.setSelectedRange(range)
        let close = closer(ws, target)
        precondition(ws.selectedPage === pages[selected])
        close.performClick(nil)
        precondition(ws.pageCount == 1 && ws.selectedPage === kept)
        precondition(ws.recentPages.first?.caption == pages[target].title)
        precondition(kept.tab.editor.selectedRange() == range && kept.tab.job.isEmpty)
        close.performClick(nil)
        precondition(ws.pageCount == 1 && ws.selectedPage === kept && ws.recentPages.count == 1)
        ws.stopBrowser()
      }
      let ws = pair()
      let kept = ws.selectedPage!
      let designer = TableDesigner(database: "shop", lite: false)
      designer.panel.present(in: owner, for: ws.tabs[0], retaining: designer, page: .design,
        cancel: { [weak designer] in designer?.dismiss() })
      designer.tableName.stringValue = "orders"
      designer.tabs.selectedSegment = 1
      designer.chooseSection()
      designer.editKey()
      let index = designer.editingIndex!
      index.name.stringValue = "idx_unsaved"
      ws.display(kept)
      let toolPage = ws.workPages[2]
      let closeItem = ws.pageMenu(toolPage).items.first { $0.identifier?.rawValue == "ui.close_tab" } as! CommandItem
      respondToAlert(false)
      closeItem.invoke()
      precondition(ws.selectedPage === kept && designer.editingIndex === index && index.name.stringValue == "idx_unsaved")
      ws.display(toolPage)
      respondToAlert(false)
      ws.closeCurrent()
      precondition(ws.selectedPage === toolPage && designer.editingIndex === index && index.name.stringValue == "idx_unsaved")
      ws.display(kept)
      let toolClose = closer(ws, 2)
      respondToAlert(false)
      toolClose.performClick(nil)
      precondition(designer.editingIndex === index && index.name.stringValue == "idx_unsaved")
      precondition(ws.selectedPage === kept && ws.pageCount == 3)
      let anchorClose = closer(ws, 0)
      respondToAlert(true)
      anchorClose.performClick(nil)
      precondition(ws.selectedPage === kept && ws.pageCount == 3 && designer.editingIndex === index)
      respondToAlert(true)
      closeItem.invoke()
      closeItem.invoke()
      precondition(ws.selectedPage === kept && ws.tabs.count == 2 && ws.pageCount == 2)
      precondition(!designer.panel.presented && ws.recentPages.isEmpty)
      ws.stopBrowser()
      print("QA controls: active and background tab close targets, selection and stale click OK")
    }

    /// 只从示例库创建一次结果，来回读取同一批缓存，单独统计翻页期间的布局调用。
    func checkPaging(_ ws: Workspace, _ folder: String) {
      guard backgroundTests, ws.profile.str("id") == "demo", let previous = ws.selectedPage else { return }
      ws.newTab(sql: "SELECT id FROM orders LIMIT 1000")
      let tab = ws.current!
      let current = ws.selectedPage!
      let selection = Notification(name: NSTextView.didChangeSelectionNotification, object: tab.editor)
      let caretStart = DispatchTime.now().uptimeNanoseconds
      for _ in 0..<100 { tab.textViewDidChangeSelection(selection) }
      let caretTime = (DispatchTime.now().uptimeNanoseconds - caretStart) / 1000
      let originalButton = tab.tabButton!
      let switchStart = DispatchTime.now().uptimeNanoseconds
      for _ in 0..<10 {
        ws.display(previous)
        ws.display(current)
      }
      let switchTime = (DispatchTime.now().uptimeNanoseconds - switchStart) / 1000
      precondition(ws.current === tab && tab.job.isEmpty && ws.owner?.caret.stringValue == tab.editor.position)
      precondition(tab.tabButton === originalButton && originalButton.selected)
      precondition(previous.tab.tabButton?.selected == false)
      let close = ws.strip.documentView!.subviews.compactMap { $0 as? Button }.first {
        $0.symbol == "xmark" && !$0.isHidden && originalButton.frame.contains($0.frame)
      }!
      let tabFrames = ws.strip.buttons.map(\.frame)
      let stripWidth = ws.strip.documentView!.frame.width
      precondition(originalButton.frame.contains(close.frame))
      guard let other = ws.strip.buttons.first(where: { $0 !== originalButton }),
        let otherClose = ws.strip.documentView!.subviews.compactMap({ $0 as? Button }).first(where: {
          $0.symbol == "xmark" && other.frame.contains($0.frame)
        }) else { preconditionFailure("Expected a close button for every query tab") }
      let mouse = NSEvent.mouseEvent(
        with: .mouseMoved, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: ws.window?.windowNumber ?? 0,
        context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
      other.mouseExited(with: mouse)
      otherClose.mouseExited(with: mouse)
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
      precondition(otherClose.isHidden)
      other.mouseEntered(with: mouse)
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
      precondition(!otherClose.isHidden)
      other.mouseExited(with: mouse)
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
      precondition(otherClose.isHidden && ws.strip.buttons.map(\.frame) == tabFrames)
      precondition(ws.strip.documentView!.frame.width == stripWidth)
      checkTabClose(ws.owner!, mouse: mouse)
      print("QA controls: 100 selection notifications µs", caretTime, "20 tab switches µs", switchTime)
      func wait(line: UInt = #line, _ condition: () -> Bool) {
        waitForControl(line: line, condition)
      }
      tab.run()
      wait { !tab.running && !tab.pageLoading }
      precondition(tab.pages >= 4 && !tab.failed)
      let source = tab.job
      tab.grid.layoutSubtreeIfNeeded()
      guard let cell = tab.grid.view(atColumn: 0, row: 0, makeIfNecessary: false) as? GridField
      else { preconditionFailure("First result cell was not displayed") }
      var samples = [UInt64](), flashes = 0
      tab.resultLayoutCount = 0
      for i in 0..<20 {
        let page = i % 2 == 0 ? 1 : 0
        let before = tab.pager.stringValue
        let location = tab.pager.frame
        let oldRow = cellText(tab.display[0][0])
        let forward = tab.next.isEnabled
        let start = DispatchTime.now().uptimeNanoseconds
        tab.jump(page - tab.page)
        if tab.pager.stringValue != before { flashes += 1 }
        precondition(tab.page != page && tab.requestedPage == page && !tab.canUseGrid)
        precondition(cellText(tab.display[0][0]) == oldRow && tab.next.isEnabled == forward)
        wait { !tab.pageLoading }
        precondition(tab.page == page && tab.job == source && tab.canUseGrid)
        precondition(tab.pager.frame == location && cellText(tab.display[0][0]) != oldRow)
        precondition(tab.grid.view(atColumn: 0, row: 0, makeIfNecessary: false) === cell)
        precondition(cell.stringValue == cellText(tab.display[0][0]))
        samples.append((DispatchTime.now().uptimeNanoseconds - start) / 1000)
      }
      print("QA paging: turns 20, intermediate labels", flashes, "layouts", tab.resultLayoutCount,
        "median µs", samples.sorted()[10])
      precondition(flashes == 0 && tab.resultLayoutCount <= 22 && tab.history.count == 1)
      precondition(abs(tab.pager.frame.midY - tab.back.frame.midY) <= 0.5)
      precondition(tab.pager.frame.width >= tab.pager.intrinsicContentSize.width)
      tab.jump(1)
      let pending = tab.filterRead!
      tab.jump(1)
      precondition(tab.filterRead === pending && tab.canStop)
      tab.stop()
      precondition(pending.isCancelled && tab.page == 0 && tab.canUseGrid && !tab.canStop)
      tab.jump(1)
      wait { !tab.pageLoading }
      precondition(tab.page == 1 && tab.pager.stringValue == "2 / 4")
      snapshot(tab.bottom, "paging-second", folder)
      precondition(tab.logicalPages && tab.sizeChoice.isEnabled && tab.sizeChoice.numberOfItems == 4)
      let selected = cellText(tab.display[37][0])
      tab.grid.selectRowIndexes([37], byExtendingSelection: false)
      tab.sizeChoice.selectItem(at: 0)
      tab.choosePageSize()
      precondition(tab.pageSize == 250 && tab.page == 1)
      wait { !tab.pageLoading }
      precondition(tab.page == 2 && tab.visiblePages == 10 && tab.grid.selectedRow == 87)
      precondition(cellText(tab.display[87][0]) == selected && tab.job == source)
      tab.changePageSize(1000)
      tab.stop()
      precondition(tab.pageSize == 100 && tab.page == 2 && tab.canResizeResult)
      for size in [500, 1000, 250] {
        tab.changePageSize(size)
        wait { !tab.pageLoading }
        precondition(tab.display.count == size && tab.visiblePages == 1000 / size)
        precondition(cellText(tab.display[tab.grid.selectedRow][0]) == selected)
      }
      precondition(tab.page == 1 && tab.history.count == 1)
      tab.changeView(true)
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      let text = "\u{feff}\\N"
      precondition(board.setString(text + "\t\\N", forType: .string))
      let pasted = try! GridTransfer.read(board, width: 2)
      precondition(pasted.rows == [[.text(text), .null]])
      board.clearContents()
      tab.detail.setSelectedRange(NSRange(location: 0, length: 2))
      let before = board.changeCount
      let types = tab.detail.writablePasteboardTypes
      tab.jump(1)
      precondition(!tab.detail.writeSelection(to: board, types: types) && board.changeCount == before)
      tab.stop()
      precondition(tab.detail.writeSelection(to: board, types: types) && board.string(forType: .string) == "id")
      tab.changeView(false)
      func sort(_ key: String, in group: String? = nil) {
        let menu = tab.rowMenu(0, 0)
        let actions = group.map { id in menu.items.first { $0.identifier?.rawValue == id }!.submenu! } ?? menu
        let command = actions.items.first { $0.identifier?.rawValue == key } as! CommandItem
        precondition(command.validateMenuItem(command))
        command.invoke()
      }
      func checkPageSort(_ search: String) {
        tab.filter.stringValue = search
        sort("grid.descending", in: "cache.sortAll")
        wait { !tab.pageLoading }
        let target = tab.visiblePages > 1 ? 1 : 0
        if target == 1 {
          tab.jump(1)
          wait { !tab.pageLoading }
        }
        let ordered = tab.rows.map { cellText($0[0]) }
        var generation = tab.generation
        let page = tab.resultPage
        let order = CacheOrder(column: 0, ascending: false)
        precondition(ordered.count > 1 && tab.sortDirection(for: 0) == false && tab.cacheOrder == order)
        func checkLocal(_ ascending: Bool) {
          precondition(tab.page == target && tab.job == source && tab.resultPage == page && tab.history.count == 1)
          precondition(tab.generation == generation && !tab.pageLoading && tab.filterRead == nil)
          precondition(tab.cacheOrder == order && tab.sortDirection(for: 0) == ascending)
          precondition(tab.rows.map { cellText($0[0]) } == ordered)
          let ids = tab.display.map { cellText($0[0]) }
          precondition(ascending ? ids.elementsEqual(ordered.reversed()) : ids == ordered)
        }
        tab.tableView(tab.grid, didClick: tab.grid.tableColumns[0])
        checkLocal(true)
        tab.checkExecutionStatus()
        wait { !tab.pageLoading }
        precondition(tab.generation == generation + 1)
        generation = tab.generation
        checkLocal(true)
        sort("grid.descending", in: "grid.sort")
        checkLocal(false)
        sort("grid.ascending", in: "grid.sort")
        checkLocal(true)
        sort("grid.descending", in: "cache.sortAll")
        checkLocal(false)
        precondition(tab.sortIndex == nil)
        if target == 1 {
          sort("grid.ascending", in: "grid.sort")
          if search.isEmpty {
            tab.filter.stringValue = "99"
            tab.applyFilter(debounce: true)
            precondition(tab.canStop)
            tab.stop()
            wait { !tab.pageLoading }
            precondition(tab.page == 0 && tab.filter.stringValue.isEmpty && tab.filteredResult == nil)
            precondition(tab.cacheOrder == nil && tab.sortIndex == nil && tab.job == source)
            return
          }
          tab.jump(-1)
          wait { !tab.pageLoading }
          precondition(tab.page == 0 && tab.cacheOrder == order && tab.sortIndex == nil)
        }
        sort("grid.resetSort")
        wait { !tab.pageLoading }
        precondition(tab.cacheOrder == nil && tab.sortIndex == nil && tab.filter.stringValue == search)
      }
      checkPageSort("")
      checkPageSort("1")
      checkPageSort("99")
      print("QA: cache sort, header and menu page sort, stable row IDs, page switch and explicit reset OK")
      tab.filter.stringValue = "1"
      tab.applyFilter()
      wait { !tab.pageLoading }
      precondition(tab.visiblePages > 1 && tab.filteredResult != nil)
      let wide = tab.bottom.frame.size
      tab.bottom.setFrameSize(.init(width: 360, height: wide.height))
      tab.layoutRegions()
      precondition(tab.filter.isHidden && !tab.summary.isHidden && !tab.summary.stringValue.isEmpty)
      let clear = tab.pageMenu()?.items.first { $0.identifier?.rawValue == "grid.clearAll" } as? CommandItem
      precondition(clear?.available?() == true)
      clear?.invoke()
      wait { !tab.pageLoading }
      precondition(!tab.hasGridFilter && tab.job == source && tab.history.count == 1)
      tab.bottom.setFrameSize(wide)
      tab.filter.stringValue = "1"
      tab.applyFilter()
      wait { !tab.pageLoading }
      let first = tab.pager.stringValue
      tab.jump(1)
      precondition(tab.page == 0 && tab.pager.stringValue == first && !tab.canUseGrid)
      tab.stop()
      precondition(tab.page == 0 && tab.pager.stringValue == first && tab.filter.stringValue == "1")
      tab.jump(1)
      wait { !tab.pageLoading }
      precondition(tab.page == 1 && tab.job == source && tab.history.count == 1)
      precondition(!tab.display.isEmpty && tab.display.allSatisfy { cellText($0[0]).contains("1") })

      let matches = tab.filteredCount
      let firstOnSecond = cellText(tab.display[0][0])
      tab.changePageSize(500)
      wait { !tab.pageLoading }
      precondition(matches == 1000 && tab.filteredCount == matches && tab.visiblePages == 2 && tab.page == 0)
      precondition(cellText(tab.display[250][0]) == firstOnSecond && tab.job == source)
      tab.changePageSize(250)
      wait { !tab.pageLoading }
      precondition(tab.visiblePages == 4 && tab.history.count == 1)

      let stream = QueryPane(ws, "Incremental", sql: "")
      stream.job = "stream"
      stream.running = true
      stream.logicalPages = true
      stream.frame.size = NSSize(width: 800, height: 600)
      stream.layoutSubtreeIfNeeded()
      func append(_ offset: Int, _ count: Int, done: Bool = false) {
        let header: Object = ["columns": ["id"], "done": done, "sets": 1, "error": NSNull(),
          "pages": count / 2, "count": count, "pageLimit": 1000]
        let values = (offset..<min(count, 250)).map { [String($0)] }
        stream.showPage(header, segment: LogicalPage(header: header, rows: values, offset: offset))
      }
      append(0, 100)
      stream.grid.selectRowIndexes([72], byExtendingSelection: false)
      stream.grid.scrollRowToVisible(72)
      let origin = stream.gridBox.contentView.bounds.minY, initialVersion = stream.gridVersion
      append(100, 210)
      append(210, 252)
      let layouts = stream.resultLayoutCount
      append(250, 300)
      precondition(stream.resultLayoutCount == layouts && stream.rows.count == 250)
      precondition(stream.scope.stringValue == L("query.received", ["n": "300"]))
      append(250, 502, done: true)
      precondition(stream.grid.selectedRow == 72 && stream.gridBox.contentView.bounds.minY == origin)
      precondition(stream.gridVersion == initialVersion && stream.visiblePages == 3 && stream.grid.numberOfRows == 250)

      // 任务还在追加后续页时，首个已发布页的选择与滚动位置必须保持到终态。
      let polling = QueryPane(ws, "Polling", sql: "")
      polling.job = "polling"
      polling.running = true
      polling.frame.size = NSSize(width: 800, height: 600)
      polling.layoutSubtreeIfNeeded()
      var snapshotPage: Object = ["done": false, "columns": ["id"], "pages": 1, "count": 100,
        "sets": 1, "page": 0, "rows": (1...100).map { [String($0)] }, "error": NSNull()]
      polling.showPage(snapshotPage)
      precondition(polling.back.isHidden && polling.next.isHidden && polling.pager.isHidden)
      polling.grid.selectRowIndexes([72], byExtendingSelection: false)
      polling.grid.scrollRowToVisible(72)
      let top = polling.gridBox.contentView.bounds.minY
      let version = polling.gridVersion
      snapshotPage["pages"] = 2
      snapshotPage["count"] = 160
      for done in [false, true] {
        snapshotPage["done"] = done
        polling.showPage(snapshotPage)
        precondition(polling.gridVersion == version && polling.grid.selectedRow == 72)
        precondition(polling.gridBox.contentView.bounds.minY == top)
        precondition(!polling.pager.isHidden && polling.pager.stringValue == "1 / 2")
        precondition(polling.next.isEnabled == done)
      }

      polling.pageFailure(PierError("结果已过期，请重新执行", serverReply: true))
      precondition(!polling.statusUnknown && !polling.sessionLost && !polling.running)
      precondition(polling.summary.stringValue == L("query.cacheExpired"))

      let expired = QueryPane(ws, "Expired", sql: "SELECT 1")
      expired.lease = "expired"
      expired.closeRisk.willSend(confirmed: true)
      var starts = 0
      expired.sendSubmission = { _, reply in
        starts += 1
        reply(.failure(PierError("Session expired. Verify prior changes and open a new query tab.", serverReply: true)))
      }
      expired.run()
      precondition(expired.sessionLost && !expired.canRunEditor && !expired.lostBar.isHidden)
      precondition(expired.editor.string == "SELECT 1" && expired.closeRisk.mayRollback)
      expired.run()
      precondition(starts == 1)
      let changed = QueryPane(ws, "Switch", sql: "USE app")
      changed.job = "switch"
      changed.running = true
      changed.showPage(["done": true, "error": "Cannot verify selected database", "sessionLost": true])
      precondition(changed.sessionLost && changed.message == L("server.databaseUnknown"))
      precondition(changed.queryReport.summary == changed.message && !changed.canRunEditor)

      let lost = QueryPane(ws, "Lost", sql: "UPDATE fixture SET n=1")
      lost.job = "lost"
      lost.running = true
      lost.timeline.begin(lost.editor.string, job: lost.job, profile: lost.profile, database: lost.dbName, date: Date())
      lost.showPage(["done": true, "error": "offline", "sessionLost": true, "outcomeUnknown": true])
      precondition(lost.sessionLost && !lost.canRunEditor && lost.message == L("query.lostDuring"))
      precondition(lost.timeline.entries.first?.state == .unknown && !lost.completedReport)
      lost.reconnecting = true
      precondition(!lost.canReadStatus)
      lost.reconnecting = false
      precondition(lost.canReadStatus)

      // 在隔离标签中模拟投影读取失败，不能用失败目标页覆盖有效行。
      let fixture = QueryPane(ws, "Projection", sql: "")
      fixture.job = "fixture"
      fixture.showPage(["done": true, "columns": ["id"], "pages": 2, "count": 2, "rows": [["17"]]])
      let snapshot = ResultFilter.Snapshot(source: fixture.resultPage, names: fixture.cols, pages: 2,
        count: 2, lite: true, typed: true, truncated: false)
      let view = UUID().uuidString
      let projection = try! ResultFilter.project(snapshot, search: "1", condition: nil, order: nil,
        progress: Progress(totalUnitCount: 1), fetch: { request, _ in
          guard request.str("op") == "project" else { throw PierError("offline") }
          return ["view": view, "set": 0, "page": 0, "pages": 2, "count": 2, "columns": ["id"],
            "truncated": false, "deferred": false, "matches": 2, "displayPages": 2,
            "origins": [[0, 0]], "rows": [["17"]], "binaryCells": [[Int]](), "sqliteTypes": ["i"]]
        }, release: { _ in })
      fixture.filter.stringValue = "1"
      fixture.filteredResult = projection.index
      fixture.rows = projection.first
      fixture.renderGrid()
      fixture.jump(1)
      wait { !fixture.pageLoading }
      precondition(fixture.page == 0 && fixture.canUseGrid && fixture.pager.stringValue == "1 / 2")
      precondition(fixture.summary.stringValue.contains("offline") && cellText(fixture.rows[0][0]) == "17")

      // 旧结果仍留在标签上时停止下一次提交。模拟回执丢失，手动找回新任务，不能重发 SQL。
      var start: PreviewReadQueue.Completion?
      var submitted: Result<Any, Error>?
      var calls = [String](), cancelled = [String]()
      var late: PreviewReadQueue.Completion?
      tab.sendSubmission = { request, receive in
        calls.append(request.str("op"))
        if request.str("op") == "start" {
          start = receive
          RPC.send(request) { submitted = $0 }
        } else if calls.count == 2 {
          receive(.failure(PierError("missing")))
        } else { receive(submitted!) }
      }
      tab.sendCancellation = { request, receive in
        cancelled.append(request.str("job"))
        late = receive
      }
      tab.runSQL("SELECT 42")
      precondition(tab.pendingStart && tab.job == source)
      ws.owner?.stopActive()
      tab.stop()
      precondition(!tab.canStop && cancelled.isEmpty && tab.stopNotice == L("query.stopping"))
      wait { tab.tabButton?.indicator != nil }
      let button = tab.tabButton!
      button.layoutSubtreeIfNeeded()
      precondition(button.indicator?.frame.size == NSSize(width: 16, height: 16))
      ws.refreshPageStrip()
      wait { tab.tabButton?.indicator != nil }
      precondition(button.indicator == nil && tab.tabButton !== button)
      wait { tab.stopNotice == L("query.waitingJob") && submitted != nil }
      start?(.failure(PierError("lost")))
      precondition(tab.missingReceipt)
      precondition(cancelled.isEmpty && tab.statusUnknown && tab.canReadStatus)
      tab.checkExecutionStatus()
      precondition(tab.job != source && cancelled == [tab.job] && tab.stopNotice == L("query.waitingStop"))
      wait { !tab.running && !tab.pageLoading }
      precondition(tab.canUseGrid && tab.summary.stringValue.contains(L("query.stopFinished")))
      late?(.failure(PierError("late")))
      precondition(calls == ["start", "receipt", "receipt"] && tab.stopNotice == nil && !tab.failed)
      precondition(tab.tabButton?.indicator == nil && cellText(tab.display[0][0]) == "42")
      ws.closeCurrent()
      ws.display(previous)
      print("QA: cached and filtered paging, cancellation, delayed spinner, recovered job and late reply OK")
    }
  }
#endif
