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
    // On some layouts removing .function maps every F-key to the same U+0010.
    let base = event.charactersIgnoringModifiers ?? ""
    let physical = Chord(base, event.modifierFlags)
    if physical.functionNumber != nil {
      self = physical
    } else {
      self.init(event.characters(byApplyingModifiers: []) ?? base, event.modifierFlags)
    }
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
    switch key {
    case "\r": return prefix + "↩"
    case "\u{1b}": return prefix + "⎋"
    case " ": return prefix + "␣"
    case "\u{f700}": return prefix + "↑"
    case "\u{f701}": return prefix + "↓"
    default: return prefix + (functionNumber.map { "F\($0)" } ?? key.uppercased())
    }
  }
}

final class Shortcuts {
  static let shared = Shortcuts()
  static let run = "ui.run_selection_or_current"
  static let refreshView = "ui.refreshView"
  static let contextual = Chord("r", .command)
  static let clear = Chord("", [])
  private let legacy: [String: [Chord]] = [
    "ui.run_selection_or_current": [Chord("\r", .command), .function(9)],
    "ui.run_all_2": [Chord("\r", [.command, .shift]), .function(9, .control)],
    "ui.complete": [Chord(" ", .control)],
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
  private weak var mainMenu: NSMenu?
  let hints = ShortcutHints()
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
  static func decodeBindings(_ data: Data) -> [String: Chord] {
    guard var saved = try? JSONDecoder().decode([String: Chord].self, from: data) else { return [:] }
    for (key, prior) in [
      ("ui.query_favorites", "menu.organize"), ("structure.open", "ui.columns"),
      ("structure.show", "ui.definition"),
    ] where saved[key] == nil {
      saved[key] = saved[prior]
    }
    return saved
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
    mainMenu = menu
    walk(menu)
    if !preview, let data = Preferences.storage.data(forKey: storageKey) {
      let saved = Self.decodeBindings(data)
      var used = Set(reserved.keys)
      for id in ids {
        guard let value = saved[id] else { continue }
        if id == Self.refreshView && value == Self.contextual { continue }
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
      let chord: Chord
      if id == Self.refreshView && (overrides[id] ?? standard) == Self.contextual,
        let run = items[Self.run], Chord(run) == Self.contextual {
        // 仅这两个互斥焦点共享默认键。其余显式绑定和保留键仍然独占。
        chord = Self.contextual
      } else { chord = overrides[id] ?? (used.insert(standard).inserted ? standard : Self.clear) }
      // AppKit compares shifted letters to the uppercase event characters.
      item.keyEquivalent = chord.flags.contains(.shift) ? chord.key.uppercased() : chord.key
      item.keyEquivalentModifierMask = chord.flags
    }
    for id in ids where overrides[id] == nil {
      for key in legacy[id] ?? [] where used.insert(key).inserted { alternates[key] = id }
    }
    if let mainMenu { refreshMenu(mainMenu) }
    hints.refresh()
  }

  private func refreshMenu(_ menu: NSMenu) {
    for item in menu.items {
      if let child = item.submenu {
        refreshMenu(child)
      } else if let key = item.identifier?.rawValue, items[WorkbenchCommand.id(key)] != nil {
        describe(item, as: key)
      } else if !item.keyEquivalent.isEmpty {
        item.toolTip = ShortcutHints.text(item.title, [Chord(item).label])
      }
    }
  }

  func help(_ keys: [String], title: String, local: [Chord] = []) -> String {
    let labels = keys.flatMap { key -> [String] in
      let id = WorkbenchCommand.id(key)
      return [primary(id)] + other(id)
    }
    return ShortcutHints.text(title, labels + local.map(\.label))
  }

  /// Context menus are rebuilt for the clicked object. Copy only the primary
  /// binding to the native shortcut column. Secondary keys remain hints.
  func describe(_ item: NSMenuItem, as key: String, contextual: Bool = false) {
    let id = WorkbenchCommand.id(key)
    if let source = items[id] {
      if contextual {
        item.keyEquivalent = source.keyEquivalent
        item.keyEquivalentModifierMask = source.keyEquivalentModifierMask
      }
      let tip = help([id], title: item.title)
      item.toolTip = tip == item.title ? nil : tip
    }
  }

  func matches(_ id: String, _ chord: Chord) -> Bool {
    guard !chord.key.isEmpty, let item = items[id] else { return false }
    return alternates[chord] == id || Chord(item) == chord
  }

  func isAvailable(_ id: String) -> Bool {
    guard let item = items[id] else { return false }
    return item.available?() ?? true
  }

  func invoke(_ id: String) { items[id]?.invoke() }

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
  var tips: [EditorShortcut] {
    [Self.run, "ui.run_all_2", "ui.refresh", "ui.complete", "ui.format"].compactMap { id in
      let key = primary(id)
      return key.isEmpty ? nil : EditorShortcut(title: id == Self.run ? L("ui.run") : command(id), key: key)
    }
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
    if let match = owner(of: chord), match != id {
      if chord == Self.contextual && Set([match, id]) == [Self.run, Self.refreshView] { return nil }
      return title(match)
    }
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
      overrides[id] = id == Self.refreshView && value == Self.contextual ? nil : value
    }
    rebuild()
    if !preview, let data = try? JSONEncoder().encode(overrides) {
      Preferences.storage.set(data, forKey: storageKey)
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
    if id == "ui.complete", workspace?.current?.editor.canSuggest != true { return false }
    // An embedded form owns Command-Return. Its SQL editor is not visible.
    if id == Self.run, value == Chord("\r", .command), workspace?.activeTool != nil { return false }
    // Edit cells before invoking global rename or another F2 binding.
    if value == .function(2), let responder = event.window?.firstResponder {
      if let grid = responder as? PreviewTable,
        grid.output?.gridEditing.visible == true || grid.structure?.acceptsInlineInput == true {
        return false
      }
      if (responder as? CellGrid)?.pane?.gridEditing.visible == true { return false }
    }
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
  private(set) var recentCommands = [String]()

  func rememberCommand(_ id: String) {
    guard items[id] != nil, id != "command.palette" else { return }
    recentCommands.removeAll { $0 == id }
    recentCommands.insert(id, at: 0)
    if recentCommands.count > 6 { recentCommands.removeLast() }
  }

  func search(_ raw: String, filter: Int) -> [String] {
    let query = CommandSearch(raw)
    return ids.compactMap { id -> (String, Int)? in
      let assigned = !primary(id).isEmpty || !other(id).isEmpty
      if filter == 1 && !assigned || filter == 2 && assigned || filter == 3 && !custom(id) {
        return nil
      }
      return query.rank(id, in: self).map { (id, $0) }
    }.sorted { $0.1 < $1.1 }.map(\.0)
  }
}
