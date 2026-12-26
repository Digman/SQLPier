#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    /// 同一轮内连续编辑，测同步输入路径；最后一次刷新和排版单独核对。
    func checkPreviewLatency(_ tab: QueryPane, _ folder: String) {
      let designer = TableDesigner(database: "shop", lite: false)
      designer.tableName.stringValue = "wide"
      designer.fields = (0..<512).map { ColumnDraft(name: "column_\($0)", type: "VARCHAR(96)") }
      designer.reload(511)
      let edit = Notification(name: NSControl.textDidChangeNotification, object: designer.tableName)
      func elapsed(_ body: () -> Void) -> UInt64 {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        return (DispatchTime.now().uptimeNanoseconds - start) / 1000
      }
      let typing = elapsed {
        for i in 0..<20 {
          designer.tableName.stringValue = "wide_\(i)"
          designer.controlTextDidChange(edit)
        }
      }
      let finish = elapsed {
        designer.refresh()
        designer.preview.layoutManager?.ensureLayout(for: designer.preview.textContainer!)
      }
      precondition(designer.preview.string.contains("wide_19") && designer.preview.string.contains("column_511"))
      designer.tableName.stringValue = "wide_final"
      designer.controlTextDidChange(edit)
      precondition(!designer.apply.isEnabled && designer.prepared == nil && designer.preview.string.isEmpty)
      let end = Date(timeIntervalSinceNow: 2)
      while designer.preview.refreshPending && Date() < end {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
      }
      precondition(designer.preview.string.contains("wide_final") && designer.preview.string == designer.prepared?.sql)
      let pane = ProfilerPane(tab)
      let host = NSPanel(contentRect: .init(x: 0, y: 0, width: 820, height: 296),
        styleMask: [.titled], backing: .buffered, defer: false)
      host.alphaValue = 0
      host.ignoresMouseEvents = true
      host.contentView = pane
      host.orderFront(nil)
      defer { host.orderOut(nil); host.contentView = nil }
      let control = pane.subviews.flatMap(\.subviews).compactMap { $0 as? NSSegmentedControl }.first!
      let sql = String(repeating: "SELECT id, 'tag', 42 FROM orders WHERE id > 10;\n", count: 48)
      func display(_ i: Int) {
        pane.show(QueryReport(sql: sql + "SELECT \(i)", rows: 1, sets: 1, serviceMS: 1, totalMS: 1,
          truncated: true, requested: false, analysis: nil))
        if control.selectedSegment != QueryReport.Section.sql.rawValue {
          control.selectedSegment = QueryReport.Section.sql.rawValue
          control.sendAction(control.action, to: control.target)
        }
        let view = pane.responder as! NSTextView
        pane.layoutSubtreeIfNeeded()
        view.layoutManager?.ensureLayout(for: view.textContainer!)
        // 离屏 display() 不保证触发 AppKit 的预绘制阶段，将该开销也计入样本。
        view.viewWillDraw()
        view.display()
      }
      display(0)
      let samples = (1...11).map { i in elapsed { display(i) } }.sorted()
      print("QA preview µs: 512 columns, 20 input callbacks", typing, "final refresh + layout", finish,
        "48 statements, median report + layout + display", samples[5])
      let view = pane.responder as! SQLPreview
      let marker = (view.string as NSString).range(of: "SELECT").location
      view.scrollToBeginningOfDocument(nil)
      view.display()
      precondition(!view.isEditable && view.isSelectable)
      print("QA profile viewport", view.visibleRect, "hidden", view.isHiddenOrHasHiddenAncestor, "marker", marker)
      for (name, theme) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        host.appearance = NSAppearance(named: theme)
        host.effectiveAppearance.performAsCurrentDrawingAppearance { snapshot(pane, "analysis-sql-" + name, folder) }
      }
      precondition(view.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: marker,
        effectiveRange: nil) != nil)
      let longSQL = String(repeating: "SELECT 42;\n", count: 7000)
      view.showSQL(longSQL, lite: true)
      view.viewWillDraw()
      view.display()
      precondition(view.string == longSQL && view.layoutManager?.temporaryAttribute(.foregroundColor,
        atCharacterIndex: 0, effectiveRange: nil) == nil)
      print("QA: preview highlight, plain text fallback and delayed CREATE OK")
    }
  }
#endif
