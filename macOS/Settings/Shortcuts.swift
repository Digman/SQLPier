import AppKit

struct Chord: Codable, Hashable {
  let key: String, mask: UInt
  typealias Flags = NSEvent.ModifierFlags
  var flags: Flags { Flags(rawValue: mask) }
  init(_ key: String, _ flags: Flags) {
    self.key = key.lowercased()
    var modifiers = flags.intersection([.command, .control, .option, .shift])
    if key != key.lowercased() { modifiers.insert(.shift) }
    mask = modifiers.rawValue
  }
  init(_ item: NSMenuItem) { self.init(item.keyEquivalent, item.keyEquivalentModifierMask) }
  init(_ event: NSEvent) {
    self.init(
      event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers ?? "",
      event.modifierFlags)
  }
  static func function(_ number: Int, _ flags: Flags = []) -> Chord {
    Chord(String(Unicode.Scalar(0xF703 + number)!), flags)
  }
  var functionNumber: Int? {
    guard key.unicodeScalars.count == 1, let value = key.unicodeScalars.first?.value,
      (0xF704...0xF717).contains(value)
    else { return nil }
    return Int(value) - 0xF703
  }
  var valid: Bool {
    if functionNumber != nil { return true }
    guard key.count == 1, !flags.intersection([.command, .control]).isEmpty,
      ![" ", "\u{1b}", "\t", "\u{7f}"].contains(key)
    else { return false }
    if flags.contains(.command) && ["q", "h", "m", "`"].contains(key) { return false }
    return key == "\r" || (key.unicodeScalars.first.map { (33...126).contains($0.value) } ?? false)
  }
  var label: String {
    guard !key.isEmpty else { return "" }
    let prefix = [(Flags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")].filter {
      flags.contains($0.0)
    }.map { $0.1 }.joined()
    return prefix + (functionNumber.map { "F\($0)" } ?? (key == "\r" ? "↩" : key.uppercased()))
  }
}

final class Shortcuts {
  static let shared = Shortcuts()
  static let run = "ui.run_selection_or_current"
  static let clear = Chord("", [])
  private let legacy: [String: [Chord]] = [
    "ui.run_selection_or_current": [Chord("\r", .command), .function(9)],
    "ui.run_all_2": [Chord("\r", [.command, .shift]), .function(9, .control)],
    "menu.formatCurrent": [.function(12)], "menu.formatSelection": [.function(12, .control)],
    "menu.formatAll": [.function(12, .shift)], "menu.next": [.function(3)],
    "ui.create_table": [.function(4)], "menu.alterTable": [.function(6)],
    "menu.renameTable": [.function(2)],
    "ui.relations": [.function(10)], "menu.rename": [.function(2, .option)],
    "menu.stickyTab": [.function(11, .control)],
    "ui.indexes": [.function(7)], "ui.browse": [.function(8)], "ui.refresh": [.function(5)],
  ]
  private var items = [String: CommandItem](), original = [String: Chord]()
  private var overrides = [String: Chord](), reserved = [Chord: String]()
  private var alternates = [Chord: String]()
  private(set) var ids = [String]()
  private let storageKey = "keyboardBindings.v1"
  private var preview: Bool { previewFolder != nil }

  func register(_ id: String, _ item: CommandItem) {
    item.identifier = NSUserInterfaceItemIdentifier(id)
    guard items[id] == nil else { return }
    items[id] = item
    original[id] = Chord(item)
    ids.append(id)
  }
  func install(_ menu: NSMenu) {
    let editable = Set(items.values.map { ObjectIdentifier($0) })
    func walk(_ m: NSMenu) {
      for item in m.items {
        if let child = item.submenu {
          walk(child)
        } else if !item.keyEquivalent.isEmpty && !editable.contains(ObjectIdentifier(item)) {
          reserved[Chord(item)] = item.title
        }
      }
    }
    walk(menu)
    if !preview, let data = Preferences.storage.data(forKey: storageKey),
      let saved = try? JSONDecoder().decode([String: Chord].self, from: data)
    {
      var used = Set(reserved.keys)
      for id in ids {
        guard let value = saved[id] else { continue }
        if value == Self.clear || (value.valid && used.insert(value).inserted) {
          overrides[id] = value
        }
      }
    }
    rebuild()
  }
  /// Honor existing explicit assignments first, even if a newer release
  /// introduces a default with the same chord. No duplicate live dispatch.
  private func rebuild() {
    alternates.removeAll()
    var used = Set(reserved.keys).union(overrides.values)
    for id in ids {
      guard let item = items[id], let standard = original[id] else { continue }
      let chord = overrides[id] ?? (used.insert(standard).inserted ? standard : Self.clear)
      // AppKit compares shifted letters to the uppercase event characters.
      item.keyEquivalent = chord.flags.contains(.shift) ? chord.key.uppercased() : chord.key
      item.keyEquivalentModifierMask = chord.flags
    }
    for id in ids where overrides[id] == nil {
      for key in legacy[id] ?? [] where used.insert(key).inserted { alternates[key] = id }
    }
  }

