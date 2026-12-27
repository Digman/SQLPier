import AppKit

enum TextRole: String, CaseIterable {
  case sql, result, browser

  var sizeKey: String { rawValue + "Size" }
  var familyKey: String { rawValue + "FontFamily" }
  var label: String { "fonts." + rawValue }
  var system: String { L(self == .browser ? "fonts.system" : "fonts.mono") }
  var sizes: ClosedRange<Int> {
    switch self {
    case .sql: return 11...24
    case .result: return 10...24
    case .browser: return 10...20
    }
  }
  var defaultSize: Int { self == .sql ? 13 : 12 }

  func makeFont(_ family: String, _ size: CGFloat) -> NSFont {
    if !family.isEmpty,
      let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
    {
      return font
    }
    return self == .browser
      ? .systemFont(ofSize: size) : .monospacedSystemFont(ofSize: size, weight: .regular)
  }

  var style: TextStyle { Preferences.fonts[self]! }
  var font: NSFont { style.font }
}

struct TextStyle {
  let family: String
  let size: Int
  let font: NSFont
  let emphasis: NSFont
  let lineHeight: CGFloat

  init(_ role: TextRole, family: String, size: Int) {
    let points = role.sizes.contains(size) ? size : role.defaultSize
    let chosen = role.makeFont(family, CGFloat(points))
    self.size = points
    self.family = family.isEmpty ? "" : chosen.familyName == family ? family : ""
    font = chosen
    emphasis =
      self.family.isEmpty
      ? .systemFont(ofSize: CGFloat(points), weight: .semibold)
      : NSFontManager.shared.convert(chosen, toHaveTrait: .boldFontMask)
    lineHeight = ceil(chosen.ascender - chosen.descender + max(0, chosen.leading))
  }

  init(_ role: TextRole, storage: UserDefaults) {
    self.init(
      role, family: storage.string(forKey: role.familyKey) ?? "",
      size: storage.integer(forKey: role.sizeKey))
  }

  func persist(_ role: TextRole, in storage: UserDefaults) {
    storage.set(family, forKey: role.familyKey)
    storage.set(size, forKey: role.sizeKey)
  }
}

extension Preferences {
  static var fonts = Dictionary(
    uniqueKeysWithValues: TextRole.allCases.map {
      ($0, TextStyle($0, storage: storage))
    })
  static func changeFont(_ role: TextRole, family: String, size: Int) {
    let next = TextStyle(role, family: family, size: size)
    fonts[role] = next
    if previewFolder == nil { next.persist(role, in: storage) }
    refresh()
  }
  static func restoreFonts() {
    for role in TextRole.allCases {
      let next = TextStyle(role, family: "", size: role.defaultSize)
      fonts[role] = next
      if previewFolder == nil { next.persist(role, in: storage) }
    }
    editorLayout.spacing = EditorLayout().spacing
    refresh()
  }
  static var gridHeight: CGFloat { max(rows, TextRole.result.style.lineHeight + 2) }
  static var treeHeight: CGFloat { max(23, TextRole.browser.style.lineHeight + 4) }
}

extension Workspace {
  func applyTreeFont() {
    tree.rowHeight = Preferences.treeHeight
    tree.enumerateAvailableRowViews { [weak self] row, index in
      guard let self, let cell = row.view(atColumn: 0) as? SchemaCell,
        let node = self.tree.item(atRow: index) as? Node
      else { return }
      cell.useFont(
        strong: node === self.selectedDB
          || ["group", "category", "fields", "indexes", "server"].contains(node.kind))
    }
  }
}

extension SchemaCell {
  func useFont(strong: Bool) {
    isStrong = strong
    let style = TextRole.browser.style
    textField?.font = strong || rowSelected ? style.emphasis : style.font
    detail.font = NSFontManager.shared.convert(style.font, toSize: CGFloat(max(10, style.size - 1)))
    needsLayout = true
  }
}

extension NSTableView {
  func applyResultFont(minimum: CGFloat = 0) {
    rowHeight = max(minimum, Preferences.gridHeight)
    let font = TextRole.result.font
    enumerateAvailableRowViews { row, _ in
      for case let value as GridField in row.subviews {
        value.font = font
        value.needsDisplay = true
      }
    }
  }
}
