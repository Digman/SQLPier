import AppKit
import Foundation

typealias Object = [String: Any]
typealias Cells = [[Any]]
extension Dictionary where Key == String, Value == Any {
  func str(_ k: String) -> String { self[k] as? String ?? "" }
  func flag(_ k: String) -> Bool { self[k] as? Bool ?? false }
  /// 事务回执须区分 JSON 布尔值、数值 0/1 和缺失字段。
  func strictFlag(_ key: String) -> Bool? {
    guard let n = self[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
    return n.boolValue
  }
  func strictInt(_ key: String) -> Int? {
    guard let n = self[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
      !CFNumberIsFloatType(n) else { return nil }
    return n as? Int
  }
  func num(_ k: String) -> Int { self[k] as? Int ?? 0 }
  var rows: Cells { self["rows"] as? Cells ?? [] }
  var columns: [String] { self["columns"] as? [String] ?? [] }
  var lite: Bool { str("id") == "demo" || !str("sqlite").isEmpty }
  var isQuick: Bool { str("id").hasPrefix("quick:") }
  // Execution must never follow a favorite to its next revision. History and
  // workspace files continue to use the stable ID, never the runtime handle.
  var executionID: String { self["workspaceID"] as? String ?? str("id") }
}
func cellText(_ x: Any) -> String { x is NSNull ? "NULL" : String(describing: x) }
extension NSTextView {
  /// SQL and cell values must retain the exact characters the user enters.
  func configureLiteralInput() {
    isRichText = false
    importsGraphics = false
    isAutomaticQuoteSubstitutionEnabled = false
    isAutomaticDashSubstitutionEnabled = false
    isAutomaticTextReplacementEnabled = false
    isAutomaticSpellingCorrectionEnabled = false
    isContinuousSpellCheckingEnabled = false
    isAutomaticLinkDetectionEnabled = false
    isAutomaticDataDetectionEnabled = false
    isAutomaticTextCompletionEnabled = false
  }
}

enum Design {
  static func tokens(_ name: String) -> Object {
    guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
      let data = try? Data(contentsOf: url)
    else { return [:] }
    return (try? JSONSerialization.jsonObject(with: data)) as? Object ?? [:]
  }
  static let palette = tokens("primitive"), semantics = tokens("semantic"),
    metrics = tokens("component")
  static func role(_ name: String) -> NSColor {
    func color(_ mode: String) -> NSColor {
      guard let modes = semantics["modes"] as? [String: Object],
        let key = modes[mode]?[name] as? String,
        let v = Int(palette.str(key).dropFirst(), radix: 16)
      else { return .controlAccentColor }
      return NSColor(
        srgbRed: CGFloat(v >> 16) / 255, green: CGFloat((v >> 8) & 255) / 255,
        blue: CGFloat(v & 255) / 255, alpha: 1)
    }
    let light = color("light"), dark = color("dark")
    return NSColor(name: nil) { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    }
  }
  static func size(_ part: String, _ k: String, _ fallback: CGFloat) -> CGFloat {
    ((metrics[part] as? Object)?[k] as? NSNumber).map { CGFloat($0.doubleValue) } ?? fallback
  }
  static let tabBand = role("tabBand")
  static let glyph = role("glyph"), selectedRow = role("selectedRow")
  static let canvas = role("canvas"), chrome = role("chrome"), muted = role("muted"),
    rule = role("rule"), active = role("active"), primary = role("primary"), text = role("text"),
    keyword = role("keyword"), number = role("number")
  static let accent = role("accent"), positive = role("positive"), surface = role("surface")
}

/// Interface sizes are independent of the user's SQL, result and tree fonts.
enum InterfaceType {
  static let caption = Design.size("typography", "caption", 11)
  static let body = Design.size("typography", "body", 12)
  static let noticeTitle = Design.size("typography", "noticeTitle", 13)
  static let panelTitle = Design.size("typography", "panelTitle", 14)
  static let pageTitle = Design.size("typography", "pageTitle", 18)
  static let actionFont = NSFont.systemFont(ofSize: body)
}

/// Lay out each footer group in reading order. The returned inner edge bounds
/// the space available for status text or a central control.
struct DialogActions {
  static let inset = Design.size("dialog", "actionInset", 16)
  static let gap = Design.size("dialog", "actionGap", 8)
  static let iconGap = Design.size("dialog", "iconGap", 4)
  let width: CGFloat
  let centerY: CGFloat

  @discardableResult
  func leading(_ items: [(NSButton, CGFloat)]) -> CGFloat {
    place(items, at: Self.inset)
  }

  @discardableResult
  func trailing(_ items: [(NSButton, CGFloat)]) -> CGFloat {
    let gaps = CGFloat(max(0, items.count - 1)) * Self.gap
    let start = width - Self.inset - gaps - items.reduce(0) { $0 + $1.1 }
    _ = place(items, at: start)
    return start
  }

  private func place(_ items: [(NSButton, CGFloat)], at start: CGFloat) -> CGFloat {
    var x = start
    for (button, width) in items {
      if button.font != InterfaceType.actionFont { button.font = InterfaceType.actionFont }
      let height: CGFloat = button is Button ? 30 : 34
      button.box(x, centerY - height / 2, width, height)
      x += width + Self.gap
    }
    return items.isEmpty ? start : x - Self.gap
  }
}

final class CellRow: NSTableRowView {
  weak var grid: NSTableView?
  static func reuse(in table: NSTableView, owner: AnyObject) -> CellRow {
    let id = NSUserInterfaceItemIdentifier("DataRow")
    let row = table.makeView(withIdentifier: id, owner: owner) as? CellRow ?? CellRow()
    row.identifier = id
    row.grid = table
    return row
  }
  override func drawBackground(in dirtyRect: NSRect) {
    guard let grid, !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast else {
      super.drawBackground(in: dirtyRect)
      return
    }
    let alternate = grid.usesAlternatingRowBackgroundColors && grid.row(for: self) % 2 == 1
    (alternate ? Design.chrome : Design.canvas).setFill()
    bounds.intersection(dirtyRect).fill()
  }
  override var interiorBackgroundStyle: NSView.BackgroundStyle {
    NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
      ? super.interiorBackgroundStyle : .normal
  }
  override func drawSeparator(in dirtyRect: NSRect) {
    super.drawSeparator(in: dirtyRect)
    (grid as? EditableTable)?.drawColumnRules(in: dirtyRect)
  }
  override func drawSelection(in dirtyRect: NSRect) {
    if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
      super.drawSelection(in: dirtyRect)
      return
    }
    guard let g = grid as? CellGrid, let region = g.selectionRect(g.cellColumns)
    else {
      Design.active.setFill()
      bounds.intersection(dirtyRect).fill()
      return
    }
    Design.selectedRow.setFill()
    NSRect(x: region.minX, y: 0, width: region.width, height: bounds.height).intersection(dirtyRect)
      .fill()
  }
}

/// AppKit starts drawing its own background when a table cell takes focus.
/// Configure only the active field editor, before the first keystroke.
extension NSTextField {
  fileprivate func beginInlineFocus(_ accepted: Bool) -> Bool {
    if accepted, let editor = currentEditor(), let cell = superview as? InlineFieldCell {
      editor.drawsBackground = false
      cell.editing = true
    }
    return accepted
  }
}

final class InlineTextField: NSTextField {
  override func becomeFirstResponder() -> Bool { beginInlineFocus(super.becomeFirstResponder()) }
  override func textDidEndEditing(_ notification: Notification) {
    (superview as? InlineFieldCell)?.editing = false
    super.textDidEndEditing(notification)
  }
}

/// 输入 VARCHAR( 时不能自动补上任意一个预设长度并生成可提交的 SQL。
private final class FieldTypeCell: NSComboBoxCell {
  override func completedString(_ string: String) -> String? {
    string.contains("(") ? nil : super.completedString(string)
  }
}

final class InlineTypePicker: NSComboBox {
  // 必须由 AppKit 初始化 cell；事后替换会断开选项变更通知。
  override class var cellClass: AnyClass? {
    get { FieldTypeCell.self }
    set {}
  }
  override func becomeFirstResponder() -> Bool { beginInlineFocus(super.becomeFirstResponder()) }
  override func textDidEndEditing(_ notification: Notification) {
    (superview as? InlineFieldCell)?.editing = false
    super.textDidEndEditing(notification)
  }
}

class InlineFieldCell: NSTableCellView {
  var editing = false { didSet { needsDisplay = true } }

