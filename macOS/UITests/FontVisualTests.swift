#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkFonts(_ folder: String) {
      guard let win = settings.window, let ws = windows.first?.active, let tab = ws.current else {
        exit(230)
      }
      let original = Preferences.fonts
      let text = tab.editor.string
      let selected = tab.editor.selectedRanges
      let changed = tab.changed
      let rows = tab.grid.selectedRowIndexes
      let active = ws.selectedDB
      let expanded = active.map { ws.tree.isItemExpanded($0) }
      let stored = TextRole.allCases.map { Preferences.storage.string(forKey: $0.familyKey) }
      let sizes = TextRole.allCases.map { Preferences.storage.integer(forKey: $0.sizeKey) }
      let originalSize = win.contentView!.bounds.size
      settings.display(5)
      precondition(settings.fontControls.count == 3)
      let section = settings.fontControls[.sql]!
      win.contentView?.layoutSubtreeIfNeeded()
      section.family.performClick(nil)
      guard let panel = section.picker, let pop = panel.contentViewController as? FontPicker,
        pop.view.window != nil
      else { exit(231) }
      precondition(pop.matches.first == "" && pop.matches.contains("Menlo"))
      pop.search.stringValue = "xyzzy 728 no family"
      pop.filter()
      precondition(pop.matches.isEmpty && !pop.empty.isHidden)
      pop.search.stringValue = "Mono"
      pop.filter()
      pop.view.layoutSubtreeIfNeeded()
      self.snapshot(pop.view, "font-picker", folder)
      pop.search.stringValue = "mEn"
      pop.filter()
      precondition(pop.matches.contains("Menlo"))
      pop.table.selectRowIndexes(
        [pop.matches.firstIndex(of: "Menlo")!], byExtendingSelection: false)
      pop.view.layoutSubtreeIfNeeded()
      precondition(
        pop.table.view(atColumn: 0, row: pop.table.selectedRow, makeIfNecessary: true) != nil)
      pop.accept()
      precondition(TextRole.sql.style.family == "Menlo" && tab.editor.font?.familyName == "Menlo")
      precondition(settings.fontControls[.sql] === section)
      for (role, n) in [(TextRole.sql, 16), (.result, 15), (.browser, 14)] {
        let control = settings.fontControls[role]!
        control.points.selectItem(at: n - role.sizes.lowerBound)
        control.resizeFont()
        precondition(role.style.size == n)
        precondition(settings.fontControls[role] === control)
      }
      for workspace in windows.flatMap(\.workspaces) {
        precondition(workspace.tree.rowHeight >= Preferences.treeHeight)
        for q in workspace.tabs {
          precondition(q.editor.font?.familyName == "Menlo" && q.editor.font?.pointSize == 16)
          precondition((q.editor.typingAttributes[.font] as? NSFont)?.pointSize == 16)
          precondition(q.grid.rowHeight >= Preferences.gridHeight)
        }
      }
      precondition(
        tab.editor.string == text && tab.editor.selectedRanges == selected && tab.changed == changed
      )
      precondition(rows == tab.grid.selectedRowIndexes && active === ws.selectedDB)
      precondition(expanded == active.map { ws.tree.isItemExpanded($0) })
      self.snapshot(settings.root, "fonts", folder)
      win.appearance = NSAppearance(named: .darkAqua)
      win.setContentSize(NSSize(width: 840, height: 504))
      for role in TextRole.allCases {
        let control = settings.fontControls[role]!
        control.points.selectItem(at: control.points.numberOfItems - 1)
        control.resizeFont()
        precondition(role.style.size == role.sizes.upperBound)
        control.layoutSubtreeIfNeeded()
        precondition(control.family.frame.maxX < control.points.frame.minX)
        precondition(control.family.frame.midY == control.points.frame.midY)
        precondition(control.points.frame.maxX <= control.bounds.width)
      }
      precondition(tab.grid.rowHeight >= TextRole.result.style.lineHeight)
      precondition(ws.tree.rowHeight >= TextRole.browser.style.lineHeight)
      self.snapshot(settings.root, "fonts-dark", folder)
      settings.display(1)
      precondition(settings.fontControls.isEmpty)
      let sample = settings.previewScroll?.documentView as? Editor
      precondition(sample?.string == L("settings.sqlSample"))
      precondition(sample?.font?.pointSize == TextRole.sql.font.pointSize)
      precondition(sample?.font?.familyName == "Menlo")
      settings.display(2)
      precondition(settings.fontControls.isEmpty)
      let table = settings.previewScroll?.documentView as? NSTableView
      precondition(table?.rowHeight == Preferences.gridHeight)
      settings.display(5)
      precondition(settings.fontControls.count == TextRole.allCases.count)
      precondition(settings.fontControls[.sql]?.family.title == "Menlo")
      precondition(settings.fontControls[.result]?.points.title == "24 pt")
      settings.resetFonts()
      precondition(
        TextRole.allCases.allSatisfy { $0.style.family.isEmpty && $0.style.size == $0.defaultSize })
      Preferences.fonts = original
      Preferences.refresh()
      win.appearance = NSAppearance(named: .aqua)
      win.setContentSize(originalSize)
      precondition(
        stored == TextRole.allCases.map { Preferences.storage.string(forKey: $0.familyKey) })
      precondition(
        sizes == TextRole.allCases.map { Preferences.storage.integer(forKey: $0.sizeKey) })
      print(
        "QA: font search, SQL typing, results and tree sizing, drafts, selection, dark layout, reset, unchanged user defaults OK"
      )
    }
  }
#endif
