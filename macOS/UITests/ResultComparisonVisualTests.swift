#if SQLPIER_UI_TESTS
  import AppKit
  extension App {
    /// 左侧只读，右侧允许生成草稿。两个查询都只有本地结果，不建立数据库会话。
    private func checkSyncTargets() {
      let owner = MainWindow(), window = owner.window!, prior = NSApp.keyWindow
      window.alphaValue = 0
      window.ignoresMouseEvents = true
      windows.append(owner)
      defer {
        windows.removeAll { $0 === owner }
        window.orderOut(nil)
        prior?.makeKeyAndOrderFront(nil)
      }
      func side(_ name: String, readOnly: Bool) -> Workspace {
        let ws = Workspace(["id": UUID().uuidString, "name": name, "database": "sales",
          "mode": "Manual", "revision": 1, "readonly": readOnly], owner: owner, restore: true)
        owner.workspaces.append(ws)
        ws.newTab(sql: "SELECT * FROM records")
        let pane = ws.current!
        pane.sendSubmission = { _, _ in preconditionFailure("Unexpected SQL submission") }
        pane.job = name
        pane.lease = "fixture"
        pane.typedPage = true
        pane.tableResult = true
        pane.tableName = "records"
        pane.cols = ["id", "value"]
        pane.fields = [["id", "int", "NO", "PRI", NSNull(), ""], ["value", "varchar(32)", "YES", "", NSNull(), ""]]
        pane.pk = [0]
        pane.rows = [["1", name]]
        pane.display = pane.rows
        return ws
      }
      let left = side("source", readOnly: true), right = side("destination", readOnly: false)
      owner.activate(left)
      owner.showPair(left, right)
      window.makeKeyAndOrderFront(nil)
      let a = left.current!, b = right.current!
      func compare() -> ResultComparison {
        left.display(left.page(for: a)!)
        precondition(a.canCompareData && b.canCompareData)
        owner.compare()
        guard let sheet = owner.resultsComparison, sheet.sync.isEnabled else { preconditionFailure() }
        precondition(sheet.targets[0].source == nil && sheet.targets[1].source != nil && sheet.key == [0])
        return sheet
      }
      // 模拟先展示结果、随后才拿到字段定义。任务号、行与排序都未变化。
      let fields = a.fields
      a.fields = []
      a.pk = []
      owner.compare()
      guard let unkeyed = owner.resultsComparison else { preconditionFailure() }
      precondition(unkeyed.key.isEmpty && !unkeyed.sync.isEnabled)
      a.fields = fields
      a.pk = [0]
      let original = compare()
      precondition(original !== unkeyed)
      checkConfirmationDrift(warning: L("structure.changed"), accept: .OK, whileConfirming: {
        precondition(NSApp.modalWindow?.title == L("sync.title"))
        a.gridVersion += 1
      }) { original.sync.performClick(nil) }
      precondition(left.tabs.count == 1 && right.tabs.count == 1)
      let updated = compare()
      precondition(updated !== original)
      b.lease = "replacement"
      var rejected = false
      RunLoop.main.perform(inModes: [.modalPanel]) {
        precondition(NSApp.modalWindow?.title == L("structure.changed"))
        rejected = true
        NSApp.stopModal(withCode: .alertFirstButtonReturn)
      }
      updated.sync.performClick(nil)
      precondition(rejected && right.tabs.count == 1)

      let rebound = compare()
      precondition(rebound !== updated)
      left.display(left.page(for: a)!)
      a.gridVersion += 1
      a.display = [["1", DeferredCell(row: 0, column: 1, bytes: 6, kind: .text)]]
      let gate = DispatchSemaphore(value: 0)
      owner.compare { request in
        precondition(request.str("op") == "cell" && request.str("job") == "source")
        precondition(gate.wait(timeout: .now() + 5) == .success)
        return ["offset": 0, "bytes": 6, "data": Data("source".utf8).base64EncodedString()] as Object
      }
      waitForControl { window.attachedSheet != nil }
      guard let cancel = window.attachedSheet?.contentView?.subviews.compactMap({ $0 as? Button }).first else {
        preconditionFailure("Missing comparison cancellation")
      }
      cancel.performClick(nil)
      gate.signal()
      waitForControl { window.attachedSheet == nil }
      var failed = false
      RunLoop.main.perform(inModes: [.modalPanel]) {
        precondition(NSApp.modalWindow?.title == L("ui.compare_both_results"))
        failed = true
        NSApp.stopModal(withCode: .alertFirstButtonReturn)
      }
      owner.compare { request in
        precondition(request.str("op") == "cell" && request.str("job") == "source")
        throw PierError("offline")
      }
      waitForControl { failed }
      precondition(owner.resultsComparison === rebound && rebound.panel.presented)
      a.display = a.rows
      a.gridVersion += 1
      let valid = compare()
      RunLoop.main.perform(inModes: [.modalPanel]) {
        precondition(NSApp.modalWindow?.title == L("sync.title"))
        NSApp.stopModal(withCode: .OK)
      }
      valid.sync.performClick(nil)
      precondition(left.tabs.count == 1 && right.tabs.count == 2 && owner.active === right)
      guard let draft = right.current, draft.changed, draft.job.isEmpty, !draft.running else { preconditionFailure() }
      precondition(draft.editor.string.hasPrefix("UPDATE " + SQL.qualified("sales", "records")))
      precondition(a.job == "source" && b.job == "destination")
      valid.close()
      print("QA: sync target drift, cancelled and failed reads, draft only OK")
    }

    func compareResultPages(_ w: MainWindow, _ folder: String, done: @escaping () -> Void) {
      let panes = w.content.arrangedSubviews.compactMap { $0 as? Workspace }
      guard panes.count == 2, panes.allSatisfy({ $0.profile.str("id") == "demo" }) else {
        exit(172)
      }
      let previous = panes.map(\.current)
      let common =
        "SELECT 1001 AS order_id, 'North' AS region, 'Packed' AS status, 75.5 AS amount, X'0102' AS tag, NULL AS note"
      let first =
        common + """
           UNION ALL SELECT 1002,'West','Queued',129.5,X'CAFE','Priority'
           UNION ALL SELECT 1003,'East','Packed',19.5,X'FF',''
           UNION ALL SELECT 1004,'North','Delivered',35.0,X'20','Sample'
           UNION ALL SELECT 1006,'South','Queued',51.0,X'30',NULL
          """
      let second =
        common + """
           UNION ALL SELECT 1002,'West','Shipped',149.0,X'CA00','Priority'
           UNION ALL SELECT 1003,'East','Packed',19.5,X'FF',NULL
           UNION ALL SELECT 1005,'North','Queued',72.0,X'10','Sample'
           UNION ALL SELECT 1006,'South','Queued',51.0,X'30','NULL'
          """
      for (i, sql) in [first, second].enumerated() {
        panes[i].newTab(sql: sql, title: i == 0 ? "Orders · A" : "Orders · B")
        panes[i].current?.runSQL(sql, origin: .editor)
      }
      func wait(_ step: Int, _ attempt: Int = 0) {
        guard attempt < 130 else { exit(173) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
          if step == 0 {
            guard panes.allSatisfy({ $0.current?.canUseGrid == true }),
              w.window?.attachedSheet == nil
            else {
              wait(step, attempt + 1)
              return
            }
            w.selectFocus(panes[1].current!.editor)
            precondition(w.active === panes[1])
            w.compare()
            wait(1)
          } else if step == 1 {
            guard let sheet = w.resultsComparison, sheet.panel.host === w, sheet.panel.workKind == .comparison, sheet.panel.sheetParent == nil else { exit(174) }
            precondition(
              sheet.delta.a.name.contains("Orders · A") && sheet.delta.b.name.contains("Orders · B")
            )
            precondition(sheet.visible.count == 8 && sheet.pairs.count == 9)
            let prior = self.menuTestWindow
            self.menuTestWindow = w
            precondition(w.permits("ui.find") && self.menuKey(w, "f", 3, .command))
            guard let field = sheet.search.currentEditor() as? NSTextView else { exit(174) }
            precondition(w.window?.firstResponder === field)
            let keys = Shortcuts.shared
            precondition(keys.change("ui.find", Shortcuts.clear) == nil)
            precondition(sheet.search.toolTip == L("compare.search"))
            precondition(keys.change("ui.find", nil) == nil && sheet.search.toolTip?.contains("⌘F") == true)
            sheet.rows.selectRowIndexes([1], byExtendingSelection: false)
            field.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
              replacementRange: NSRange(location: NSNotFound, length: 0))
            precondition(field.hasMarkedText() && sheet.rows.selectedRow == 1)
            field.insertText("", replacementRange: field.markedRange())
            precondition(sheet.rows.selectedRow == 1 && !field.hasMarkedText())
            self.menuTestWindow = prior
            sheet.match.selectItem(at: 1)
            sheet.matchRows()
            precondition(
              sheet.visible.map(\.status) == [.changed, .changed, .left, .changed, .right])
            precondition(sheet.current?.changed == [2, 3, 4])
            let report = sheet.report()
            precondition(
              report.contains("CAFE") && report.contains("CA00") && report.contains("Shipped"))
            sheet.root.appearance = NSAppearance(named: .aqua)
            self.snapshot(sheet.root, "data-compare", folder)
            sheet.filter.selectItem(at: 1)
            sheet.search.stringValue = "shipped"
            sheet.apply()
            precondition(sheet.visible.count == 1)
            sheet.swapSides()
            precondition(sheet.visible.count == 1 && sheet.delta.a.name.contains("Orders · B"))
            sheet.search.stringValue = ""
            sheet.apply()
            sheet.root.setFrameSize(NSSize(width: 774, height: 458))
            sheet.root.appearance = NSAppearance(named: .darkAqua)
            sheet.rows.selectRowIndexes([1], byExtendingSelection: false)
            self.snapshot(sheet.root, "data-compare-dark", folder)
            sheet.match.selectItem(at: 2)
            sheet.matchRows()
            precondition(sheet.visible.isEmpty && !sheet.copy.isEnabled)
            let originals = panes.compactMap(\.current)
            let jobs = originals.map(\.job)
            precondition(!sheet.matches(originals))
            sheet.swapSides()
            panes[1].display(panes[1].page(for: originals[1])!)
            precondition(sheet.matches(originals))
            w.compare()
            precondition(w.resultsComparison === sheet)
            panes[1].display(panes[1].page(for: originals[1])!)
            originals[0].sortPage(column: 0, ascending: false)
            precondition(!sheet.matches(originals))
            w.compare()
            guard let updated = w.resultsComparison, updated !== sheet else { preconditionFailure() }
            precondition(updated.matches(originals) && originals.map(\.job) == jobs)
            updated.close()
            wait(2)
          } else if step == 2 {
            guard w.resultsComparison == nil, w.window?.attachedSheet == nil else {
              wait(step, attempt + 1)
              return
            }
            for (i, pane) in panes.enumerated() {
              pane.current?.runSQL(
                "SELECT 1 AS id, hex(zeroblob(80000)) || '\(i)' AS body", origin: .editor)
            }
            wait(3)
          } else if step == 3 {
            guard panes.allSatisfy({ $0.current?.canUseGrid == true }) else {
              wait(step, attempt + 1)
              return
            }
            precondition(panes.allSatisfy { $0.current?.display.containsDeferred == true })
            w.compare()
            wait(4)
          } else if step == 4 {
            guard let sheet = w.resultsComparison else {
              wait(step, attempt + 1)
              return
            }
            sheet.match.selectItem(at: 1)
            sheet.matchRows()
            precondition(sheet.current?.changed == [1])
            sheet.close()
            print("QA: equal sized deferred fields differing only at the last byte OK")
            wait(5)
          } else {
            guard w.resultsComparison == nil, w.window?.attachedSheet == nil else {
              wait(step, attempt + 1)
              return
            }
            for (i, pane) in panes.enumerated() {
              pane.closeCurrent()
              precondition(pane.current === previous[i])
            }
            print(
              "QA: split result comparison, physical sides, numeric and BLOB values, keys, duplicate rejection, search, TSV and swap OK"
            )
            if self.backgroundTests {
              RunLoop.main.perform {
                self.checkSyncTargets()
                done()
              }
            } else { done() }
          }
        }
      }
      wait(0)
    }
  }
#endif
