import AppKit

/// All tools share the same 18 point grid. Template images follow the window's appearance.
enum ToolbarIcon {
  private static let paths: [String: String] = [
    "ui.connect":
      #"<g transform="rotate(44 9 9)"><path d="M6.3 6.4V2.6m5.4 3.8V2.6M4.3 6.4h9.4v2.1A4.5 4.5 0 0 1 9.2 13h-.4a4.5 4.5 0 0 1-4.5-4.5zM9 13v3.4"/></g>"#,
    "ui.create_table":
      #"<path d="M8 14H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v4M2 6h13M2 10h6M6 6v8M13 10v6m-3-3h6"/>"#,
    "catalog.options":
      #"<path d="M2 3.8h8m3.6 0H16M2 9h2.4M8 9h8M2 14.2h7.2m3.6 0H16"/><circle cx="11.8" cy="3.8" r="1.8"/><circle cx="6.2" cy="9" r="1.8"/><circle cx="11" cy="14.2" r="1.8"/>"#,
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
    "ui.open_sql":
      #"<path d="M1.6 6.5V5a2 2 0 0 1 2-2h2.6q.85 0 1.45.65l1.1 1.2q.4.45 1 .45h4.65a2 2 0 0 1 2 2v5.75a2 2 0 0 1-2 2H3.6a2 2 0 0 1-2-2zM1.6 7.6h14.8"/><path fill="black" opacity=".09" stroke="none" d="M2 7.6h14v5.2q0 2-2 2H4q-2 0-2-2z"/>"#,
    "ui.save_sql":
      #"<path d="M10.25 1.8h-5a2 2 0 0 0-2 2v10.4a2 2 0 0 0 2 2h7.5a2 2 0 0 0 2-2V6.3zM10 2v3.45q0 1.1 1.1 1.1h3.35M9 7.6v5.55m-2.4-2.3L9 13.2l2.4-2.35"/>"#,
    "ui.import_csv":
      #"<path d="M9 1.7v8.5M5.8 7.1 9 10.3l3.2-3.2M2 10.1v3.25a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V10.1"/>"#,
    "ui.export_results":
      #"<path d="M9 10.3V1.8M5.8 5 9 1.8 12.2 5M2 10.1v3.25a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V10.1"/>"#,
    "ui.query_favorites":
      #"<path fill="black" fill-opacity=".1" d="M8.18 2.43Q9 .83 9.82 2.43l1.74 3.44 3.79.59q1.8.28.5 1.54l-2.72 2.71.61 3.81q.29 1.75-1.3.94L9 13.69l-3.44 1.77q-1.59.81-1.3-.94l.61-3.81L2.15 8q-1.3-1.26.5-1.54l3.79-.59z"/>"#,
    "classic.begin":
      #"<rect x="2.15" y="2.15" width="13.7" height="13.7" rx="3.1"/><path fill="black" stroke="none" d="M7 6.25q0-.95.82-.47l4.15 2.67q.84.55 0 1.1l-4.15 2.67Q7 12.7 7 11.75z"/>"#,
    "classic.commit":
      #"<circle cx="9" cy="9" r="7"/><path d="m5.65 9.05 2.32 2.4 4.48-4.9" stroke-width="1.55"/>"#,
    "classic.rollback":
      #"<circle cx="9" cy="9" r="7"/><path d="M7.85 5.5 5.5 7.85l2.35 2.3M5.8 7.85h4.25a2.3 2.3 0 0 1 0 4.6h-1"/>"#,
    "structure.copy":
      #"<rect x="6.15" y="5.95" width="9.3" height="10.15" rx="1.9"/><path d="M3.7 12.05a1.9 1.9 0 0 1-1.15-1.77V3.8a1.9 1.9 0 0 1 1.9-1.9h5.5a1.9 1.9 0 0 1 1.8 1.3"/>"#,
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
  private static let sidebarTint = Design.muted.withAlphaComponent(0.8)
  private var isSidebar = false
  var templateSize: CGFloat { isSidebar ? 16 : ToolbarGeometry.icon }

  convenience init(sidebar key: String, action: @escaping () -> Void) {
    self.init("", tip: L(key), action: action)
    isSidebar = true
    image = ToolbarIcon.image(for: key)
    setAccessibilityIdentifier(key)
  }

  override var actionTint: NSColor {
    guard isSidebar, isEnabled, !selected, !hover, !isHighlighted,
      !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast else { return super.actionTint }
    return Self.sidebarTint
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
    let edge = templateSize
    let box = NSRect(
      x: round(bounds.midX - edge / 2), y: round(bounds.midY - edge / 2),
      width: edge, height: edge)
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    image.draw(
      in: box, from: .zero, operation: .sourceOver, fraction: actionOpacity,
      respectFlipped: true, hints: nil)
    actionTint.setFill()
    box.fill(using: .sourceIn)
    context.endTransparencyLayer()
  }
}

/// AppKit skips target validation for toolbar items with custom views.
final class ToolItem: NSToolbarItem {
  weak var owner: MainWindow?
  var labeledWidth = ToolbarGeometry.button

  // 自定义面板中的名称固定；已放入工具栏的保存按钮描述当前窗口的实际目标。
  var actionTitle: String {
    guard itemIdentifier.rawValue == "ui.save_sql", view is ToolButton, let owner else { return paletteLabel }
    return owner.contextualSaveTitle ?? paletteLabel
  }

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
      if itemIdentifier.rawValue == "ui.save_sql", button.accessibilityLabel() != actionTitle {
        Shortcuts.shared.hints.update(self)
      }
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
