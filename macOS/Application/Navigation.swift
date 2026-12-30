import AppKit

enum FocusArea: String {
  case objects, editor, output
}

extension QueryPane {
  static let outputSections = [
    ("classic.profiler", "chart.bar"), ("ui.messages", "text.bubble"),
    ("classic.table_data", "tablecells"), ("classic.info", "info.circle"),
    ("ui.history", "clock.arrow.circlepath"),
  ]
  var outputCount: Int { max(1, resultCount) + Self.outputSections.count }

  func canSelectOutput(_ index: Int) -> Bool {
    guard acceptsEditorCommands, canSwitchOutput, workspace?.selectedPage?.paused == nil,
      !pendingStart, !running, !pageLoading, (0..<outputCount).contains(index) else {
      return false
    }
    let section = index - max(1, resultCount)
    if section >= 0,
      ["classic.table_data", "classic.info"].contains(Self.outputSections[section].0)
    {
      return workspace?.shape != nil
    }
    return true
  }

  func selectOutput(_ index: Int) {
    guard canSelectOutput(index) else { return }
    let section = index - max(1, resultCount)
    if section < 0 {
      guard showResult(index) else { return }
    } else {
      guard showSection(Self.outputSections[section].0) else { return }
    }
    workspace?.owner?.focus(.output)
  }

  var outputResponder: NSView {
    if let profilerPane, !profilerPane.isHidden { return profilerPane.responder }
    if let infoPane, infoPane.current { return infoPane.responder }
    if !gridBox.isHidden { return grid }
    if !preview.boxView.isHidden { return preview.table }
    return detail
  }
}

extension MainWindow {
  func focus(_ area: FocusArea) {
    guard let active, let tab, let window, window.attachedSheet == nil else { return }
    let responder: NSView
    switch area {
    case .objects:
      active.side.isHidden = false
      active.split.adjustSubviews()
      responder = active.tree
    case .editor:
      guard tab.acceptsEditorCommands else { active.focusPage(); return }
      tab.top.isHidden = false
      tab.divider.adjustSubviews()
      responder = tab.editor
    case .output:
      guard active.activeTool == nil else { active.focusPage(); return }
      tab.bottom.isHidden = false
      tab.divider.adjustSubviews()
      responder = tab.outputResponder
    }
    window.makeFirstResponder(responder)
  }

  /// Positions are evaluated on use so sorting or closing tabs does not
  /// change what the first eight shortcuts and the last-item shortcut mean.
  func position(_ digit: Int, connections: Bool) -> Int? {
    guard (1...9).contains(digit), window?.attachedSheet == nil else { return nil }
    let count = connections ? workspaces.count : tab?.outputCount ?? 0
    let index = digit == 9 ? count - 1 : digit - 1
    guard (0..<count).contains(index), connections || tab?.canSelectOutput(index) == true else {
      return nil
    }
    return index
  }

  func navigate(_ digit: Int, connections: Bool) {
    guard let index = position(digit, connections: connections) else { return }
    if !connections {
      tab?.selectOutput(index)
      return
    }
    let next = workspaces[index]
    if peer != nil, next === active || next === peer {
      selectFocus(next)
      focus(next.current?.top.isHidden == true ? .output : .editor)
    } else {
      activate(next)
    }
  }
}

extension App {
  func addNumberedNavigation(_ parent: NSMenu, connections: Bool) {
    let category = connections ? "nav.connection" : "nav.output"
    let title = L(category)
    let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    let menu = NSMenu(title: title)
    entry.submenu = menu
    parent.addItem(entry)
    for digit in 1...9 {
      if digit == 9 { menu.addItem(.separator()) }
      let name = digit == 9 ? L(category + "Last") : L(category + "N", ["n": String(digit)])
      let item = CommandItem(
        name,
        { [weak self] in
          self?.current?.navigate(digit, connections: connections)
        }, key: String(digit), flags: connections ? .command : [.option, .command])
      item.available = { [weak self] in
        self?.current?.position(digit, connections: connections) != nil
      }
      Shortcuts.shared.register(category + "." + String(digit), item)
      menu.addItem(item)
    }
  }
}
