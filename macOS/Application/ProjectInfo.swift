import AppKit

enum ProjectInfo {
  static let links: [(String, URL)] = {
    let home = URL(string: "https://github.com/Digman/SQLPier")!
    return [
      (L("about.github"), home),
      (L("about.issues"), home.appendingPathComponent("issues")),
      (L("about.releases"), home.appendingPathComponent("releases")),
    ]
  }()

  static func aboutOptions() -> [NSApplication.AboutPanelOptionKey: Any] {
    var options: [NSApplication.AboutPanelOptionKey: Any] = [.credits: credits()]
    // AppKit 默认用系统语言拼接版本行，应用内选择的语言可能不同。
    if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
      let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
      options[.applicationVersion] = L("about.version", ["version": version, "build": build])
      options[.version] = ""
    }
    return options
  }

  private static func credits() -> NSAttributedString {
    let text = NSMutableAttributedString()
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    style.paragraphSpacing = 3
    func append(_ title: String, url: URL? = nil) {
      var attributes: [NSAttributedString.Key: Any] = [
        .font: InterfaceType.actionFont, .paragraphStyle: style, .foregroundColor: NSColor.labelColor,
      ]
      if let url { attributes[.link] = url }
      text.append(NSAttributedString(string: title, attributes: attributes))
    }
    append(L("about.description") + "\nMySQL · MariaDB · SQLite · MCP")
    func line(_ links: [(String, URL)]) {
      for (index, link) in links.enumerated() {
        append(index == 0 ? "\n" : "  ·  ")
        append(link.0, url: link.1)
      }
    }
    line(links)
    let notices = [(L("about.license"), "LICENSE"), (L("about.notices"), "THIRD_PARTY_NOTICES")]
    line(notices.compactMap { title, name in
      Bundle.main.url(forResource: name, withExtension: "txt").map { (title, $0) }
    })
    return text
  }
}
