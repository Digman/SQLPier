import AppKit

/// All tools share the same 18 point grid. Template images follow the window's appearance.
enum ToolbarIcon {
  private static let paths: [String: String] = [
    "ui.connect":
      #"<g transform="rotate(44 9 9)"><path d="M6.3 6.4V2.6m5.4 3.8V2.6M4.3 6.4h9.4v2.1A4.5 4.5 0 0 1 9.2 13h-.4a4.5 4.5 0 0 1-4.5-4.5zM9 13v3.4"/></g>"#,
    "ui.create_table":
      #"<path d="M8 14H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v4M2 6h13M2 10h6M6 6v8M13 10v6m-3-3h6"/>"#,
    "ui.new_query":
      #"<path d="M8.75 2.75H5A2.5 2.5 0 0 0 2.5 5.25v7.25A2.5 2.5 0 0 0 5 15h7.25a2.5 2.5 0 0 0 2.5-2.5V9.2M7.15 10.9l.65-2.72 6-6a1.46 1.46 0 0 1 2.06 2.06l-6 6z"/><path stroke-width="1.05" d="m12.74 3.27 2.03 2.03"/>"#,
    "ui.run":
      #"<path fill="black" stroke="none" d="M4.15 3.18c0-1.21.94-1.78 1.99-1.14l9.06 5.75c1.09.7 1.09 1.72 0 2.42l-9.06 5.75c-1.05.64-1.99.07-1.99-1.14z"/>"#,
    "ui.run_all":
      #"<path d="M2 3.5h13M2 8.5h6.2M2 13.5h5.1"/><path d="M10.65 8.03q0-1.23 1.04-.6l4.5 2.96q.97.65 0 1.28l-4.5 2.96q-1.04.65-1.04-.6z" fill="black" stroke="none"/>"#,
    "ui.stop":
      #"<rect x="3.2" y="3.2" width="11.6" height="11.6" rx="2.1" fill="black" stroke="none"/>"#,
    "ui.refresh": #"<path d="M15.25 9.1a6.25 6.25 0 1 1-6.25-6h2.65M9.2.7l2.65 2.4L9.2 5.65"/>"#,
    "ui.columns":
      #"<rect x="2.0" y="2.25" width="14" height="3.5" rx="1.25" fill="black" fill-opacity=".09"/><path d="M4.5 6.2v6.6a1.7 1.7 0 0 0 1.7 1.7h1.6M4.5 9.5h3.3m3.15 0h4.4m-4.4 5h4.4"/>"#,
    "classic.table_data":
      #"<rect x="1.75" y="2.5" width="14.5" height="13" rx="2.25"/><path d="M2 6.5h14M2 11h14M7 6.65v8.45" stroke-width="1.18"/><path fill="black" stroke="none" opacity=".13" d="M2 6.5v-2q0-2 2-2h10q2 0 2 2v2z"/>"#,
    "ui.explain":
      #"<circle cx="7.75" cy="7.75" r="5.8"/><path d="m12 12 4 4" stroke-width="1.65"/><path d="M5 9.5V8.3M7.75 9.5V5.5M10.5 9.5V7" stroke-width="1.25"/>"#,
    "ui.format":
      #"<path d="M2.35 3.5h13.3M6.65 7.25h7.9M6.65 10.75h5.1M2.35 14.5h11.4"/><path d="M2 6.9 4.15 9 2 11.1" stroke-width="1.15"/>"#,
    "ui.history":
      #"<path d="M2.7 6.3a6.65 6.65 0 1 1 .04 5.5M2 2.8v3.9h3.8M9 5.5v3.7l2.65 1.65"/>"#,
    "ui.compare":
      #"<rect x="1.75" y="2.95" width="14.5" height="12.1" rx="2.35"/><path d="M9 3.3v11.45"/><path fill="black" stroke="none" opacity=".1" d="M2 12.7V5.3q0-2.1 2.1-2.1H9v11.6H4.1Q2 14.8 2 12.7z"/>"#,
    "ui.tools":
      #"<g stroke="none" fill="black"><circle cx="3.6" cy="9" r="1.37"/><circle cx="9" cy="9" r="1.37"/><circle cx="14.4" cy="9" r="1.37"/></g>"#,
  ]

  private static let templates: [String: NSImage] = paths.compactMapValues { path in
    let svg = """
      <svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 18 18">
        <g stroke="black" fill="none" stroke-width="1.38" stroke-linecap="round" stroke-linejoin="round">
          \(path)
        </g>
      </svg>
      """
    guard let icon = NSImage(data: Data(svg.utf8)) else { return nil }
    icon.isTemplate = true
    return icon
  }

  static func image(for key: String) -> NSImage? { templates[key] }
}

/// Keep the same optical size in AppKit's icon-only and labeled toolbar groups.
final class ToolButton: Button {
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
    let edge = ToolbarGeometry.icon
    let box = NSRect(
      x: round(bounds.midX - edge / 2), y: round(bounds.midY - edge / 2),
      width: edge, height: edge)
    let tint = contentTintColor ?? Design.glyph
    let disabled: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.6 : 0.38
    let opacity: CGFloat = !isEnabled ? disabled : isHighlighted ? 0.65 : 1
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    image.draw(
      in: box, from: .zero, operation: .sourceOver, fraction: opacity,
      respectFlipped: true, hints: nil)
    tint.setFill()
    box.fill(using: .sourceIn)
    context.endTransparencyLayer()
  }
}

/// AppKit skips target validation for toolbar items with custom views.
final class ToolItem: NSToolbarItem {
  weak var owner: MainWindow?
  var labeledWidth = ToolbarGeometry.button
  @objc func performTool() { owner?.invokeTool(self) }
  override func validate() {
    guard let owner else { return }
    let enabled = owner.validateToolbarItem(self)
    if isEnabled != enabled { isEnabled = enabled }
    if itemIdentifier.rawValue == "ui.database", let ws = owner.active {
      if ws.databases.isEnabled != enabled { ws.databases.isEnabled = enabled }
      owner.fitDatabasePicker(sidebar: ws.side.isHidden ? Design.size("sidebar", "width", 264) : ws.side.frame.width)
    }
    if let button = view as? NSButton {
      if button.isEnabled != enabled { button.isEnabled = enabled }
      let tint: NSColor
      switch itemIdentifier.rawValue {
      case "ui.run" where enabled: tint = Design.positive
      case "ui.stop" where enabled: tint = .systemRed
      default: tint = Design.glyph
      }
      if button.contentTintColor != tint { button.contentTintColor = tint }
    }
  }
}
