import AppKit

extension QueryPane {
  var safeToRefresh: Bool {
    !running && !pendingStart && !pageLoading && !reconnecting && !closedSession && !sessionLost && !statusUnknown
      && !missingReceipt && rowCheck == nil && !gridEditing.pending && gridEditing.editor == nil
      && gridEditing.borrowed == nil && workspace?.tableWrite == nil && window?.attachedSheet == nil
      && workspace.map { SchemaStore.shared.canReuse(in: $0, tab: self) } == true
  }

  var canRefreshView: Bool {
    guard safeToRefresh, !previewLoading, let ws = workspace, ws.current === self,
      ws.activeTool == nil, ws.owner?.active === ws, ws.selectedPage?.paused == nil,
      window != nil, !bottom.isHiddenOrHasHiddenAncestor else { return false }
    switch mode {
    case "classic.table_data": return tableBar.interactiveRequest != nil
    case "classic.info": return infoPane?.current == true
    default: return false
    }
  }

  func refreshView(_ expected: String) {
    guard mode == expected, canRefreshView else { return }
    showSection(expected, refresh: true)
  }
}

extension Structure {
  var canRefreshView: Bool {
    guard let ws = workspace, let tab = destination.tab, tab.safeToRefresh, tab.workspace === ws,
      ws.tabs.contains(where: { $0 === tab }), panel.presented, panel.toolContent === root,
      panel.visibleWindow?.attachedSheet == nil, ws.window?.attachedSheet == nil,
      !panel.submitting, !panel.showingReceipt, draftCheck == nil, !loadingFields, !reading,
      !hasInlineChanges, activeCell == nil, tableNote.currentEditor() == nil, tableOptions?.dirty != true,
      ws.profile.num("revision") == profileRevision, SQL.sameName(tab.dbName, shape.database) else { return false }
    return panel.surface == nil || (ws.owner?.active === ws && ws.activeTool === panel && ws.current === tab)
  }

  @objc func refreshView() {
    guard canRefreshView else { return }
    refresh()
  }
}

extension MainWindow {
  var editorHasFocus: Bool {
    guard let window, let tab, tab.acceptsEditorCommands, window.attachedSheet == nil,
      !tab.editor.isHiddenOrHasHiddenAncestor, tab.editor.window === window else { return false }
    return window.firstResponder === tab.editor
  }

  var viewRefreshTarget: (() -> Void)? {
    guard let window, window.attachedSheet == nil, let ws = active, let tab,
      !workbench.isHidden, let focus = window.firstResponder as? NSView,
      !focus.isHiddenOrHasHiddenAncestor, (focus as? NSTextView)?.isFieldEditor != true else { return nil }
    if let panel = ws.activeTool {
      guard let content = ws.selectedPage?.content, focus === content || focus.isDescendant(of: content) else { return nil }
      return panel.viewRefreshTarget
    }
    guard tab.canRefreshView, focus === tab.bottom || focus.isDescendant(of: tab.bottom) else { return nil }
    let source = tab.mode
    return { [weak tab] in tab?.refreshView(source) }
  }
}

extension ToolPanel {
  var viewRefreshTarget: (() -> Void)? {
    if let page = controller as? ComparisonSheet { return { [weak page] in page?.load() } }
    guard let page = controller as? Structure, page.canRefreshView else { return nil }
    return { [weak page] in page?.refreshView() }
  }
}

extension App {
  var viewRefreshTarget: (() -> Void)? {
    guard !terminating, NSApp.modalWindow == nil else { return nil }
    if let current { return current.viewRefreshTarget }
    guard let panel = NSApp.keyWindow as? ToolPanel, panel.surface == nil,
      (panel.firstResponder as? NSTextView)?.isFieldEditor != true else { return nil }
    return panel.viewRefreshTarget
  }

  /// 只在主工作区和独立结构窗口接管按键。不能让被阻止的刷新回落到 AppKit 的执行菜单。
  func routeViewShortcut(_ event: NSEvent) -> Bool {
    let keys = Shortcuts.shared, chord = Chord(event)
    let refresh = keys.matches(Shortcuts.refreshView, chord)
    let run = chord == Shortcuts.contextual && keys.matches(Shortcuts.run, chord)
    guard refresh || run else { return false }
    guard let window = event.window ?? NSApp.keyWindow else { return false }
    if (window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
    if let front = current, window === front.window {
      if let view = window.firstResponder as? NSView { front.selectFocus(view) }
      if run && front.editorHasFocus && !terminating && NSApp.modalWindow == nil {
        if !event.isARepeat { keys.invoke(Shortcuts.run) }
        return true
      }
    } else if !(window === NSApp.keyWindow && ((window as? ToolPanel)?.controller is Structure
      || (window as? ToolPanel)?.controller is ComparisonSheet)) {
      return false
    }
    if refresh && !event.isARepeat { viewRefreshTarget?() }
    return true
  }
}
