import AppKit

extension QueryPane {
  func viewMenu() -> NSMenu {
    let menu = NSMenu()
    for (key, icon, text) in [
      ("classic.grid", "tablecells", false), ("classic.text", "text.alignleft", true),
    ] {
      menu.entry(key, icon) { [weak self] in self?.changeView(text) }
      menu.items.last?.state = textMode == text ? .on : .off
    }
    menu.requireTarget { [weak self] in
      guard let self else { return false }
      return self.workspace?.current === self && self.mode.isEmpty
        && self.window?.attachedSheet == nil
    }
    return menu
  }

  func outputActions() -> NSMenu {
    guard mode.isEmpty else { return outputMenu(mode) }
    let menu = outputMenu("", index: set)
    menu.divide()
    let selected = grid.selectedRow >= 0
    menu.entry("ui.copy_selection", "doc.on.doc", canUseGrid && selected) { [weak self] in
      self?.copyRows()
    }
    menu.entry("ui.inspect_field", "sidebar.right", canUseGrid && selected) { [weak self] in
      self?.inspect()
    }
    menu.entry("ui.edit_rows", "pencil", canUseGrid && !sessionLost) { [weak self] in
      self?.editRows()
    }
    let version = gridVersion
    menu.requireTarget { [weak self] in
      guard let self, self.workspace?.current === self else { return false }
      return self.mode.isEmpty && self.gridVersion == version && self.window?.attachedSheet == nil
    }
    return menu
  }

  func present(_ menu: NSMenu, under anchor: NSView) {
    menu.popUp(
      positioning: nil, at: NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.height + 2 : -2),
      in: anchor)
  }

  /// Probe the saved connection only. A fresh editor has a different session ID
  /// and must not acquire the previous transaction or replay its SQL.
  func recoverSession() {
    guard sessionLost, !running, !pendingStart, !closedSession, !reconnecting,
      let ws = workspace, ws.current === self, ws.owner?.active === ws
    else { return }
    reconnecting = true
    reconnect.isEnabled = false
    lostMessage.stringValue = L("ui.connecting")
    let currentGeneration = generation
    RPC.send([
      "op": "query", "id": profile.str("id"), "revision": profile.num("revision"),
      "sql": "SELECT 1",
    ]) { [weak self, weak ws] result in
      guard let self, let ws, self.generation == currentGeneration else { return }
      self.reconnecting = false
      self.reconnect.isEnabled = true
      self.lostMessage.stringValue = self.lostCaption
      self.lostMessage.toolTip = self.message
      switch result {
      case .failure(let error):
        self.lostMessage.stringValue = connectionError(error)
        self.lostMessage.toolTip = self.lostMessage.stringValue
      case .success:
        guard ws.current === self, ws.owner?.active === ws, self.sessionLost,
          ws.window?.attachedSheet == nil, SQL.sameName(ws.database, self.dbName)
        else { return }
        let selected = self.editor.selectedRange()
        let sql = self.editor.string
        ws.newTab(sql: sql, title: L("layout.draft", ["name": self.caption]), draft: !sql.isEmpty)
        ws.current?.editor.setSelectedRange(selected)
        ws.current?.editor.scrollRangeToVisible(selected)
      }
    }
  }

  var lostCaption: String {
    L(rows.isEmpty ? "layout.lostDraft" : "layout.lostWithRows")
  }

  func layoutLossNotice() {
    let height: CGFloat = sessionLost ? 34 : 0
    let width = top.bounds.width
    lostBar.isHidden = !sessionLost
    lostBar.box(0, top.bounds.height - height, width, height)
    lostIcon.box(12, 9, 16, 16)
    let buttonWidth = max(92, reconnect.intrinsicContentSize.width)
    reconnect.box(width - buttonWidth - 6, 3, buttonWidth, 28)
    lostMessage.box(36, 7, width - buttonWidth - 48, 19)
    tip.isHidden = !Preferences.hints || sessionLost || editor.textStorage?.length != 0
    tip.box(12, 7, top.bounds.width - 24, 18)
    textBox.box(
      0, tip.isHidden ? 0 : 30, width, top.bounds.height - height - (tip.isHidden ? 0 : 30))
  }
}