  func category(_ id: String) -> String {
    guard let menu = items[id]?.menu else { return "" }
    return menu.title
  }
  func command(_ id: String) -> String { items[id]?.title ?? id }
  func title(_ id: String) -> String { category(id) + "  ›  " + command(id) }
  func custom(_ id: String) -> Bool { overrides[id] != nil }
  func primary(_ id: String) -> String { items[id].map { Chord($0).label } ?? "" }
  func standard(_ id: String) -> String { original[id]?.label ?? "" }
  func other(_ id: String) -> [String] {
    if !custom(id), let prefix = id.split(separator: ".").first,
      let kind = StoredObject.Kind(rawValue: String(prefix))
    {
      return ["menu.renameTable", "menu.alterTable"].compactMap { base in
        guard Self.contextCommand(base, kind: kind) == id, let value = legacy[base]?.first,
          alternates[value] == base
        else { return nil }
        return value.label
      }
    }
    return (legacy[id] ?? []).filter { alternates[$0] == id }.map(\.label)
  }
  func label(_ id: String) -> String {
    let keys = ([primary(id)] + other(id)).filter { !$0.isEmpty }
    return keys.isEmpty ? L("keys.none") : keys.joined(separator: "   /   ")
  }
  var tips: String {
    [Self.run, "ui.run_all_2", "ui.refresh", "ui.complete", "ui.format"].compactMap { id in
      let key = primary(id)
      return key.isEmpty ? nil : command(id) + "  " + key
    }.joined(separator: "     ·     ")
  }
  var aliases: [String] {
    ids.flatMap { id in other(id).map { $0 + "    " + title(id) } }
  }
  func owner(of value: Chord) -> String? {
    if value.key.isEmpty { return nil }
    return alternates[value] ?? ids.first { id in items[id].map { Chord($0) == value } ?? false }
  }
  func conflict(_ id: String, _ chord: Chord) -> String? {
    guard !chord.key.isEmpty else { return nil }
    if let name = reserved[chord] { return name }
    if let match = owner(of: chord), match != id { return title(match) }
    return nil
  }
  func change(_ id: String, _ value: Chord?, all: Bool = false) -> String? {
    guard items[id] != nil || (all && value == nil) else { return L("keys.bad") }
    if all && value == nil {
      overrides.removeAll()
    } else {
      if let value, value != Self.clear && !value.valid { return L("keys.bad") }
      if let requested = value ?? original[id], let used = conflict(id, requested) {
        return L("keys.used", ["name": used])
      }
      overrides[id] = value
    }
    rebuild()
    if !preview, let data = try? JSONEncoder().encode(overrides) {
      Preferences.storage.set(data, forKey: storageKey)
    }
    for window in (NSApp.delegate as? App)?.windows ?? [] {
      window.connectionManager?.updateNewConnectionTip()
      window.nativeBar.items.first { $0.itemIdentifier.rawValue == "ui.run" }?.toolTip = tips
      for tab in window.workspaces.flatMap(\.tabs) {
        tab.tip.stringValue = tips
        tab.tip.toolTip = tips
      }
    }
    return nil
  }
  static func contextCommand(_ id: String, kind: StoredObject.Kind) -> String? {
    if id == "menu.alterTable" { return kind.rawValue + ".object.alter" }
    if id == "menu.renameTable", kind.canRename { return kind.rawValue + ".object.rename" }
    return nil
  }

  func handleAlternate(_ event: NSEvent, workspace: Workspace?) -> Bool {
    let value = Chord(event)
    guard var id = alternates[value] ?? (value.functionNumber == nil ? nil : owner(of: value))
    else { return false }
    if alternates[value] != nil && (id == "menu.alterTable" || id == "menu.renameTable"),
      let ws = workspace,
      let kind = StoredObject.Kind.allCases.first(where: { ws.selectedObject($0) != nil })
    {
      guard let target = Self.contextCommand(id, kind: kind), !custom(target) else { return false }
      id = target
    }
    guard let item = items[id] else { return false }
    if !event.isARepeat { item.invoke() }
    return true
  }
  func search(_ raw: String, filter: Int) -> [String] {
    let input = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    let typed = [
      ("command", "⌘"), ("cmd", "⌘"), ("shift", "⇧"), ("control", "⌃"), ("ctrl", "⌃"),
      ("option", "⌥"), ("alt", "⌥"), ("return", "↩"), ("enter", "↩"),
    ]
    .reduce(input) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    .replacingOccurrences(of: "+", with: "").replacingOccurrences(of: " ", with: "")
    let modifiers = "⌃⌥⇧⌘"
    let symbols = modifiers.filter { typed.contains($0) } + typed.filter { !modifiers.contains($0) }
    return ids.filter { id in
      let assigned = !primary(id).isEmpty || !other(id).isEmpty
      if filter == 1 && !assigned || filter == 2 && assigned || filter == 3 && !custom(id) {
        return false
      }
      if input.isEmpty || title(id).localizedCaseInsensitiveContains(input) { return true }
      if id.lowercased().contains(input) { return true }
      return !symbols.isEmpty
        && ([primary(id)] + other(id)).contains { $0.lowercased().contains(symbols) }
    }
  }
}
