import AppKit

/// The logo is the flat VI mark. The Dock icon keeps its own system mask and padding.
private final class BrandView: NSView {
  private let mark = NSImageView()
  private let wordmark = label("SQLPier", 32, .bold)
  private let engines = label("MySQL · MariaDB · SQLite", 13)
  private let version = label("", 11, .medium)

  override init(frame: NSRect) {
    super.init(frame: frame)
    if let url = Bundle.main.url(forResource: "BrandMark", withExtension: "svg") {
      mark.image = NSImage(contentsOf: url)
    }
    mark.imageScaling = .scaleProportionallyUpOrDown
    mark.setAccessibilityElement(false)
    wordmark.textColor = Design.text
    engines.textColor = Design.muted
    wordmark.alignment = .center
    engines.alignment = .center
    version.textColor = Design.muted
    version.alignment = .center
    version.identifier = .init("start.version")
    if let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
      as? String,
      !short.isEmpty
    {
      version.stringValue = "V" + short
      if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
        version.toolTip = "\(short) (\(build))"
      }
    }
    version.isHidden = version.stringValue.isEmpty
    add(mark, wordmark, engines, version)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    let mid = round(bounds.midY) + (version.isHidden ? 0 : 10)
    mark.box(round(bounds.midX) - 42, mid + 9, 84, 84)
    wordmark.box(0, mid - 51, bounds.width, 42)
    engines.box(0, mid - 78, bounds.width, 21)
    version.box(0, mid - 101, bounds.width, 17)
  }

  override func draw(_ dirtyRect: NSRect) {
    let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    (dark ? Design.surface : Design.chrome).setFill()
    dirtyRect.intersection(bounds).fill()
    let w = bounds.width
    let h = bounds.height
    // Draw the contour lines at the window's actual width without stretching the logo.
    if dirtyRect.minY < h * 0.38 && !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
      for i in 0..<16 {
        let t = CGFloat(i) / 15
        let path = NSBezierPath()
        path.move(to: NSPoint(x: -1, y: h * (0.21 - t * 0.31)))
        path.curve(
          to: NSPoint(x: w + 1, y: h * (0.36 - t * 0.29)),
          controlPoint1: NSPoint(x: 0.4 * w, y: h * (0.16 - t * 0.3)),
          controlPoint2: NSPoint(x: 0.52 * w, y: h * (-0.036 - t * 0.11)))
        (dark ? Design.positive : Design.primary).withAlphaComponent(0.07 + t * 0.15).setStroke()
        path.lineWidth = 0.9
        path.stroke()
      }
    }
    Design.rule.setFill()
    NSRect(x: w - 1, y: 0, width: 1, height: h).fill()
  }
}

private final class StartAction: Button {
  var hint = ""
  var onFocus: (() -> Void)?
  override var acceptsFirstResponder: Bool { isEnabled }
  override func becomeFirstResponder() -> Bool {
    guard super.becomeFirstResponder() else { return false }
    onFocus?()
    return true
  }
  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 125, 126:
      (superview as? StartPage)?.move(from: tag, by: event.keyCode == 125 ? 1 : -1)
    case 36, 76: performClick(nil)
    default: super.keyDown(with: event)
    }
  }
  override func draw(_ dirtyRect: NSRect) {
    let emphasized = selected || hover || isHighlighted
    if emphasized {
      let fill = selected ? Design.active : Design.active.withAlphaComponent(0.5)
      (isHighlighted ? Design.selectedRow : fill).setFill()
      NSBezierPath(roundedRect: bounds, xRadius: 11, yRadius: 11).fill()
      if selected && NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
        let outline = NSBezierPath(
          roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        Design.accent.setStroke()
        outline.lineWidth = 2
        outline.stroke()
      }
    }
    let primary = emphasized ? Design.accent : Design.text
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: primary,
    ]
    (title as NSString).draw(at: NSPoint(x: 58, y: 12), withAttributes: attributes)
    (hint as NSString).draw(
      at: NSPoint(x: 58, y: 33),
      withAttributes: [
        .font: NSFont.systemFont(ofSize: 12), .foregroundColor: Design.muted,
      ])
    func glyph(_ name: String, _ color: NSColor, _ x: CGFloat, _ size: CGFloat) {
      let config = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
        .applying(.init(paletteColors: [color]))
      guard
        let icon = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
          .withSymbolConfiguration(config)
      else { return }
      let rect = NSRect(
        x: round(x - icon.size.width / 2), y: round(bounds.midY - icon.size.height / 2),
        width: icon.size.width, height: icon.size.height)
      icon.draw(
        in: rect, from: .zero, operation: .sourceOver, fraction: 1,
        respectFlipped: true, hints: nil)
    }
    glyph(
      symbol, tag == 3 ? Design.positive : emphasized ? Design.accent : Design.glyph,
      29, tag == 3 ? 14 : 17)
    glyph("chevron.right", emphasized ? Design.accent : Design.muted, bounds.width - 21, 10)
  }
}

