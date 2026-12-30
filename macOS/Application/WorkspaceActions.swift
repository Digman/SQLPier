import AppKit

extension QueryPane {
  func viewMenu() -> NSMenu {
    let menu = NSMenu()
    let source = job, request = requestNumber
    for (key, icon, text) in [
      ("classic.grid", "tablecells", false), ("classic.text", "text.alignleft", true),
    ] {
      menu.entry(key, icon, canSwitchOutput) { [weak self] in self?.changeView(text) }
      menu.items.last?.state = textMode == text ? .on : .off
    }
    menu.requireTarget { [weak self] in
      guard let self, self.job == source, self.requestNumber == request else { return false }
      return self.workspace?.current === self && self.acceptsEditorCommands && self.mode.isEmpty
        && self.canSwitchOutput && self.window?.attachedSheet == nil
    }
    return menu
  }

  func outputActions() -> NSMenu {
    guard mode.isEmpty else { return outputMenu(mode) }
    let menu = outputMenu("", index: set)
    if logicalPages && !cols.isEmpty {
      let sizes = menu.group("browse.size")
      for size in LogicalPage.sizes {
        let item = CommandItem(L("browse.perPage", ["n": String(size)])) { [weak self] in
          self?.changePageSize(size)
        }
        item.state = pageSize == size ? .on : .off
        item.available = { [weak self] in self?.canResizeResult == true }
        sizes.addItem(item)
      }
    }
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
      guard let self, self.workspace?.current === self, self.acceptsEditorCommands else { return false }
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
    guard acceptsEditorCommands, sessionLost, !running, !pendingStart, !closedSession, !reconnecting,
      !pageLoading, !gridEditing.saving, !missingReceipt,
      let ws = workspace, ws.current === self, ws.owner?.active === ws
    else { return }
    reconnecting = true
    reconnect.isEnabled = false
    lostMessage.stringValue = L("ui.connecting")
    let currentGeneration = generation
    RPC.send([
      "op": "query", "id": profile.executionID, "revision": profile.num("revision"),
      "sql": "SELECT 1",
    ]) { [weak self, weak ws] result in
      guard let self else { return }
      self.reconnecting = false
      self.reconnect.isEnabled = true
      self.lostMessage.stringValue = self.lostCaption
      self.lostMessage.toolTip = self.message
      guard let ws, self.generation == currentGeneration, !self.closedSession else { return }
      switch result {
      case .failure(let error):
        self.lostMessage.stringValue = connectionError(error)
        self.lostMessage.toolTip = self.lostMessage.stringValue
      case .success:
        guard ws.current === self, self.acceptsEditorCommands, ws.owner?.active === ws, self.sessionLost,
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

  var showsShortcutBar: Bool {
    editor.textStorage?.length == 0 && !sessionLost && !tip.items.isEmpty && Preferences.hints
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
    tip.isHidden = !showsShortcutBar
    tip.box(12, 7, min(width - 24, tip.intrinsicContentSize.width), 18)
    textBox.box(
      0, tip.isHidden ? 0 : 30, width, top.bounds.height - height - (tip.isHidden ? 0 : 30))
  }
}