  init(_ input: NSTextField?) {
    super.init(frame: .zero)
    guard let input else { return }
    input.isBezeled = false
    input.isBordered = false
    input.focusRingType = .none
    input.drawsBackground = false
    input.usesSingleLineMode = true
    input.textColor = Design.text
    textField = input
    addSubview(input)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func layout() {
    super.layout()
    guard let input = textField else { return }
    let h = min(bounds.height, ceil(input.intrinsicContentSize.height))
    input.box(5, floor((bounds.height - h) / 2), max(1, bounds.width - 10), h)
  }

  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    guard editing else { return }
    Design.surface.setFill()
    bounds.intersection(dirtyRect).fill()
    let thickness: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 3 : 1.5
    Design.accent.setFill()
    NSRect(
      x: 0, y: isFlipped ? bounds.height - thickness : 0, width: bounds.width, height: thickness
    )
    .intersection(dirtyRect).fill()
  }
}

final class Panel: NSView {
  var onResize: (() -> Void)?
  override func resizeSubviews(withOldSize oldSize: NSSize) {
    super.resizeSubviews(withOldSize: oldSize)
    onResize?()
  }
  var edges: CGRectEdge?
  var fill: NSColor
  init(_ color: NSColor) {
    fill = color
    super.init(frame: .zero)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func draw(_ dirtyRect: NSRect) {
    fill.setFill()
    // A dirty rect may extend past this view on current AppKit SDKs.
    dirtyRect.intersection(bounds).fill()
    if let edges {
      Design.rule.setFill()
      drawRule(bounds, edges)
    }
  }
  private func drawRule(_ rect: NSRect, _ edge: CGRectEdge) {
    let slice = rect.divided(atDistance: 1, from: edge).slice
    slice.fill()
  }
}
final class SidebarRow: NSTableRowView {
  override var isSelected: Bool {
    didSet { if oldValue != isSelected { subviews.forEach(applySelection) } }
  }
  override func didAddSubview(_ subview: NSView) {
    super.didAddSubview(subview)
    applySelection(subview)
  }
  private func applySelection(_ view: NSView) {
    if let cell = view as? SchemaCell {
      cell.rowSelected = isSelected
    } else if let field = (view as? NSTableCellView)?.textField {
      field.textColor = isSelected ? Design.accent : Design.text
      field.font = .systemFont(ofSize: 13, weight: isSelected ? .semibold : .medium)
    }
  }
  override var interiorBackgroundStyle: NSView.BackgroundStyle {
    NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
      ? super.interiorBackgroundStyle : .normal
  }
  override func drawSelection(in dirtyRect: NSRect) {
    if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
      super.drawSelection(in: dirtyRect)
      return
    }
    Design.selectedRow.setFill()
    let inset: CGFloat = bounds.height > 34 ? 8 : 5
    NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 0), xRadius: inset, yRadius: inset).fill()
  }
}
class Button: NSButton {
  var makeContext: (() -> NSMenu?)?
  override func menu(for event: NSEvent) -> NSMenu? { makeContext?() ?? super.menu(for: event) }
  enum Style { case action, icon, primary, connection, tab, section }
  var style: Style = .action { didSet { needsDisplay = true } }
  var alignsLeading = false
  var iconSize: CGFloat = 15
  // 工作台的 SVG 和系统符号使用同一套前景状态，不影响带文字按钮和标签。
  var actionTint: NSColor {
    guard isEnabled else { return Design.glyph }
    return contentTintColor ?? (selected ? Design.accent : Design.glyph)
  }
  var actionOpacity: CGFloat {
    if !isEnabled { return NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.6 : 0.38 }
    return isHighlighted ? 0.65 : 1
  }
  func iconBox(_ x: CGFloat, _ y: CGFloat) {
    box(x, y, ToolbarGeometry.button, ToolbarGeometry.button)
  }
  var replacesIcon: Bool { false }
  func iconInset(for width: CGFloat) -> CGFloat {
    if alignsLeading { return 11 }
    return max(6, round((bounds.width - trailingInset - (disclosure ? 15 : 0)
      - width - (symbol.isEmpty ? 0 : 22)) / 2))
  }
  var trailingInset: CGFloat = 0
  var topIndicator = false
  var disclosure = false
  private func iconImage() -> NSImage? {
    if symbol == "textformat" {
      if #available(macOS 14, *) {
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
          .withLocale(Locale(identifier: "en"))
      }
      return NSImage(systemSymbolName: "character.cursor.ibeam", accessibilityDescription: nil)
    }
    return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
  }
  var selected = false { didSet { needsDisplay = true } }
  var symbol = "", tracking: NSTrackingArea?, hover = false
  var hoverChanged: (() -> Void)?
  var block: () -> Void = {}
  override var intrinsicContentSize: NSSize {
    if title.isEmpty { return NSSize(width: 30, height: 30) }
    let width = (title as NSString).size(withAttributes: [
      .font: font ?? NSFont.systemFont(ofSize: 12)
    ]).width
    return NSSize(width: ceil(width) + (symbol.isEmpty ? 20 : 42), height: 30)
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let region = NSTrackingArea(
      rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self, userInfo: nil)
    addTrackingArea(region)
    tracking = region
  }
  override func mouseEntered(with event: NSEvent) {
    hover = true
    hoverChanged?()
    needsDisplay = true
  }
  override func mouseExited(with event: NSEvent) {
    hover = false
    hoverChanged?()
    needsDisplay = true
  }
  override func draw(_ dirtyRect: NSRect) {
    let pressed = isEnabled && isHighlighted
    let fill: NSColor
    if style == .tab || style == .connection || style == .section {
      fill =
        pressed
        ? Design.selectedRow
        : selected
          ? Design.canvas
          : hover ? NSColor.labelColor.withAlphaComponent(0.06) : .clear
    } else if style == .primary {
      fill = Design.primary.withAlphaComponent(
        !isEnabled ? 0.42 : pressed ? 0.72 : hover ? 0.91 : 1)
    } else if selected {
      fill = Design.active
    } else {
      fill = NSColor.labelColor.withAlphaComponent(pressed ? 0.13 : hover && isEnabled ? 0.065 : 0)
    }
    fill.setFill()
    let radius: CGFloat = style == .tab || style == .section ? 0 : style == .connection ? 7 : 5
    let shape = NSBezierPath(
      roundedRect: bounds.insetBy(
        dx: style == .connection ? 0.5 : 0,
        dy: style == .connection ? 0.5 : 0), xRadius: radius, yRadius: radius)
    shape.fill()
    if style == .connection && selected {
      Design.rule.setStroke()
      shape.lineWidth = 1
      shape.stroke()
    }
    if (style == .tab || style == .section) && selected {
      Design.primary.setFill()
      let inset: CGFloat = style == .section ? 7 : 0
      NSRect(
        x: inset, y: isFlipped == topIndicator ? 0 : bounds.height - 2,
        width: bounds.width - 2 * inset, height: 2
      ).fill()
    }
    // 工具栏模板由 ToolButton 绘制，局部操作只需居中绘制符号。
    guard !title.isEmpty || !symbol.isEmpty || disclosure else { return }
    if style == .icon {
      drawSymbol(at: bounds.midX, tint: actionTint, opacity: actionOpacity)
      return
    }
    let textColor: NSColor =
      style == .primary
      ? .white
      : !isEnabled
        ? .disabledControlTextColor
        : selected ? Design.accent : style == .action ? Design.text : Design.muted
    let tint: NSColor = style == .primary || !isEnabled
      ? textColor : contentTintColor ?? (selected ? Design.accent : Design.muted)
    let attrs: [NSAttributedString.Key: Any] = [
      .font: font ?? NSFont.systemFont(ofSize: 12), .foregroundColor: textColor,
    ]
    let size = (title as NSString).size(withAttributes: attrs)
    if disclosure,
      let chevron = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
        .withSymbolConfiguration(
          .init(pointSize: 9, weight: .medium).applying(.init(paletteColors: [tint])))
    {
      chevron.draw(
        in: NSRect(
          x: bounds.width - 16, y: round(bounds.midY - chevron.size.height / 2),
          width: chevron.size.width, height: chevron.size.height),
        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
    let inset = iconInset(for: size.width)
    if !symbol.isEmpty, !replacesIcon {
      drawSymbol(at: title.isEmpty ? bounds.midX : inset + 8, tint: tint)
    }
    if !title.isEmpty {
      let x = inset + (symbol.isEmpty ? 0 : 22)
      let para = NSMutableParagraphStyle()
      para.lineBreakMode = .byTruncatingTail
      var textAttrs = attrs
      textAttrs[.paragraphStyle] = para
      (title as NSString).draw(
        in: NSRect(
          x: x, y: round(bounds.midY - size.height / 2),
          width: max(1, bounds.width - trailingInset - x - 5),
          height: ceil(size.height) + 1), withAttributes: textAttrs)
    }
  }
  private func drawSymbol(at x: CGFloat, tint: NSColor, opacity: CGFloat = 1) {
    let config = NSImage.SymbolConfiguration(pointSize: iconSize - 1, weight: .medium)
      .applying(.init(paletteColors: [tint]))
    guard let img = iconImage()?.withSymbolConfiguration(config) else { return }
    let scale = iconSize / max(img.size.width, img.size.height)
    let w = img.size.width * scale, h = img.size.height * scale
    img.draw(
      in: NSRect(x: round(x - w / 2), y: round(bounds.midY - h / 2), width: w, height: h),
      from: .zero, operation: .sourceOver, fraction: opacity, respectFlipped: true, hints: nil)
  }
  convenience init(
    icon symbol: String, tip: String, shortcut: String? = nil, action: @escaping () -> Void
  ) {
    self.init("", symbol, tip: tip, shortcut: shortcut, action: action)
    style = .icon
    iconSize = symbol == "chevron.left" || symbol == "chevron.right"
      ? ToolbarGeometry.navigationIcon : ToolbarGeometry.localIcon
  }
  convenience init(
    _ title: String, _ symbol: String = "", tip: String? = nil, shortcut: String? = nil,
    action: @escaping () -> Void
  ) {
    self.init(frame: .zero)
    self.title = title
    self.block = action
    isBordered = false
    self.symbol = symbol
    focusRingType = .exterior
    font = .systemFont(ofSize: 12, weight: .medium)
    setButtonType(.momentaryPushIn)
    let description = tip ?? title
    if !symbol.isEmpty {
      image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
      imagePosition = title.isEmpty ? .imageOnly : .imageLeading
    }
    setAccessibilityLabel(description)
    if let shortcut {
      Shortcuts.shared.hints.watch(self, title: description, ids: [shortcut])
    } else {
      toolTip = description
    }
    target = self
    self.action = #selector(performAction)
    sizeToFit()
  }
  required init?(coder: NSCoder) { fatalError() }
  override init(frame: NSRect) { super.init(frame: frame) }
  @objc func performAction() { block() }
}
func label(_ text: String, _ size: CGFloat = InterfaceType.body, _ weight: NSFont.Weight = .regular)
  -> NSTextField
{
  let view = NSTextField(labelWithString: text)
  view.font = .systemFont(ofSize: size, weight: weight)
  view.lineBreakMode = .byTruncatingTail
  view.maximumNumberOfLines = 1
  view.sizeToFit()
  return view
}
func field(_ initial: String = "", _ placeholder: String = "") -> NSTextField {
  let f = NSTextField(string: initial)
  f.bezelStyle = .roundedBezel
  f.placeholderString = placeholder
  f.setAccessibilityLabel(placeholder)
  return f
}
func popup(_ items: [String], _ selected: String = "") -> NSPopUpButton {
  let p = NSPopUpButton()
  p.addItems(withTitles: items)
  if !selected.isEmpty { p.selectItem(withTitle: selected) }
  p.font = .systemFont(ofSize: 12)
  return p
}
extension NSView {
  func add(_ views: NSView...) { for v in views { addSubview(v) } }
  func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
    frame = NSRect(x: x, y: y, width: max(0, w), height: max(0, h))
  }
}
func bar(_ v: NSView, _ views: [NSView], x: CGFloat = 8, h: CGFloat = 36, gap: CGFloat = 4) {
  var left = x
  for item in views {
    if item.superview !== v { v.addSubview(item) }
    let w = max(28, item.intrinsicContentSize.width + 2)
    item.box(left, (h - 28) / 2, w, 28)
    left += w + gap
  }
}
func scrollPane(_ doc: NSView, horizontal: Bool = true) -> NSScrollView {
  let s = NSScrollView()
  s.hasVerticalScroller = true
  s.hasHorizontalScroller = horizontal
  s.autohidesScrollers = true
  s.documentView = doc
  return s
}
func alert(_ title: String, _ info: String = "", confirm: String? = nil) -> Bool {
  CompactAlert(title, info, confirm: confirm).run()
}
func notice(_ title: String, _ info: String = "") { _ = alert(title, info) }
func clipboard(_ s: String) {
  NSPasteboard.general.clearContents()
  NSPasteboard.general.setString(s, forType: .string)
}
struct PierError: LocalizedError {
  let message: String
  var errorDescription: String? { displayError(message) }
  let policy: Bool, serverReply: Bool
  var expired: Bool { message == "结果已过期，请重新执行" }
  var serviceOffline: Bool { message == "服务未运行" }
  // 只有后台明确拒绝旧租约才判定失效。结果过期、提交超时不能推断会话状态。
  var invalidLease: Bool {
    guard serverReply else { return false }
    switch serviceKeys[message] {
    case "server.expired", "server.session": return true
    default: return false
    }
  }
  init(_ m: String, policy: Bool = false, serverReply: Bool = false) {
    message = m
    self.policy = policy
    self.serverReply = serverReply
  }
}
enum RPC {
  static var engine: URL {
    return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sqlpier")
  }
  /// Use the private channel or bundled signed helper. No user query, path or
  /// password is passed on argv.
  static func call(_ request: Object) throws -> Any {
    try invoke(request, cancellation: nil)
  }

