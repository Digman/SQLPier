#if SQLPIER_UI_TESTS
  import AppKit

  extension App {
    func checkNoticeType(_ alert: CompactAlert) {
      let labels = alert.root.subviews.compactMap { $0 as? DesignRows }.flatMap {
        $0.subviews.compactMap { $0 as? NSTextField }
      }
      let icon = alert.root.subviews.compactMap { $0 as? NSImageView }.first
      precondition(labels.map { $0.font?.pointSize } == [13, 12])
      precondition(icon?.frame.width == 40 && icon?.frame.height == 40)
      precondition(labels[0].frame.maxY + 4 == labels[1].frame.minY)
      precondition(
        labels[1].convert(labels[1].bounds, to: alert.root).minY > alert.primary.frame.maxY)
      for button in [alert.primary, alert.cancel] {
        precondition(button.font?.pointSize == 12 && button.controlSize == .regular)
        precondition(button.frame.width >= button.intrinsicContentSize.width)
      }
      precondition(alert.panel.defaultButtonCell === alert.cancel.cell)
      print("QA: notice", alert.root.frame.size, "title 13, body 12, actions 12, icon 40")
    }

    func checkShortcutRows(_ keyboard: KeyboardPane) {
      keyboard.root.layoutSubtreeIfNeeded()
      guard
        let table = keyboard.root.subviews.compactMap({
          ($0 as? NSScrollView)?.documentView as? NSTableView
        }).first,
        table.numberOfColumns == 4, table.selectedRow >= 0
      else { exit(227) }
      let first = table.selectedRow
      for row in first..<min(first + 3, table.numberOfRows) {
        precondition(table.rowView(atRow: row, makeIfNecessary: true) is CellRow)
        let center = table.rect(ofRow: row).midY
        for i in 0..<table.numberOfColumns {
          guard
            let cell = table.view(atColumn: i, row: row, makeIfNecessary: true) as? NSTableCellView,
            let label = cell.textField
          else { exit(228) }
          cell.layoutSubtreeIfNeeded()
          precondition(abs(label.convert(label.bounds, to: table).midY - center) <= 0.5)
        }
      }
      checkDialogActions(keyboard.root, "keyboard")
    }

    func checkFieldActions(_ viewer: FieldSheet) {
      let size = viewer.root.bounds.size
      defer {
        viewer.panel.setContentSize(size)
        viewer.layout()
      }
      for width in [viewer.panel.contentMinSize.width, size.width] {
        viewer.panel.setContentSize(.init(width: width, height: size.height))
        viewer.layout()
        let mark = viewer.search.superview!.subviews.compactMap { $0 as? NSTextField }.first {
          $0.alignment == .right && !$0.isEditable
        }!
        precondition(mark.frame.height == ceil(mark.intrinsicContentSize.height))
        precondition(abs(mark.frame.midY - viewer.search.frame.midY) <= 0.5)
        precondition(mark.frame.maxX + DialogActions.gap <= viewer.search.frame.minX)
        precondition(viewer.up.frame.midY == viewer.search.frame.midY && viewer.down.frame.midY == viewer.up.frame.midY)
        let labels = viewer.previous.superview!.subviews.compactMap { $0 as? NSTextField }.filter {
          !$0.isEditable && !$0.isHidden
        }
        precondition(labels.count >= 2)
        for text in labels {
          precondition(text.frame.height == ceil(text.intrinsicContentSize.height))
          precondition(abs(text.frame.midY - viewer.previous.frame.midY) <= 0.5)
        }
        let left = [viewer.open, viewer.save].filter { !$0.isHidden }
        let right = [viewer.copy, viewer.close, viewer.apply].filter { !$0.isHidden }
        let center: [NSView] = [viewer.modes, viewer.options, viewer.nullButton]
        let visible = center.filter { !$0.isHidden }
        precondition(left.first!.frame.minX == DialogActions.inset)
        precondition(right.last!.frame.maxX == width - DialogActions.inset)
        precondition(visible.first!.frame.minX >= left.last!.frame.maxX + DialogActions.gap)
        precondition(visible.last!.frame.maxX + DialogActions.gap <= right.first!.frame.minX)
        for (a, b) in zip(visible, visible.dropFirst()) {
          precondition(b.frame.minX - a.frame.maxX >= DialogActions.iconGap)
        }
        precondition(viewer.modes.frame.width >= 228)
        checkDialogActions(viewer.root, "viewer")
      }
    }

    /// Inspect live NSButton frames after AppKit has applied the final layout.
    func checkDialogActions(_ view: NSView, _ name: String) {
      let dialogs: Set<String> = [
        "viewer", "keyboard", "structure", "ddl", "inline-column", "designer", "index",
        "index-mysql",
        "form-light", "form-dark", "confirm", "confirm-dark", "disconnect", "disconnect-dark",
        "connect-mysql", "connect-error",
        "connections-edit", "compare-light", "compare-ddl", "data-compare", "library", "import",
        "export", "row-editor", "row-sql-review", "row-insert-review",
        "layout-table-conditions-1120-light", "snippets-light", "snippets-dark",
      ]
      guard dialogs.contains(name) else { return }
      precondition(
        DialogActions.inset == 16 && DialogActions.gap == 8 && DialogActions.iconGap == 4)
      var checked = 0
      func inspect(_ container: NSView) {
        let buttons = container.subviews.compactMap { $0 as? NSButton }.filter {
          guard !($0 is NSPopUpButton), !$0.isHidden, !$0.title.isEmpty, $0.frame.width >= 60 else {
            return false
          }
          let frame = $0.convert($0.bounds, to: view)
          return frame.minY >= 0 && frame.minY < 21 && frame.height >= 30 && frame.height <= 38
        }.sorted { $0.frame.minX < $1.frame.minX }
        if buttons.count > 1 || (name == "compare-ddl" && buttons.count == 1) {
          let frames = buttons.map(\.frame)
          print(
            "QA actions", name,
            frames.map { "\(Int($0.minX))–\(Int($0.maxX))" }.joined(separator: " "))
          precondition(frames.first!.minX >= DialogActions.inset)
          precondition(frames.last!.maxX <= container.bounds.width - DialogActions.inset)
          if name == "compare-ddl" {
            precondition(frames.last!.maxX == container.bounds.width - DialogActions.inset)
          }
          for (a, b) in zip(frames, frames.dropFirst()) {
            precondition(a.midY == b.midY && b.minX - a.maxX >= DialogActions.gap)
          }
          checked += 1
        }
        for panel in container.subviews where panel is Panel && !panel.isHidden {
          inspect(panel)
        }
      }
      inspect(view)
      if checked == 0 {
        print("Missing action row", name)
        exit(229)
      }
    }
  }
#endif
