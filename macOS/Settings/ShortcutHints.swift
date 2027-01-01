import AppKit

/// Keep the descriptive text separate from the key labels. Refresh live controls
/// on binding changes, without retaining closed windows or walking their views.
final class ShortcutHints {
  private final class Binding {
    let title: String
    let ids: [String]
    let local: [Chord]
    init(_ title: String, _ ids: [String], _ local: [Chord]) {
      self.title = title
      self.ids = ids
      self.local = local
    }
  }
  private let controls = NSMapTable<NSControl, Binding>.weakToStrongObjects()
  private let tools = NSHashTable<ToolItem>.weakObjects()
  private let editors = NSHashTable<EditorShortcutBar>.weakObjects()

  static func text(_ title: String, _ labels: [String]) -> String {
    var seen = Set<String>()
    let keys = labels.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: " / ")
    if keys.isEmpty { return title }
    if title.isEmpty { return keys }
    let inline = title + "    " + keys
    // Leave room for the native tooltip's margins and keep alternate keys together.
    let width = (inline as NSString).size(withAttributes: [.font: NSFont.toolTipsFont(ofSize: 0)]).width
    return width <= 240 && !title.contains("\n") ? inline : title + "\n" + keys
  }

  func watch(_ control: NSControl, title: String, ids: [String], local: [Chord] = []) {
    if let current = controls.object(forKey: control), current.title == title,
      current.ids == ids, current.local == local { return }
    if ids.isEmpty {
      controls.removeObject(forKey: control)
      control.showTip(Self.text(title, local.map(\.label)))
    } else {
      let binding = Binding(title, ids, local)
      controls.setObject(binding, forKey: control)
      update(control, binding)
    }
  }

  private func update(_ control: NSControl, _ binding: Binding) {
    var local = binding.local
    if let button = control as? NSButton {
      local.insert(Chord(button.keyEquivalent, button.keyEquivalentModifierMask), at: 0)
    }
    control.showTip(Shortcuts.shared.help(binding.ids, title: binding.title, local: local))
  }

  func unwatch(_ button: NSButton) {
    controls.removeObject(forKey: button)
    button.refreshLocalHint()
  }

  func navigation(_ buttons: [Button], connections: Bool) {
    let group = connections ? "nav.connection." : "nav.output."
    for (i, button) in buttons.enumerated() {
      var ids = i < 8 ? [group + String(i + 1)] : []
      if i == buttons.count - 1 { ids.append(group + "9") }
      if !ids.isEmpty { watch(button, title: button.toolTip ?? button.title, ids: ids) }
    }
  }

  func watch(_ item: ToolItem) {
    tools.add(item)
    update(item)
  }

  func update(_ item: ToolItem) {
    let key = item.itemIdentifier.rawValue
    let id = key == "ui.history" ? "ui.query_history" : key
    let title = item.actionTitle
    let tip = Shortcuts.shared.help([id], title: title)
    item.toolTip = tip
    if let button = item.view as? ToolButton {
      button.setAccessibilityLabel(title)
      button.showTip(tip)
    }
  }

  func watch(_ bar: EditorShortcutBar) {
    editors.add(bar)
    bar.update(Shortcuts.shared.tips)
  }

  func refresh() {
    let items = Shortcuts.shared.tips
    for bar in editors.allObjects { bar.update(items) }
    for case let control as NSControl in controls.keyEnumerator() {
      guard let binding = controls.object(forKey: control) else { continue }
      update(control, binding)
    }
    for item in tools.allObjects { update(item) }
  }
}

extension NSMenuItem {
  func useHint(
    _ key: String, _ flags: NSEvent.ModifierFlags, title: String? = nil, additional: [Chord] = []
  ) {
    keyEquivalent = key
    keyEquivalentModifierMask = flags
    toolTip = ShortcutHints.text(title ?? self.title, [Chord(key, flags).label] + additional.map(\.label))
  }
}

extension NSControl {
  func showTip(_ text: String) {
    if toolTip != text { toolTip = text }
    setAccessibilityHelp(text)
  }

  func localHint(_ chords: Chord..., title: String? = nil) {
    showTip(ShortcutHints.text(title ?? accessibilityLabel() ?? "", chords.map(\.label)))
  }
}

extension NSButton {
  /// Buttons in a sheet own their Return/Escape bindings independently of
  /// the main menu. Replacing or clearing a binding must remove the old hint.
  func useLocalKey(_ key: String, _ flags: NSEvent.ModifierFlags = []) {
    keyEquivalent = key
    keyEquivalentModifierMask = flags
    refreshLocalHint()
  }

  func refreshLocalHint(_ additional: Chord...) {
    let description = title.isEmpty ? (accessibilityLabel() ?? "") : title
    let keys = [Chord(keyEquivalent, keyEquivalentModifierMask)] + additional
    showTip(ShortcutHints.text(description, keys.map(\.label)))
  }
}