  /// 只允许结果读取及其独立的只读字段补取取消等待，不触碰编辑器或写入通道。
  static func readResult(_ request: Object, progress: Progress?) throws -> Any {
    guard ["cell", "page", "resultPage", "desktop.1.tableField"].contains(request.str("op")) else {
      throw PierError(L("ui.invalid_result"))
    }
    if progress?.isCancelled == true { throw CancellationError() }
    return try invoke(request, cancellation: progress)
  }

  /// The bundled client reads a bounded prefix of the requested immutable pages.
  /// It can be cancelled without signalling the query or its service.
  static func cachedPages(_ source: ResultPage, indices: [Int], progress: Progress) throws
    -> [Object]
  {
    if progress.isCancelled { throw CancellationError() }
    let batch: Object = ["job": source.job, "set": source.set, "pages": indices]
    guard let pages = try invoke(["op": "pageBatch", "batch": batch], cancellation: progress) as? [Object]
    else {
      throw PierError(L("ui.invalid_result"))
    }
    return pages
  }

  static func readOutput(_ pipe: Pipe, client: Process, cancellation: Progress?) throws -> Data {
    guard let cancellation else { return pipe.fileHandleForReading.readDataToEndOfFile() }
    let stop: @Sendable () -> Void = { [weak client] in
      if let client, client.isRunning { client.terminate() }
    }
    cancellation.cancellationHandler = stop
    defer { cancellation.cancellationHandler = nil }
    if cancellation.isCancelled { stop() }
    let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
    if cancellation.isCancelled {
      client.waitUntilExit()
      throw CancellationError()
    }
    return bytes
  }

