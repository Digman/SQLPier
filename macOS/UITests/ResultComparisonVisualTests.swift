#if SQLPIER_UI_TESTS
  import AppKit
  extension App {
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
            sheet.close()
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
            done()
          }
        }
      }
      wait(0)
    }
  }
#endif
