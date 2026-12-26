import AppKit

struct EditorShortcut: Equatable {
  let title: String
  let key: String
}

/// The footer and its hover list share bindings, but never share a wrapped string.
final class EditorShortcutBar: NSView {
  private struct Group {
    let title: NSAttributedString
    let key: NSAttributedString
    let keyX: CGFloat
    let width: CGFloat

    init(_ item: EditorShortcut) {
      title = NSAttributedString(string: item.title, attributes: [
        .font: NSFont.systemFont(ofSize: InterfaceType.caption), .foregroundColor: Design.muted,
      ])
      key = NSAttributedString(string: item.key, attributes: [
        .font: NSFont.systemFont(ofSize: InterfaceType.caption, weight: .medium),
        .foregroundColor: Design.text,
      ])
      keyX = ceil(title.size().width) + 6
      width = keyX + ceil(key.size().width) + 8
    }
  }

  private let gap: CGFloat = 16
  private let more = NSAttributedString(string: "…", attributes: [
    .font: InterfaceType.actionFont, .foregroundColor: Design.muted,
  ])
  private let dismissEvents = [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification]
  private var groups = [Group]()
  private(set) var items = [EditorShortcut]()
  private(set) var card: ShortcutList?
  var onChange: (() -> Void)?

  init() {
    super.init(frame: .zero)
    // Without clipping, AppKit can extend the tracking area's visible rect over the editor.
    clipsToBounds = true
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    addTrackingArea(NSTrackingArea(
      rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect],
      owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { fatalError() }

  func update(_ items: [EditorShortcut]) {
    guard items != self.items else { return }
    dismiss()
    self.items = items
    groups = items.map(Group.init)
    setAccessibilityLabel(items.map { $0.title + "  " + $0.key }.joined(separator: "\n"))
    invalidateIntrinsicContentSize()
    needsDisplay = true
    onChange?()
  }

  override var intrinsicContentSize: NSSize {
    let width = groups.reduce(0) { $0 + $1.width } + CGFloat(max(0, groups.count - 1)) * gap
    return NSSize(width: width, height: 18)
  }

  var visibleCount: Int {
    if bounds.width >= intrinsicContentSize.width { return groups.count }
    var x: CGFloat = 0
    for (index, group) in groups.enumerated() {
      if x + group.width + gap + more.size().width > bounds.width { return index }
      x += group.width + gap
    }
    return groups.count
  }

  override func draw(_ dirtyRect: NSRect) {
    func drawText(_ text: NSAttributedString, at x: CGFloat) {
      text.draw(at: NSPoint(x: x, y: floor(bounds.midY - text.size().height / 2)))
    }
    let count = visibleCount
    var x: CGFloat = 0
    for group in groups.prefix(count) {
      drawText(group.title, at: x)
      let rect = NSRect(x: x + group.keyX, y: 1, width: group.width - group.keyX, height: 16)
      Design.muted.withAlphaComponent(0.1).setFill()
      NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
      drawText(group.key, at: rect.minX + 4)
      x += group.width + gap
    }
    if count < groups.count && bounds.width >= more.size().width { drawText(more, at: x) }
  }

  override func mouseEntered(with event: NSEvent) {
    perform(#selector(showList), with: nil, afterDelay: 0.45)
  }
  override func mouseExited(with event: NSEvent) { dismiss() }
  override func viewDidHide() {
    super.viewDidHide()
    dismiss()
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    dismiss()
    super.viewWillMove(toWindow: newWindow)
  }

  @objc private func showList() {
    guard let window else { return }
    let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
    if visibleRect.contains(point) { present(at: point) }
  }

  func present(at point: NSPoint) {
    dismiss()
    guard !items.isEmpty, !isHiddenOrHasHiddenAncestor, let window, window.isKeyWindow,
      let host = window.contentView else { return }
    let list = ShortcutList(items)
    let area = host.bounds.insetBy(dx: 6, dy: 6)
    let anchor = convert(bounds, to: host)
    let x = convert(point, to: host).x - 16
    let size = list.frame.size
    let above = anchor.maxY + 6
    let below = anchor.minY - 6 - size.height
    let y = above + size.height <= area.maxY && (!host.isFlipped || below < area.minY) ? above : below
    guard size.width <= area.width, y >= area.minY, y + size.height <= area.maxY else { return }
    list.setFrameOrigin(NSPoint(x: min(max(x, area.minX), area.maxX - size.width), y: y))
    host.addSubview(list, positioned: .above, relativeTo: nil)
    card = list
    for name in dismissEvents {
      NotificationCenter.default.addObserver(
        self, selector: #selector(windowChanged(_:)), name: name, object: window)
    }
  }

  @objc private func windowChanged(_ note: Notification) { dismiss() }

  func dismiss() {
    NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(showList), object: nil)
    guard let card else { return }
    for name in dismissEvents {
      NotificationCenter.default.removeObserver(self, name: name, object: window)
    }
    card.removeFromSuperview()
    self.card = nil
  }
}

/// A non-interactive overlay in the editor window keeps keyboard focus in the SQL text view.
final class ShortcutList: NSView {
  init(_ items: [EditorShortcut]) {
    let rows = items.map { (label($0.title), label($0.key, InterfaceType.body, .medium)) }
    let titleWidth = ceil(rows.map { $0.0.frame.width }.max() ?? 0)
    let keyWidth = ceil(rows.map { $0.1.frame.width }.max() ?? 0)
    let inset: CGFloat = 12, height: CGFloat = 22
    let width = inset * 2 + titleWidth + 28 + keyWidth
    super.init(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(rows.count) * height + 14))
    wantsLayer = true
    let shadow = NSShadow()
    shadow.shadowColor = .black.withAlphaComponent(0.16)
    shadow.shadowBlurRadius = 7
    shadow.shadowOffset = NSSize(width: 0, height: -2)
    self.shadow = shadow
    setAccessibilityElement(false)
    for (i, row) in rows.enumerated() {
      let y = bounds.height - 7 - CGFloat(i + 1) * height
      row.0.textColor = Design.text
      row.1.textColor = Design.muted
      row.1.alignment = .right
      row.0.box(inset, y + floor((height - row.0.frame.height) / 2), titleWidth, row.0.frame.height)
      row.1.box(width - inset - keyWidth, y + floor((height - row.1.frame.height) / 2),
        keyWidth, row.1.frame.height)
      add(row.0, row.1)
    }
  }
  required init?(coder: NSCoder) { fatalError() }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
    Design.surface.setFill()
    path.fill()
    Design.rule.setStroke()
    path.stroke()
  }
}