  /// Keep the final immutable request and its exact encoded frame together.
  struct Prepared {
    let request: Object
    fileprivate let data: Data
    init(_ request: Object) throws {
      self.request = request
      data = try RPC.frame(request)
    }

    func send(duringTermination: Bool, _ completion: @escaping (Result<Any, Error>) -> Void) {
      RPC.deliver(request, duringTermination: duringTermination, prepared: self, completion)
    }
  }

  private static func execution(_ op: String) -> Bool {
    op == "start" || op == "query" || op == "schemaRead"
  }

  /// One byte is reserved for the newline read by the private service.
  static func frame(_ request: Object) throws -> Data {
    var wire = request
    let op = request.str("op")
    if op == "start", request["uploadJob"] != nil {
      wire["op"] = "desktop.1.fieldWrite"
    } else if execution(op) { wire["op"] = "desktop.1." + op }
    let data = try JSONSerialization.data(
      withJSONObject: wire, options: [.withoutEscapingSlashes])
    guard data.count < 12 << 20 else { throw PierError(L("ui.request_too_large")) }
    return data
  }

  // JSONSerialization 会丢掉字符串开头的 U+FEFF。serde_json 原样输出该字符，
  // 只对包含它的响应使用保留原文的解码，普通结果页仍走批量解析。
  private static let marker = Data("\u{feff}".utf8)
  static func decodeReply(_ bytes: Data) throws -> Object {
    if bytes.range(of: marker) != nil {
      return try JSONDecoder().decode([String: ReplyValue].self, from: bytes).mapValues(\.value)
    }
    guard let reply = try JSONSerialization.jsonObject(with: bytes) as? Object else {
      throw PierError(L("ui.invalid_result"))
    }
    return reply
  }

