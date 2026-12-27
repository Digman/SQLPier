import AppKit

/// 菜单只在用户打开时生成，宽表不为每一行预建字符集和排序规则列表。
final class FieldChoice: NSButton {
  var choices: () -> [(title: String, value: String)] = { [] }
  var changed: (String) -> Void = { _ in }
  init(_ text: String, label: String) {
    super.init(frame: .zero)
    title = text
    isBordered = false
    font = InterfaceType.actionFont
    alignment = .left
    lineBreakMode = .byTruncatingTail
    image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
    imagePosition = .imageRight
    imageScaling = .scaleProportionallyDown
    target = self
    action = #selector(open)
    toolTip = text
    setAccessibilityLabel(label)
  }
  required init?(coder: NSCoder) { fatalError() }
  @objc private func open() {
    let menu = NSMenu()
    for choice in choices() {
      let item = CommandItem(choice.title) { [weak self] in self?.changed(choice.value) }
      item.state = title == choice.title ? .on : .off
      menu.addItem(item)
    }
    menu.popUp(positioning: nil, at: .init(x: 0, y: bounds.maxY), in: self)
  }
}

extension InlineTypePicker {
  func configureField(type: String, defaults: Bool, lite: Bool, adding: Bool = false) {
    isButtonBordered = false
    if defaults {
      addItems(withObjectValues: [L("column.noDefault"), "NULL", "''", "'NULL'"])
      if let clock = FieldSpec.clock(type), !lite || (!adding && clock == "CURRENT_TIMESTAMP") {
        addItem(withObjectValue: clock)
      }
      toolTip = L(lite && adding ? "inline.constantDefault" : "inline.default")
      placeholderString = "—"
    } else {
      completes = true
      addItems(withObjectValues: FieldSpec.choices + ColumnDraft.types.filter { $0.contains("(") })
      toolTip = L("design.typeHelp")
    }
  }
}

class DraftFieldCell: InlineFieldCell {
  var modified = false

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard modified && !editing else { return }
    let color = backgroundStyle == .emphasized ? NSColor.selectedMenuItemTextColor : Design.accent
    color.withAlphaComponent(0.09).setFill()
    bounds.fill()
    color.setFill()
    NSRect(x: 0, y: 2, width: 2, height: bounds.height - 4).fill()
  }
}

final class FieldCheckCell: DraftFieldCell {
  let button: NSButton
  init(_ button: NSButton) {
    self.button = button
    super.init(nil)
    addSubview(button)
    toolTip = button.toolTip
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    button.box(floor((bounds.width - 18) / 2), floor((bounds.height - 20) / 2), 18, 20)
  }
}

/// 拖动只改变预览可见高度，不重建草稿或触发数据库读取。
final class PreviewGrip: NSView {
  var resize: (CGFloat) -> Void = { _ in }
  private var origin: CGFloat = 0
  override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
  override func mouseDown(with event: NSEvent) { origin = event.locationInWindow.y }
  override func mouseDragged(with event: NSEvent) {
    let y = event.locationInWindow.y
    resize(y - origin)
    origin = y
  }
  override func draw(_ dirtyRect: NSRect) {
    Design.rule.setFill()
    NSRect(x: 0, y: floor(bounds.midY), width: bounds.width, height: 1).fill()
    Design.muted.setFill()
    NSBezierPath(roundedRect: .init(x: bounds.midX - 18, y: bounds.midY - 1.5, width: 36, height: 3),
                 xRadius: 1.5, yRadius: 1.5).fill()
  }
}

extension FieldSpec {
  static func editType(_ input: String, previous: String, selection: Bool) -> String {
    let old = FieldSpec(previous)
    if SQL.sameName(input, old.base) { return previous }
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    guard !text.contains("("), lengths.contains(text) else { return text }
    if text == old.base.uppercased() { return compose(text, length: old.length) }
    if !old.length.isEmpty, ["CHAR", "VARCHAR", "BINARY", "VARBINARY"].contains(text),
      ["CHAR", "VARCHAR", "BINARY", "VARBINARY"].contains(old.base.uppercased()) {
      return compose(text, length: old.length)
    }
    if selection {
      switch text {
      case "VARCHAR", "VARBINARY": return text + "(255)"
      case "CHAR", "BINARY": return text + "(1)"
      case "DECIMAL": return "DECIMAL(10,2)"
      default: break
      }
    }
    return text
  }
}
