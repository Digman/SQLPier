import AppKit

final class Guide: NSWindowController {
  let root = Panel(Design.canvas)
  let topics = [
    ("guide.start", "guide.startText", "sparkles"),
    ("guide.profiles", "guide.profileText", "server.rack"),
    ("guide.query", "guide.queryText", "chevron.left.forwardslash.chevron.right"),
    ("guide.table", "guide.tableText", "tablecells"),
    ("guide.mcp", "guide.mcpText", "point.3.connected.trianglepath.dotted"),
    ("guide.analysis", "guide.analysisText", "chart.bar"),
    ("guide.files", "guide.filesText", "doc.text"),
  ]
  let titleLabel = label("", InterfaceType.pageTitle, .semibold)
  let note = NSTextField(wrappingLabelWithString: "")
  let example = NSTextField(
    wrappingLabelWithString: "SELECT region, COUNT(*) AS orders\nFROM orders\nGROUP BY region;")
  var tabs = [Button]()
  convenience init() {
    let panel = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 734, height: 345),
      styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    self.init(window: panel)
    panel.contentView = root
    panel.isReleasedWhenClosed = false
    panel.title = "SQLPier  ·  " + L("ui.user_guide")
    let sidebar = Panel(Design.surface)
    sidebar.edges = .maxXEdge
    sidebar.box(0, 0, 210, 345)
    root.add(sidebar, titleLabel, note, example)
    for (i, entry) in topics.enumerated() {
      let b = Button(L(entry.0), entry.2) { [weak self] in self?.select(i) }
      b.style = .connection
      b.box(10, 287 - CGFloat(i) * 40, 190, 34)
      sidebar.add(b)
      tabs.append(b)
    }
    titleLabel.box(238, 273, 470, 35)
    note.isSelectable = true
    note.font = .systemFont(ofSize: 13)
    note.textColor = Design.text
    example.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    example.textColor = Design.accent
    example.box(238, 33, 470, 77)
    example.isSelectable = true
    panel.center()
    select(0)
  }
  func select(_ i: Int) {
    for (index, b) in tabs.enumerated() {
      b.selected = i == index
      b.contentTintColor = i == index ? Design.accent : .labelColor
    }
    titleLabel.stringValue = L(topics[i].0)
    let format = NSMutableParagraphStyle()
    format.lineSpacing = 5
    note.attributedStringValue = NSAttributedString(
      string: L(topics[i].1),
      attributes: [
        .paragraphStyle: format, .font: NSFont.systemFont(ofSize: 13),
        .foregroundColor: Design.text,
      ])
    note.box(238, 19, 462, 231)
    example.isHidden = i != 0
  }
}