  private struct ReplyValue: Decodable {
    let value: Any
    init(from decoder: Decoder) throws {
      let item = try decoder.singleValueContainer()
      if item.decodeNil() { value = NSNull() }
      else if let text = try? item.decode(String.self) { value = text }
      else if let flag = try? item.decode(Bool.self) { value = flag }
      else if let n = try? item.decode(Int64.self) { value = NSNumber(value: n) }
      else if let n = try? item.decode(UInt64.self) { value = NSNumber(value: n) }
      else if let n = try? item.decode(Double.self) { value = NSNumber(value: n) }
      else if let list = try? item.decode([ReplyValue].self) { value = list.map(\.value) }
      else { value = try item.decode([String: ReplyValue].self).mapValues(\.value) }
    }
  }

  private static func invoke(_ request: Object, cancellation: Progress?) throws -> Any {
    try invoke(Prepared(request), cancellation: cancellation)
  }

  private static func invoke(_ packet: Prepared, cancellation: Progress?, allowLaunch: Bool = true) throws -> Any {
    let request = packet.request
    let data = packet.data
    // Status must never launch the daemon. Use a fresh one-shot connection
    // for stop so it always wakes the listener, even with idle channels.
    let op = request.str("op")
    func checked(_ reply: Object) throws -> Any {
      if execution(op), reply.str("error") == "未知动作" {
        throw PierError(L("query.incompatible"), serverReply: true)
      }
      return try checkedReply(reply)
    }
    if !["status", "desktopPrepare", "stop", "desktopQuit", "receipt"].contains(op) {
      // Existing handles can only be served by the original instance.
      let prepare = allowLaunch && op != "pageBatch" && request["job"] == nil
        && request["catalog"] == nil && request.str("lease").isEmpty
        && !["close", "checkReconnect", "configureMcpHttp"].contains(op)
      if let response = try DesktopChannelPool.shared.exchange(
        data, progress: cancellation, prepare: prepare ? DesktopService.shared.prepare : nil)
      {
        return try checked(response)
      }
    }
    let proc = Process()
    let stdin = Pipe()
    let stdout = Pipe()
    let stderr = Pipe()
    proc.executableURL = engine
    proc.arguments = ["desktop-rpc"]
    proc.standardInput = stdin
    proc.standardOutput = stdout
    proc.standardError = stderr
    try proc.run()
    try stdin.fileHandleForWriting.write(contentsOf: data)
    try stdin.fileHandleForWriting.close()
    let bytes = try readOutput(stdout, client: proc, cancellation: cancellation)
    let err = stderr.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else { throw transportError(err) }
    return try checked(decodeReply(bytes))
  }

