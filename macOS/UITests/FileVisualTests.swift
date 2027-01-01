#if SQLPIER_UI_TESTS
  import AppKit
  extension App {
    /// Only the unshared, in-memory demo. Exercise actual file IO using a new
    /// private directory and inspect the generated draft without running it.
    func checkDataFiles(
      _ w: MainWindow, _ folder: String, tab: QueryPane, done: @escaping () -> Void
    ) {
      guard let ws = w.active, ws.current === tab, tab.profile.str("id") == "demo", tab.pages > 1
      else { exit(218) }
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
      try! FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
      let csv = home.appendingPathComponent("orders.csv")
      let json = home.appendingPathComponent("selected.json")
      let job = tab.job
      func check(_ phase: Int, _ n: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
          guard n < 92 else {
            print(
              "QA: file timeout", phase, tab.exportSheet?.message.stringValue ?? "",
              w.importSheet?.message.stringValue ?? "")
            exit(219)
          }
          func retry() { check(phase, n + 1) }
          switch phase {
          case 0:
            tab.grid.selectRowIndexes([0, 1], byExtendingSelection: false)
            tab.grid.cellColumns = [1]
            precondition(tab.baseTableMetadata && tab.typedPage)
            let original = tab.fields
            tab.fields = []
            let narrow = ExportSheet(tab)
            for format in [ResultFormat.html, .xml] {
              let specific = ExportSheet(tab, selected: format)
              precondition(
                specific.format.selectedSegment == ResultFormat.allCases.firstIndex(of: format))
              precondition(specific.included == narrow.included)
            }
            let sqlIndex = ResultFormat.allCases.firstIndex(of: .sql)!
            precondition(!narrow.format.isEnabled(forSegment: sqlIndex))
            tab.fields = original
            narrow.receivedFields(tab)
            precondition(narrow.format.isEnabled(forSegment: sqlIndex))
            precondition(narrow.included == [1])
            narrow.target.stringValue = "t "
            precondition(narrow.settings().target == "`t `")
            tab.grid.cellColumns = IndexSet(integersIn: 1...3)
            tab.exportRows()
          case 1:
            guard let sheet = tab.exportSheet, sheet.panel.sheetParent != nil else { return retry() }
            sheet.root.layoutSubtreeIfNeeded()
            guard let first = sheet.columns.view(atColumn: 0, row: 0, makeIfNecessary: false) as? NSButton
            else { return retry() }
            func checkbox(_ button: NSButton) -> NSRect {
              let image = button.cell!.imageRect(forBounds: button.bounds)
              return button.convert(image, to: sheet.root)
            }
            let all = checkbox(sheet.all), column = checkbox(first)
            guard !all.isEmpty, !column.isEmpty, abs(all.minX - column.minX) <= 1 else {
              print("QA: export checkbox frames", all, column)
              exit(219)
            }
            precondition(
              sheet.included == tab.grid.cellColumns && sheet.scope.indexOfSelectedItem == 1)
            sheet.format.selectedSegment = ResultFormat.allCases.firstIndex(of: .json)!
            sheet.update()
            sheet.save(to: json)
          case 2:
            guard let sheet = tab.exportSheet, sheet.transfer == nil else { return retry() }
            let first = try! JSONSerialization.jsonObject(with: Data(contentsOf: json)) as! Object
            precondition(
              sheet.savedRows == 2 && first.rows.count == 2
                && first.columns == ["customer", "region", "amount"])
            sheet.toggleAll()
            sheet.format.selectedSegment = 0
            sheet.scope.selectItem(at: 2)
            sheet.update()
            precondition(sheet.included == IndexSet(tab.cols.indices))
            self.snapshot(sheet.root, "export", folder)
            sheet.save(to: csv)
          case 3:
            guard let sheet = tab.exportSheet, sheet.transfer == nil else { return retry() }
            let result = try! SQL.csv(String(contentsOf: csv, encoding: .utf8))
            precondition(sheet.savedRows == tab.resultRows && result.count == tab.resultRows + 1)
            precondition(result[1][2] == "Hong Kong")
            sheet.close()
          case 4:
            guard tab.exportSheet == nil && w.window?.attachedSheet == nil else { return retry() }
            w.openImport(csv)
          case 5:
            guard let sheet = w.importSheet, sheet.inputs != nil, !sheet.targets.isEmpty else {
              return retry()
            }
            if sheet.tableName != "orders" {
              sheet.target.stringValue = "orders"
              sheet.loadTarget()
              return retry()
            }
            if sheet.skip.stringValue == "0" {
              sheet.skip.stringValue = "-1"
              sheet.controlTextDidChange(
                .init(name: NSControl.textDidChangeNotification, object: sheet.skip))
              precondition(sheet.inputs == nil && !sheet.open.isEnabled)
              sheet.skip.stringValue = "00"
              sheet.controlTextDidChange(
                .init(name: NSControl.textDidChangeNotification, object: sheet.skip))
              return retry()
            }
            precondition(sheet.inputs?.rows.count == tab.resultRows)
            precondition(sheet.mapping == [0, 1, 2, 3, 4, 5] && sheet.open.isEnabled)
            sheet.skip.stringValue = "0"
            let picker = NSPopUpButton()
            picker.tag = 2
            picker.addItems(withTitles: ["skip", "id", "customer"])
            picker.selectItem(at: 2)
            sheet.chooseColumn(picker)
            precondition(!sheet.open.isEnabled)
            sheet.matchNames()
            picker.tag = 0
            picker.selectItem(at: 0)
            sheet.chooseColumn(picker)
            precondition(sheet.open.isEnabled && sheet.mapping.first! == nil)
            self.snapshot(sheet.root, "import", folder)
            sheet.panel.appearance = NSAppearance(named: .darkAqua)
            sheet.mode.selectedSegment = 1
            sheet.update()
            self.snapshot(sheet.root, "import-data", folder)
            sheet.nulls.selectItem(at: 1)
            sheet.parse()
          case 6:
            guard let sheet = w.importSheet, sheet.inputs != nil else { return retry() }
            precondition(
              sheet.mapping == [nil, 1, 2, 3, 4, 5] && sheet.open.isEnabled
                && sheet.mode.selectedSegment == 1)
            sheet.headerRow.state = .off
            sheet.parse()
          case 7:
            guard let sheet = w.importSheet, sheet.inputs != nil else { return retry() }
            precondition(
              sheet.mode.selectedSegment == 0 && !sheet.open.isEnabled
                && sheet.mapping.allSatisfy { $0 == nil })
            sheet.headerRow.state = .on
            sheet.nulls.selectItem(at: 0)
            sheet.parse()
          case 8:
            guard let sheet = w.importSheet, sheet.inputs != nil else { return retry() }
            precondition(sheet.mapping == [nil, 1, 2, 3, 4, 5] && sheet.open.isEnabled)
            sheet.mode.selectedSegment = 1
            sheet.forceReload()
            precondition(!sheet.open.isEnabled && sheet.targets.isEmpty)
          case 9:
            guard let sheet = w.importSheet, !sheet.targets.isEmpty else { return retry() }
            precondition(
              sheet.mode.selectedSegment == 1 && sheet.mapping == [nil, 1, 2, 3, 4, 5]
                && sheet.open.isEnabled)
            sheet.draft()
          case 10:
            guard let draft = ws.current, draft !== tab, w.window?.attachedSheet == nil else {
              return retry()
            }
            precondition(draft.caption == L("file.importPreview"))
            precondition(
              draft.changed && draft.job.isEmpty && !draft.running && draft.history.isEmpty)
            precondition(
              draft.editor.string.hasPrefix("INSERT INTO `main`.`orders` (`customer`, `region`"))
            precondition(draft.editor.string.contains("'Hong Kong'") && tab.job == job)
            draft.changed = false
            ws.closeCurrent()
            precondition(ws.current === tab && tab.job == job)
            tab.grid.deselectAll(nil)
            tab.grid.clearBlock()
            try! FileManager.default.removeItem(at: csv)
            try! FileManager.default.removeItem(at: json)
            try! FileManager.default.removeItem(at: home)
            print(
              "QA: selected JSON, full cached CSV, duplicate mapping, skip key, import preview, draft only OK"
            )
            done()
            return
          default: exit(220)
          }
          check(phase + 1)
        }
      }
      check(0)
    }
  }
#endif
