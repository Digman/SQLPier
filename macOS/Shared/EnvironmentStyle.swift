import AppKit

extension Design {
  // 系统原色在浅底上不适合小号文字；按当前外观加深或提亮，图标和文字共用同一色值。
  private static let environmentColors: [String: NSColor] = [
    "Local": NSColor.systemGray, "Development": .systemBlue, "Testing": .systemGreen,
    "Staging": .systemPurple, "Production": .systemOrange,
  ].mapValues { base in
    NSColor(name: nil) { appearance in
      let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      let contrast = appearance.name == .accessibilityHighContrastAqua
        || appearance.name == .accessibilityHighContrastDarkAqua
      var result = base
      appearance.performAsCurrentDrawingAppearance {
        result = base.blended(withFraction: contrast ? 0.65 : 0.5, of: dark ? .white : .black) ?? base
      }
      return result
    }
  }

  static func environmentColor(_ environment: String) -> NSColor {
    environmentColors[environment] ?? muted
  }
}