final class StartPage: NSView {
  var chooseSQLiteFile = Connections.chooseSQLiteFile
  private weak var owner: MainWindow?
  private lazy var importButton: Button = Button(L("transfer.import"),"arrow.down.doc") { [weak self] in
    guard let self else { return }
    self.owner?.showTransferMenu(at:self.importButton, importsOnly:true)
  }
  private let brand = BrandView()
  private let heading = label(L("start.title"), InterfaceType.pageTitle, .semibold)
  private let message = NSTextField(wrappingLabelWithString: "")
  private var actions = [StartAction]()
  private let retry: Button
  private var rules = [Panel]()
  private var selected = 0
  var firstAction: NSButton? { actions.first }
  var ready: Bool { retry.isHidden && message.isHidden }

  init(owner: MainWindow) {
    self.owner = owner
    retry = Button(L("start.retry"), "arrow.clockwise") { [weak owner] in owner?.loadStart() }
    super.init(frame: .zero)
    clipsToBounds = true
    heading.textColor = Design.text
    message.alignment = .center
    message.textColor = Design.muted
    message.isSelectable = true
    importButton.contentTintColor = Design.accent
    importButton.disclosure = true
    importButton.alignsLeading = true
    add(brand, heading, message, retry, importButton)
    let definitions: [(String, String, String, () -> Void)] = [
      ("profiles.add", "start.newHint", "cylinder", { [weak owner] in owner?.connectionForm("") }),
      ("start.sqlite", "start.sqliteHint", "folder", { [weak owner] in owner?.browseSQLite() }),
      (
        "start.workspace", "start.workspaceHint", "macwindow",
        { [weak owner] in owner?.restoreWorkspace() }
      ),
      ("start.example", "start.exampleHint", "play.fill", { [weak owner] in owner?.openSample() }),
    ]
    for (i, item) in definitions.enumerated() {
      let b = StartAction(L(item.0), item.2, action: item.3)
      b.hint = L(item.1)
      b.setAccessibilityHelp(b.hint)
      switch item.0 {
      case "profiles.add", "start.workspace":
        let key = item.0 == "profiles.add" ? item.0 : "menu.openSession"
        Shortcuts.shared.hints.watch(b, title: b.title + " · " + b.hint, ids: [key])
      default: b.toolTip = nil
      }
      b.tag = i
      b.onFocus = { [weak self] in self?.highlight(i) }
      // NSButton's single-line focus mask cuts through the two custom text lines.
      // The selected background follows the first responder across the whole row.
      b.focusRingType = .none
      b.setAccessibilityLabel(b.title)
      actions.append(b)
      addSubview(b)
    }
    for _ in 0..<2 {
      let rule = Panel(Design.rule)
      rules.append(rule)
      addSubview(rule)
    }
    highlight(0)
    setStatus(L("start.loading"))
  }
  required init?(coder: NSCoder) { fatalError() }

  func setStatus(_ text: String? = nil, error: Bool = false) {
    message.stringValue = text ?? ""
    message.toolTip = text
    message.isHidden = text == nil
    retry.isHidden = !error
    for v in actions { v.isHidden = text != nil }
    for rule in rules { rule.isHidden = text != nil }
    heading.isHidden = text != nil
    importButton.isHidden = text != nil
    needsLayout = true
  }
  private func highlight(_ i: Int) {
    selected = i
    for b in actions { b.selected = b.tag == selected }
  }
  fileprivate func move(from index: Int, by offset: Int) {
    let next = (index + offset + actions.count) % actions.count
    window?.makeFirstResponder(actions[next])
  }
  override func layout() {
    super.layout()
    let w = bounds.width
    let h = bounds.height
    let divider = round(w * 0.433)
    brand.box(0, 0, divider, h)
    let width = min(395, w - divider - 110)
    let x = divider + round((w - divider - width) / 2)
    let mid = round(h / 2)
    heading.box(x - 2, mid + 144, width, 30)
    for (i, button) in actions.enumerated() {
      button.box(x - 14, mid + 70 - CGFloat(i) * 72, width + 28, 60)
    }
    for (i, rule) in rules.enumerated() {
      rule.box(x + 44, mid - 8 - CGFloat(i) * 72, width - 44, 1)
    }
    importButton.box(x - 2, mid - 195, width, 33)
    message.box(x, mid - 28, width, 68)
    retry.box(x + (width - 200) / 2, mid - 70, 200, 32)
  }
}