  static func transportError(_ stderr: Data) -> PierError {
    let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(
      in: .whitespacesAndNewlines)
    let first = String(message.prefix { !$0.isNewline })
    let reason = first.hasPrefix("Error: ") ? String(first.dropFirst(7)) : first
    return PierError(serviceKeys[reason] != nil ? reason : message)
  }

  private static func policyMessage(_ response: Object) -> String {
    let key = "error.policy." + response.str("reason")
    let detail = L(key)
    guard detail != key else { return L("error.policy") }
    let position = response.num("position")
    guard position > 0 else { return detail }
    return L("error.policy.position", ["position": String(position), "detail": detail])
  }
  static func checkedReply(_ response: Object) throws -> Any {
    guard response.flag("ok") else {
      let code = response.str("code")
      // A failed worker can lose the acknowledgement after the server ran SQL.
      // Keep receipt recovery and the uncertain-save UI active in that case.
      throw PierError(
        code == "read_policy" ? policyMessage(response) : response.str("error"),
        policy: code == "read_policy", serverReply: code != "outcome_unknown")
    }
    return response["data"] ?? NSNull()
  }
  static func send(_ req: Object, _ completion: @escaping (Result<Any, Error>) -> Void) {
    deliver(req, duringTermination: req.str("op") == "close", completion)
  }

