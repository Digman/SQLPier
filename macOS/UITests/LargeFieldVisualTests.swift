#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkLargeFields(_ w: MainWindow, _ folder: String, done: @escaping () -> Void) {
      guard let ws = w.active, let original = ws.current, original.profile.str("id") == "demo"
      else {
        exit(211)
      }
      let statement = """
        WITH RECURSIVE sequence(n) AS (
          SELECT 1 UNION ALL SELECT n+1 FROM sequence WHERE n<64000
        )
        SELECT 2 AS id, group_concat(printf(
           '%06d    2026-12-23  %02d:%02d:%02d    HKG-%04d    %s    HKD %07.2f     %s',
           n,n/3600,n/60%60,n%60,n%10000, CASE n%2 WHEN 0 THEN 'Shatin   ' ELSE 'Kowloon  ' END,
           n%249+0.99, CASE n%3 WHEN 0 THEN 'Ready' ELSE 'Checked' END), char(10)) AS activity_log,
           zeroblob(4300000) AS payload,
           replace(hex(zeroblob(25000)), '00', '中文x') AS notes
        FROM sequence
        UNION ALL SELECT 1, 'short', NULL, 'plain'
        """
      ws.newTab(sql: statement)
      guard let tab = ws.current, tab !== original else { exit(212) }
      tab.runSQL(statement, origin: .editor)
      let board = NSPasteboard.withUniqueName()
      weak var preview: FieldSheet?
      weak var storage: NSTextStorage?
      let out = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString + ".bin")
      func check(_ phase: Int, _ n: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
          guard n < 95 else {
            print("Large field timeout", phase, tab.summary.stringValue.prefix(100))
            exit(213)
          }
          func retry() { check(phase, n + 1) }
          switch phase {
          case 0:
            guard tab.canUseGrid, tab.typedPage, tab.rows.count == 2 else { return retry() }
            precondition(tab.inlineLimit == 131072 && tab.rows[0][1] is DeferredCell)
            tab.tableView(tab.grid, didClick: tab.grid.tableColumns[0])
            guard let ref = tab.display[1][1] as? DeferredCell else { exit(214) }
            precondition(ref.row == 0 && ref.column == 1 && ref.bytes > 4 << 20)
            tab.filter.stringValue = "BLOB"
            tab.applyFilter()
            precondition(tab.display.isEmpty)
            tab.filter.stringValue = ""
            tab.applyFilter()
            tab.grid.selectRowIndexes([1], byExtendingSelection: false)
            tab.grid.cellColumns = [3]
            let previous = tab.summary.stringValue
            tab.copyBlock(headers: false, to: board)
            tab.copyBlock(headers: false, to: board)
            tab.grid.cellColumns = [0]
            tab.copyBlock(headers: false, to: board)
            precondition(
              tab.summary.stringValue == previous && board.string(forType: .string) == "2")
            tab.grid.cellColumns = [3]
            tab.copyBlock(headers: false, to: board)
          case 1:
            guard tab.selectionRead == nil else { return retry() }
            let expected = String(repeating: "中文x", count: 25000)
            precondition(board.string(forType: .string) == expected)
            precondition(
              (try? GridTransfer.read(board, width: 1).rows.first?.first) == .text(expected))
            board.releaseGlobally()
            tab.inspect(row: 1, column: 1)
          case 2:
            guard let viewer = tab.fieldSheet, !viewer.loading else { return retry() }
            precondition(
              viewer.text.string.hasPrefix("000001") && viewer.text.string.utf8.count == 32768)
            precondition(!viewer.text.isEditable && viewer.apply.isHidden && viewer.save.isEnabled)
            preview = viewer
            storage = viewer.text.textStorage
            precondition(storage != nil)
            viewer.panel.appearance = NSAppearance(named: .aqua)
            self.checkFieldActions(viewer)
            precondition(viewer.editor.contentView.bounds.minY == 0)
            self.snapshot(viewer.root, "large-field", folder)
            viewer.jumpToPage.stringValue = "2"
            viewer.jump()
          case 3:
            guard let viewer = tab.fieldSheet, !viewer.loading else { return retry() }
            precondition(
              !viewer.text.string.hasPrefix("000001") && viewer.text.string.utf8.count == 32768)
            viewer.show(.hex)
          case 4:
            guard let viewer = tab.fieldSheet, !viewer.loading else { return retry() }
            precondition(viewer.text.string.hasPrefix("00008000"))
            viewer.panel.appearance = NSAppearance(named: .darkAqua)
            self.snapshot(viewer.root, "large-hex", folder)
            viewer.move(1)
          case 5:
            guard let viewer = tab.fieldSheet, !viewer.loading, let stream = viewer.selection.stream
            else {
              return retry()
            }
            precondition(stream.ref.kind == .binary && stream.ref.bytes == 4_300_000)
            viewer.saveStream(stream, to: out)
          case 6:
            guard let viewer = tab.fieldSheet, !viewer.loading else { return retry() }
            guard let raw = try? Data(contentsOf: out), raw == Data(count: 4_300_000) else {
              exit(215)
            }
            try! FileManager.default.removeItem(at: out)
            viewer.move(1)
          case 7:
            guard let viewer = tab.fieldSheet, !viewer.loading else { return retry() }
            precondition(viewer.selection.stream == nil && viewer.selection.reference != nil)
            precondition(viewer.value == .text(String(repeating: "中文x", count: 25000)))
            viewer.move(-1)
            precondition(viewer.loading)
            viewer.cancel()
          case 8:
            guard w.window?.attachedSheet == nil, tab.fieldSheet == nil, preview == nil, storage == nil
            else { return retry() }
            precondition(tab.display[1][3] is DeferredCell)
            ws.closeCurrent()
            precondition(ws.current === original)
            print(
              "QA: lazy field, sorted source, repeated copy, text and hex paging, streamed original, navigation, cancellation OK"
            )
            done()
            return
          default: exit(216)
          }
          check(phase + 1)
        }
      }
      check(0)
    }
  }
#endif
