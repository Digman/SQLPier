import AppKit

/// 只接受两次完整的单键轻按。其他按键、鼠标操作和失焦都中断序列。
struct ShiftGesture {
  static let events: NSEvent.EventTypeMask = [
    .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown, .flagsChanged,
  ]
  private var down: (key: UInt16, time: TimeInterval)?
  private var released: TimeInterval?

  mutating func update(_ type: NSEvent.EventType, key: UInt16 = 0, flags: NSEvent.ModifierFlags = [],
                       time: TimeInterval) -> Bool {
    guard type == .flagsChanged else { self = Self(); return false }
    let modifiers = flags.intersection([.shift, .control, .option, .command, .function])
    // AppKit 的左右 Shift 虚拟键码（kVK_Shift、kVK_RightShift）。
    guard key == 0x38 || key == 0x3C else { self = Self(); return false }
    if modifiers == .shift && down == nil {
      down = (key, time)
      return false
    }
    defer { down = nil }
    guard modifiers.isEmpty, let down, down.key == key, (0...0.3).contains(time - down.time) else {
      released = nil
      return false
    }
    if let previous = released, (0...0.4).contains(time - previous) {
      released = nil
      return true
    }
    released = time
    return false
  }
}

struct CommandSearch {
  private let text: String
  private let chord: String
  private let fuzzy: Bool
  var empty: Bool { text.isEmpty }

  init(_ raw: String) {
    let input = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    text = input.filter { !$0.isWhitespace }
    // 两个拉丁字母的跨词匹配噪声过高，例如 md 会命中 Import Data。
    fuzzy = text.count >= 3 || (text.count == 2 && text.contains { !$0.isASCII })
    let typed = [
      ("command", "⌘"), ("cmd", "⌘"), ("shift", "⇧"), ("control", "⌃"), ("ctrl", "⌃"),
      ("option", "⌥"), ("alt", "⌥"), ("return", "↩"), ("enter", "↩"), ("space", "␣"),
    ].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    let modifiers = "⌃⌥⇧⌘"
    chord = modifiers.filter { typed.contains($0) } + typed.filter { !modifiers.contains($0) && $0 != "+" }
  }

  /// 数值越小越靠前。同分时保留菜单或标签的原始顺序。
  func rank(_ names: [String], keys: [String] = []) -> Int? {
    if empty { return 0 }
    if !chord.isEmpty && keys.contains(where: { $0.lowercased() == chord }) { return 0 }
    var best: Int?
    for name in names {
      let value = name.lowercased().filter { !$0.isWhitespace && $0 != "…" }
      if value == text { return 1 }
      if value.hasPrefix(text) { best = 2 }
      else if value.contains(text) { best = min(best ?? 3, 3) }
      else if best == nil && fuzzy {
        var rest = text[...]
        for letter in value where letter == rest.first {
          rest.removeFirst()
          if rest.isEmpty { best = 4; break }
        }
      }
    }
    if let best { return best }
    return !chord.isEmpty && keys.contains { $0.lowercased().contains(chord) } ? 5 : nil
  }

  private static let aliases: [String: [String]] = [
    "ui.create_table": ["建表", "新建表"], "structure.copy": ["复制建表语句", "show create table"],
    "menu.alterTable": ["改表", "alter"], "ui.run_all_2": ["执行全部"],
    "ui.format": ["格式化 SQL", "format sql"], "ui.query_history": ["history", "历史"],
    "ui.query_favorites": ["管理收藏夹", "organize favorites"],
    "structure.open": ["columns", "字段"], "structure.show": ["definition", "建表定义"],
    "grid.copyMarkdown": ["md", "复制表格"], "grid.markdownReport": ["md", "查询报告", "report"],
    "export.Markdown": ["md", "导出 Markdown", "export markdown"],
  ]

  func rank(_ id: String, in commands: Shortcuts) -> Int? {
    if empty { return 0 }
    var names = [commands.command(id), commands.title(id)]
    names += Language.packs.compactMap { $0.strings[id] }
    names += Self.aliases[id] ?? []
    let keys = [commands.primary(id)] + commands.other(id)
    return rank(names, keys: keys) ?? (id.lowercased().contains(text) ? 6 : nil)
  }
}