  /// 观察已有后台。常驻通道不可用时只允许不会启动服务的 desktop-rpc。
  static func observeActivity(_ request: Object, _ completion: @escaping (Result<Any, Error>) -> Void) {
    precondition(["activity", "audit", "auditPage", "list"].contains(request.str("op")))
    deliver(request, duringTermination: false, allowLaunch: false, completion)
  }
  static func page(
    _ request: Object, cancellation: Progress?, _ completion: @escaping (Result<Any, Error>) -> Void
  ) {
    guard let cancellation else { send(request, completion); return }
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result { try readResult(request, progress: cancellation) }
      DispatchQueue.main.async { completion(result) }
    }
  }
  static func catalog(_ req: Object, _ completion: @escaping (Result<Any, Error>) -> Void) {
    deliver(req, duringTermination: true, completion)
  }
  private static func deliver(
    _ req: Object, duringTermination: Bool, prepared: Prepared? = nil, allowLaunch: Bool = true,
    _ completion: @escaping (Result<Any, Error>) -> Void
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result { try invoke(prepared ?? Prepared(req), cancellation: nil, allowLaunch: allowLaunch) }
      let tracked = ["start", "receipt", "close"].contains(req.str("op")) ? req : nil
      let finish = {
        if let tracked {
          (NSApp?.delegate as? App)?.desktopLeases.received(tracked, result)
        }
        completion(result)
      }
      // Termination runs a nested loop. Replies that release jobs and leases
      // must be able to arrive even when terminate(_:) owns the main queue.
      if duringTermination {
        RunLoop.main.perform(inModes: [.default, .common, .modalPanel]) { finish() }
        CFRunLoopWakeUp(CFRunLoopGetMain())
      } else {
        DispatchQueue.main.async { finish() }
      }
    }
  }
  static func doCall(_ req: Object, _ then: @escaping (Any) -> Void = { _ in }) {
    send(req) { result in
      switch result {
      case .success(let v): then(v)
      case .failure(let e): notice(L("ui.request_failed"), e.localizedDescription)
      }
    }
  }
}
class Form: NSView {
  let width: CGFloat
  var cursor: CGFloat = 2
  override var isFlipped: Bool { true }
  init(_ w: CGFloat = 450) {
    width = w
    super.init(frame: NSRect(x: 0, y: 0, width: w, height: 20))
  }
  required init?(coder: NSCoder) { fatalError() }
  func row(_ name: String, _ control: NSView, height: CGFloat = 28) {
    let l = label(name, 12, .medium)
    l.alignment = .right
    l.toolTip = name
    let inset: CGFloat = name.isEmpty ? 0 : 130
    l.textColor = Design.glyph
    let labelHeight = min(height, ceil(l.intrinsicContentSize.height))
    l.box(0, cursor + floor((height - labelHeight) / 2), 118, labelHeight)
    let native = (control as? NSControl)?.intrinsicContentSize.height ?? 0
    let fitted = native > 0 ? min(height, ceil(native)) : height
    control.box(inset, cursor + floor((height - fitted) / 2), width - inset, fitted)
    control.setAccessibilityLabel(name.isEmpty ? (control as? NSButton)?.title ?? "SQLPier" : name)
    add(l, control)
    cursor += height + DialogActions.gap
    frame.size.height = cursor - DialogActions.gap + 2
  }
}
final class Strip: NSScrollView {
  private let content = NSView()
  var connections = false
  var closeTab: ((Button) -> Void)?
  var closeConnection: ((Int) -> Void)?
  var itemHeight: CGFloat {
    connections ? 28 : closeTab != nil ? Design.size("tabs", "height", 32) : 30
  }
  override init(frame: NSRect) {
    super.init(frame: frame)
    drawsBackground = false
    hasHorizontalScroller = true
    autohidesScrollers = true
    scrollerStyle = .overlay
    documentView = content
  }
  required init?(coder: NSCoder) { fatalError() }
  private(set) var buttons = [Button]()
  private var closers = [Button?]()

