import AppKit

enum SettingLayout {
  static let inset: CGFloat = 14
  static let gap: CGFloat = 10

  /// Reserve an independent column for the caption. Center the native cell
  /// on the same line as its label without stretching the glyphs.
  static func frames(in row: NSRect, preferred: CGFloat, label: CGFloat, control: CGFloat)
    -> (name: NSRect, value: NSRect)
  {
    let content = row.insetBy(dx: inset, dy: 0)
    let controlWidth = min(preferred, max(0, content.width - gap))
    let labelHeight = min(row.height, ceil(label))
    let controlHeight = min(row.height, control > 0 ? ceil(control) : 28)
    let name = NSRect(x: content.minX, y: row.midY - labelHeight / 2,
                      width: max(0, content.width - controlWidth - gap), height: labelHeight)
    let value = NSRect(x: content.maxX - controlWidth, y: row.midY - controlHeight / 2,
                       width: controlWidth, height: controlHeight)
    return (name, value)
  }
}

/// A native preference group. Controls keep their AppKit keyboard navigation,
/// focus and accessibility, even when a row wraps in another language.
final class SettingGroup: NSView {
  override var isFlipped: Bool { true }
  private var cursor: CGFloat = 0
  init(width: CGFloat) {
    super.init(frame: .init(x: 0, y: 0, width: width, height: 0))
    autoresizingMask = [.width, .minYMargin]
  }
  required init?(coder: NSCoder) { fatalError() }
  override func draw(_ dirtyRect: NSRect) {
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
    NSColor.controlBackgroundColor.withAlphaComponent(0.78).setFill()
    path.fill()
    NSColor.separatorColor.setStroke()
    path.lineWidth = 0.7
    path.stroke()
  }
  @discardableResult
  func row(_ key: String, _ control: NSControl, width: CGFloat = 218, height: CGFloat = 46,
    detail: String? = nil
  ) -> NSTextField? {
    if cursor > 0 {
      let line = NSBox()
      line.boxType = .separator
      line.box(SettingLayout.inset, cursor - 0.5, bounds.width - 2 * SettingLayout.inset, 1)
      line.autoresizingMask = [.width]
      add(line)
    }
    let name = label(L(key), InterfaceType.noticeTitle)
    let frames = SettingLayout.frames(
      in: NSRect(x: 0, y: cursor, width: bounds.width, height: height),
      preferred: width, label: name.intrinsicContentSize.height, control: control.intrinsicContentSize.height)
    name.frame = frames.name
    let sample = control is NSTextField
    name.autoresizingMask = sample ? [.maxXMargin] : [.width]
    name.toolTip = name.stringValue
    control.setAccessibilityLabel(name.stringValue)
    control.frame = frames.value
    control.autoresizingMask = sample ? [.width] : [.minXMargin]
    add(name, control)
    var description: NSTextField?
    if let detail {
      name.frame.origin.y = cursor + 9
      let hint = NSTextField(wrappingLabelWithString: detail)
      hint.font = .systemFont(ofSize: InterfaceType.body)
      hint.textColor = .secondaryLabelColor
      hint.box(frames.name.minX, name.frame.maxY + 2, frames.name.width, 32)
      hint.autoresizingMask = [.width]
      control.showTip(detail)
      add(hint)
      description = hint
    }
    cursor += height
    frame.size.height = cursor
    return description
  }
}

final class ThemeChoice: NSButton {
  let styleName: String
  init(style: String, name: String, selected: Bool, target: AnyObject, action: Selector) {
    styleName = style
    super.init(frame: .zero)
    self.target = target
    self.action = action
    title = name
    isBordered = false
    setButtonType(.momentaryPushIn)
    focusRingType = .exterior
    state = selected ? .on : .off
    setAccessibilityLabel(name)
    setAccessibilityValue(selected ? 1 : 0)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func draw(_ dirtyRect: NSRect) {
    let frame = bounds.insetBy(dx: 4, dy: 4)
    let image = NSRect(
      x: frame.minX, y: isFlipped ? frame.minY : frame.minY + 27, width: frame.width,
      height: frame.height - 27)
    let path = NSBezierPath(roundedRect: image, xRadius: 7, yRadius: 7)
    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    let unit = image.width / 164
    func rect(
      _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: NSColor, _ round: CGFloat = 0
    ) {
      color.setFill()
      NSBezierPath(
        roundedRect: .init(
          x: image.minX + x * unit, y: isFlipped ? image.minY + y : image.maxY - y - h,
          width: w * unit, height: h), xRadius: round, yRadius: round
      ).fill()
    }
    func paint(_ name: NSAppearance.Name) {
      NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
        rect(0, 0, 164, image.height, Design.canvas)
        rect(0, 0, 164, 15, Design.chrome)
        rect(0, 15, 49, image.height - 15, Design.surface)
        rect(49, 15, 1, image.height - 15, Design.rule)
        for i in 0...2 { rect(7 + CGFloat(i) * 6, 6, 3, 3, Design.muted, 1.5) }
        rect(33, 5, 23, 5, Design.rule, 2)
        rect(63, 5, 8, 5, Design.accent, 1.5)
        rect(4, 32, 41, 11, Design.active, 2.5)
        for i in 0...3 {
          let y = CGFloat(24 + i * 12)
          rect(9, y, 4, 4, i == 1 ? Design.accent : Design.muted, 1)
          rect(17, y, CGFloat(20 + i % 2 * 6), 3, i == 1 ? Design.accent : Design.rule, 1)
        }
        for (j, width) in [35, 17, 23].enumerated() {
          let y = CGFloat(24 + j * 9)
          rect(60, y, CGFloat(width), 3, Design.keyword, 1.5)
          rect(
            66 + CGFloat(width), y, CGFloat(51 - j * 11), 3,
            j == 2 ? Design.positive : Design.muted, 1.5)
        }
        rect(50, 54, 114, 9, Design.tabBand)
        rect(55, 56, 23, 3, Design.accent, 1)
        for i in 0...2 { rect(59 + CGFloat(i) * 34, 69, 25, 3, Design.rule, 1) }
      }
    }
    if styleName == "system" {
      paint(.aqua)
      let clip = NSBezierPath()
      clip.move(to: .init(x: image.midX + 10, y: image.minY))
      clip.line(to: .init(x: image.maxX, y: image.minY))
      clip.line(to: .init(x: image.maxX, y: image.maxY))
      clip.line(to: .init(x: image.midX - 10, y: image.maxY))
      clip.close()
      clip.addClip()
      paint(.darkAqua)
    } else {
      paint(styleName == "dark" ? .darkAqua : .aqua)
    }
    NSGraphicsContext.restoreGraphicsState()
    let selected = state == .on
    (selected || isHighlighted ? Design.accent : NSColor.separatorColor).setStroke()
    path.lineWidth = selected ? 2.5 : 1
    path.stroke()
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 12, weight: selected ? .semibold : .regular),
      .foregroundColor: selected ? Design.accent : .labelColor,
    ]
    let w = (title as NSString).size(withAttributes: attrs).width
    (title as NSString).draw(
      at: .init(x: round(bounds.midX - w / 2), y: isFlipped ? image.maxY + 7 : frame.minY + 2),
      withAttributes: attrs)
  }
}
