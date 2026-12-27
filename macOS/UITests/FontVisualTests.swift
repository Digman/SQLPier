#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkFonts(_ folder: String) {
      guard let win = settings.window, let ws = windows.first?.active, let tab = ws.current else {
        exit(230)
      }
      let original = Preferences.fonts
      let originalLayout = Preferences.editorLayout
      let layoutKeys = ["editor.spacing", "editor.wrap", "editor.tabWidth", "editor.highlightLine", "showNumbers"]
      let storedLayout = layoutKeys.map { Preferences.storage.object(forKey: $0) as? NSNumber }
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
      func control<T: NSControl>(_ key: String, _ type: T.Type, in root: NSView? = nil) -> T {
        func find(_ view: NSView) -> T? {
          if view.identifier?.rawValue == key { return view as? T }
          return view.subviews.lazy.compactMap(find).first
        }
        guard let result = find(root ?? settings.root) else { preconditionFailure(key) }
        return result
      }
      let spacing = control("editor.spacing", NSPopUpButton.self)
      for value in [0, 6] {
        spacing.selectItem(at: value)
        settings.onOption(spacing)
        for workspace in windows.flatMap(\.workspaces) {
          for query in workspace.tabs {
            let editor = query.editor
            precondition(editor.defaultParagraphStyle?.lineSpacing == CGFloat(value))
            precondition((editor.typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.lineSpacing == CGFloat(value))
            if let storage = editor.textStorage, storage.length > 0 {
              let style = storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
              precondition(style?.lineSpacing == CGFloat(value))
            }
          }
        }
      }
      precondition(tab.editor.string == text && tab.editor.selectedRanges == selected && tab.changed == changed)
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
      spacing.selectItem(at: 12)
      settings.onOption(spacing)
      self.snapshot(settings.root, "fonts-dark", folder)
      settings.display(1)
      precondition(settings.fontControls.isEmpty)
      let sample = settings.previewScroll?.documentView as? Editor
      precondition(sample?.string == L("settings.sqlSample"))
      precondition(sample?.font?.pointSize == TextRole.sql.font.pointSize)
      precondition(sample?.font?.familyName == "Menlo")
      let wrap = control("editor.wrap", NSSwitch.self)
      let numbers = control("showNumbers", NSSwitch.self)
      let highlight = control("editor.highlightLine", NSSwitch.self)
      let width = control("editor.tabWidth", NSPopUpButton.self)
      width.selectItem(at: 2)
      settings.onOption(width)
      numbers.state = .off
      settings.onToggle(numbers)
      precondition(!Preferences.numbers && Preferences.editorLayout.highlightsLine)
      precondition(sample?.textContainerInset.width == 8 && tab.editor.textContainerInset.width == 8)
      highlight.state = .off
      settings.onToggle(highlight)
      numbers.state = .on
      settings.onToggle(numbers)
      // 自动换行切换不应让预览标尺覆盖上面的设置项。
      func abovePreview() -> Data {
        let root = settings.root
        let box = settings.previewScroll!
        let preview = root.convert(box.bounds, from: box)
        let region = NSRect(x: preview.minX, y: preview.maxY + 3, width: 40, height: 27)
        let pixels = root.bitmapImageRepForCachingDisplay(in: region)!
        root.cacheDisplay(in: region, to: pixels)
        return pixels.representation(using: .png, properties: [:])!
      }
      let labelPixels = abovePreview()
      wrap.state = .off
      settings.onToggle(wrap)
      precondition(abovePreview() == labelPixels, "Line numbers covered settings outside the preview")
      precondition(Preferences.numbers && !Preferences.editorLayout.highlightsLine)
      precondition(sample?.isHorizontallyResizable == true && sample?.enclosingScrollView?.rulersVisible == true)
      precondition(Preferences.editorLayout.tabWidth == 4 && tab.editor.isHorizontallyResizable)
      precondition(tab.editor.string == text && tab.editor.selectedRanges == selected && tab.changed == changed)
      snapshot(settings.root, "editor-settings-dark", folder)
      settings.resetEditorLayout()
      let previous = EditorOptions.current
      func inputPanel() -> NSView {
        settings.showEditorPreferences()
        guard let root = win.attachedSheet?.contentView else { preconditionFailure() }
        return root
      }
      func closePanel(_ button: NSButton) {
        button.performClick(nil)
        let deadline = Date(timeIntervalSinceNow: 1)
        while win.attachedSheet != nil && Date() < deadline {
          RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(win.attachedSheet == nil)
      }
      let root = inputPanel()
      let indent = control("editor.autoIndent", NSSwitch.self, in: root)
      let accept = control("editor.accept", NSPopUpButton.self, in: root)
      indent.state = .on
      accept.selectItem(at: 1)
      let buttons = root.subviews.compactMap { $0 as? NSButton }
      guard let reset = buttons.first(where: { $0.title == L("editor.resetInput") }),
        let cancel = buttons.first(where: { $0.title == L("ui.cancel") }) else { preconditionFailure() }
      precondition(reset.frame.maxX < cancel.frame.minX && indent.frame.maxY < indent.superview!.bounds.maxY)
      snapshot(root, "editor-input", folder)
      reset.performClick(nil)
      precondition(indent.state == .off && accept.indexOfSelectedItem == 0)
      indent.state = .on
      closePanel(cancel)
      precondition(EditorOptions.current == previous)
      let second = inputPanel()
      control("editor.autoIndent", NSSwitch.self, in: second).state = .on
      control("editor.accept", NSPopUpButton.self, in: second).selectItem(at: 1)
      let save = second.subviews.compactMap { $0 as? NSButton }.first { $0.title == L("ui.save") }!
      let storedInput = Preferences.storage.data(forKey: EditorOptions.storageKey)
      closePanel(save)
      precondition(EditorOptions.current.autoIndent == true && EditorOptions.current.tabOnly == true)
      precondition(Preferences.storage.data(forKey: EditorOptions.storageKey) == storedInput)
      EditorOptions.current = previous
      precondition(Preferences.editorLayout.spacing == 12 && Preferences.editorLayout.tabWidth == 0)
      precondition(Preferences.editorLayout.wraps && Preferences.editorLayout.highlightsLine)
      precondition(!tab.editor.isHorizontallyResizable && tab.editor.string == text)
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
      precondition(Preferences.editorLayout.spacing == 2)
      precondition(layoutKeys.map { Preferences.storage.object(forKey: $0) as? NSNumber } == storedLayout)
      Preferences.editorLayout = originalLayout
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