  func populate(_ views: [Button], selected: Int) {
    content.subviews.forEach { $0.removeFromSuperview() }
    buttons = views
    closers = Array(repeating: nil, count: views.count)
    for (i, button) in views.enumerated() {
      button.style = connections ? .connection : .tab
      button.topIndicator = closeTab != nil
      if button.symbol != "circle.fill" { button.iconSize = connections ? 14 : 13 }
      content.addSubview(button)
      guard i < views.count - 1,
        (closeConnection != nil || closeTab != nil) else { continue }
      let close = Button(
        "", "xmark", tip: L(connections ? "ui.disconnect" : "ui.close_tab"),
        shortcut: connections ? nil : "ui.close_tab"
      ) { [weak self, weak button] in
        guard let self, let button, button.superview === self.content else { return }
        if let closeConnection = self.closeConnection { closeConnection(i) }
        else { self.closeTab?(button) }
      }
      close.iconSize = 9
      close.contentTintColor = Design.muted
      closers[i] = close
      if closeTab != nil {
        button.hoverChanged = { [weak self, weak button, weak close] in
          guard let button, let close else { return }
          self?.scheduleCloserUpdate(button, close)
        }
        close.hoverChanged = button.hoverChanged
      }
    }
    for close in closers.compactMap({ $0 }) { content.addSubview(close) }
    selectButton(selected, initial: true)
  }

  private func closer(for index: Int) -> Button? {
    closers.indices.contains(index) ? closers[index] : nil
  }

  private func scheduleCloserUpdate(_ button: Button, _ close: Button) {
    DispatchQueue.main.async { [weak button, weak close] in
      guard let button, let close else { return }
      close.isHidden = !button.selected && !button.hover && !close.hover
    }
  }

  /// 结构不变时保留原生控件、快捷键提示及在途进度，悬停不改变标签宽度。
  func selectButton(_ selected: Int, initial: Bool = false) {
    var x: CGFloat = 0
    let height = itemHeight
    for (i, button) in buttons.enumerated() {
      let close = closer(for: i)
      var width = button.frame.width
      if initial || button.selected != (i == selected) {
        button.selected = i == selected
        button.trailingInset = close == nil ? 0 : 24
        button.font = .systemFont(ofSize: 12, weight: button.selected ? .semibold : .regular)
        button.setAccessibilityValue(button.selected ? 1 : 0)
        width = min(245, max(30, button.intrinsicContentSize.width + button.trailingInset))
      }
      button.box(x, 0, width, height)
      x += width
      close?.box(x - 25, floor((height - 22) / 2), 22, 22)
      if closeTab != nil, let close {
        close.isHidden = !button.selected && !button.hover && !close.hover
      }
      x += connections ? 4 : 1
    }
    content.frame.size = NSSize(width: x, height: height)
    if buttons.indices.contains(selected) { content.scrollToVisible(buttons[selected].frame) }
  }
}
