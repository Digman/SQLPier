import AppKit

private final class FormPanel: ToolPanel {
  override func cancelOperation(_ sender: Any?) { (delegate as? FormDialog)?.back() }
}

/// Tools use a standard title bar. Short, synchronous decisions may use run().
/// Never wait for a database or a network request inside a modal loop.
final class FormDialog: NSObject, NSWindowDelegate {
  let panel: ToolPanel
  let root = Panel(Design.canvas)
  let cancel = NSButton(), apply = NSButton()
  var submit: (() -> Void)?
  private var requiredFields = [NSTextField]()

  init(_ title: String, _ info: String, confirm: String?, content: NSView,
       symbol: String? = nil, defaultAction: Bool = false,
       tool: Bool = false, resizable: Bool = false) {
    let inset = DialogActions.inset
    let width = max(356, content.frame.width + inset * 2)
    let leading = inset + (symbol == nil || tool ? 0 : 30)
    let labelWidth = width - leading - inset
    let text = NSTextField(wrappingLabelWithString: info)
    text.font = InterfaceType.actionFont
    text.isSelectable = true
    text.textColor = Design.muted
    let noteBounds = NSRect(x: 0, y: 0, width: labelWidth, height: 1000)
    let noteHeight = info.isEmpty ? 0 : ceil(text.cell?.cellSize(forBounds: noteBounds).height ?? 17) + 3
    let top: CGFloat = tool ? 14 : 36
    let header = top + 12 + noteHeight
    let footer: CGFloat = 62
    let screen = NSApp.keyWindow?.screen?.visibleFrame.height ?? 820
    let areaHeight = min(max(128, screen - header - footer - 96), content.frame.height)
    let height = header + areaHeight + footer
    panel = FormPanel(
      contentRect: NSRect(x: 0, y: 0, width: width, height: height),
      styleMask: tool ? (resizable ? [.titled, .resizable] : [.titled]) : [.titled, .fullSizeContentView],
      backing: .buffered, defer: false)
    super.init()
    panel.isReleasedWhenClosed = false
    panel.contentView = root
    panel.delegate = self
    panel.title = title
    panel.titleVisibility = tool ? .visible : .hidden
    panel.titlebarAppearsTransparent = !tool
    panel.isMovableByWindowBackground = !tool
    if resizable { panel.contentMinSize = NSSize(width: width, height: height) }
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      panel.standardWindowButton(button)?.isHidden = !tool
    }
    if !tool, let symbol {
      let icon = NSImageView()
      icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      icon.symbolConfiguration = .init(pointSize: 16, weight: .medium)
      icon.contentTintColor = Design.accent
      icon.setAccessibilityElement(false)
      icon.box(inset, height - 35, 22, 22)
      root.addSubview(icon)
    }
    let heading = label(title.hasSuffix("…") ? String(title.dropLast()) : title, InterfaceType.panelTitle, .semibold)
    heading.textColor = Design.text
    heading.box(leading, height - 35, labelWidth, 21)
    heading.toolTip = title
    if !tool { root.add(heading) }
    if !info.isEmpty {
      text.box(leading, height - top - noteHeight, labelWidth, noteHeight)
      text.autoresizingMask = [.width, .minYMargin]
      root.add(text)
    }
    if content.frame.height > areaHeight {
      let wrapper = scrollPane(content, horizontal: false)
      wrapper.box(inset, footer, width - 2 * inset, areaHeight)
      wrapper.autoresizingMask = [.width, .height]
      if resizable { content.autoresizingMask = .width }
      wrapper.drawsBackground = false
      wrapper.borderType = .noBorder
      root.add(wrapper)
      content.scroll(.zero)
    } else {
      content.frame.origin = NSPoint(x: (width - content.frame.width) * 0.5, y: footer)
      if resizable { content.autoresizingMask = [.width, .height] }
      root.add(content)
    }
    let bottom = Panel(Design.chrome)
    bottom.edges = .maxYEdge
    bottom.box(0, 0, width, 50)
    bottom.autoresizingMask = .width
    if resizable { root.onResize = { [weak self] in self?.layoutActions() } }
    root.addSubview(bottom)
    cancel.bezelStyle = .rounded
    cancel.title = L("ui.cancel")
    cancel.keyEquivalent = "\u{1b}"
    cancel.action = #selector(back)
    cancel.target = self
    apply.bezelStyle = .rounded
    apply.title = confirm ?? L("ui.close")
    apply.action = #selector(accept)
    apply.target = self
    // Changes to credentials and access grants still need an explicit click.
    if confirm == nil || defaultAction { apply.keyEquivalent = "\r" }
    if defaultAction && confirm != nil { apply.bezelColor = Design.primary }
    bottom.add(apply)
    if confirm != nil { bottom.add(cancel) }
    layoutActions()
    panel.initialFirstResponder = ([content] + content.subviews).first {
      (($0 as? NSTextField)?.isEditable == true || $0 is NSPopUpButton)
        && ($0 as? NSControl)?.isEnabled == true
    }
    panel.recalculateKeyViewLoop()
  }

  func layoutActions() {
    let row = DialogActions(width: root.bounds.width, centerY: 25)
    let buttons = [cancel, apply].filter { !$0.isHidden && $0.superview != nil }
    row.trailing(buttons.map {
      $0.font = InterfaceType.actionFont
      return ($0, max(84, ceil($0.intrinsicContentSize.width) + 8))
    })
  }

  func requireText(_ fields: [NSTextField]) {
    requiredFields = fields
    for input in fields {
      NotificationCenter.default.addObserver(self, selector: #selector(validateInput),
        name: NSControl.textDidChangeNotification, object: input)
      if input is NSComboBox {
        NotificationCenter.default.addObserver(self, selector: #selector(validateInput),
          name: NSComboBox.selectionDidChangeNotification, object: input)
      }
    }
    validateInput(nil)
  }
  @objc private func validateInput(_ notification: Notification?) {
    apply.isEnabled = requiredFields.allSatisfy {
      !$0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }
  @objc func accept() {
    guard apply.isEnabled else { return }
    if let submit { submit() } else { finish(.OK) }
  }
  @objc func back() {
    guard cancel.isEnabled, !panel.submitting else { return }
    finish(.cancel)
  }
  func finish(_ result: NSApplication.ModalResponse) {
    if panel.presented { panel.finishTool(result) }
    else if NSApp.modalWindow === panel { NSApp.stopModal(withCode: result) }
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    back()
    return false
  }
  func present(in ws: Workspace, retaining controller: AnyObject,
               finished: @escaping (NSApplication.ModalResponse) -> Void = { _ in }) {
    guard let owner = ws.owner, let tab = ws.current else { return }
    panel.present(in: owner, for: tab, retaining: controller, cancel: { [weak self] in self?.back() }) {
      [weak self] result in
      self?.submit = nil
      finished(result)
    }
  }
  func run() -> Bool { presentModal(panel) == .OK }
}

/// A single, contextual field for actions without an existing editable label.
func inputValue(_ title: String, detail: String, placeholder: String, action: String,
                symbol: String, initial: String = "", secure: Bool = false,
                defaultAction: Bool = true) -> String? {
  let input: NSTextField = secure ? NSSecureTextField() : field()
  input.bezelStyle = .roundedBezel
  input.placeholderString = placeholder
  input.setAccessibilityLabel(placeholder)
  input.stringValue = initial
  input.box(0, 0, Design.size("dialog", "width", 430) - 2 * DialogActions.inset,
    ceil(input.intrinsicContentSize.height))
  let form = FormDialog(title, detail, confirm: action, content: input,
    symbol: symbol, defaultAction: defaultAction)
  if !secure { form.requireText([input]) }
  defer { if secure { input.stringValue = "" } }
  return form.run() ? input.stringValue : nil
}

func presentModal(_ panel: NSPanel) -> NSApplication.ModalResponse {
  if let window = NSApp.keyWindow {
    let frame = window.frame
    panel.appearance = window.appearance
    panel.setFrameOrigin(
      NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
    panel.setFrame(panel.constrainFrameRect(panel.frame, to: window.screen), display: false)
  } else {
    panel.center()
  }
  #if SQLPIER_UI_TESTS
    if previewFolder != nil && (NSApp.delegate as? App)?.backgroundTests == true {
      panel.alphaValue = 0
      panel.ignoresMouseEvents = true
    }
  #endif
  let result = NSApp.runModal(for: panel)
  panel.orderOut(nil)
  return result
}

/// Short notices share one accessible button row. Confirmations always default
/// to cancellation, including keyboard Return, Escape and window close.
final class CompactAlert: NSObject, NSWindowDelegate {
  private final class NoticePanel: NSPanel {
    override func cancelOperation(_ sender: Any?) {
      NSApp.stopModal(withCode: .alertSecondButtonReturn)
    }
  }
  let panel: NSPanel
  let root = Panel(Design.chrome)
  let primary = NSButton(), cancel = NSButton()
  init(_ title: String, _ detail: String, confirm: String?, destructive: Bool = false) {
    primary.title = confirm ?? L("ui.ok")
    primary.hasDestructiveAction = destructive
    cancel.title = L("ui.cancel")
    for button in [primary, cancel] {
      button.bezelStyle = .rounded
      button.controlSize = .regular
      button.font = InterfaceType.actionFont
    }
    if destructive {
      let warning = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark
          ? NSColor(srgbRed: 1, green: 0.80, blue: 0.78, alpha: 1)
          : NSColor(srgbRed: 0.76, green: 0.13, blue: 0.12, alpha: 1)
      }
      primary.contentTintColor = warning
      primary.attributedTitle = NSAttributedString(
        string: primary.title,
        attributes: [
          .foregroundColor: warning,
          .font: InterfaceType.actionFont,
        ])
    }
    let inset = DialogActions.inset
    let iconSize = Design.size("dialog", "noticeIcon", 40)
    let textX = inset + iconSize + 12
    let actionWidth = max(80, ceil(primary.intrinsicContentSize.width) + 6)
    let backWidth = max(80, ceil(cancel.intrinsicContentSize.width) + 6)
    let buttonsWidth = actionWidth + (confirm == nil ? 0 : backWidth + DialogActions.gap)
    let width = max(Design.size("dialog", "noticeWidth", 368), buttonsWidth + inset * 2)
    let textWidth = width - textX - inset
    let contents = DesignRows()
    let heading = NSTextField(wrappingLabelWithString: title)
    heading.font = .systemFont(ofSize: InterfaceType.noticeTitle, weight: .semibold)
    heading.textColor = Design.text
    let description = NSTextField(wrappingLabelWithString: detail)
    description.textColor = Design.muted
    description.font = .systemFont(ofSize: InterfaceType.body)
    var y: CGFloat = 0
    for field in detail.isEmpty ? [heading] : [heading, description] {
      field.isSelectable = true
      field.isEditable = false
      field.maximumNumberOfLines = 0
      field.lineBreakMode = .byWordWrapping
      field.preferredMaxLayoutWidth = textWidth
      let height =
        ceil(
          field.cell?.cellSize(
            forBounds: NSRect(x: 0, y: 0, width: textWidth, height: CGFloat.greatestFiniteMagnitude)
          ).height ?? 18) + 1
      if y > 0 { y += 4 }
      field.box(0, y, textWidth, height)
      contents.add(field)
      y += height
    }
    contents.box(0, 0, textWidth, y)
    let visibleHeight = min(
      y, min(300, (NSApp.keyWindow?.screen?.visibleFrame.height ?? 750) * 0.45))
    let messageHeight = max(iconSize, visibleHeight)
    let h = ceil(inset + messageHeight + 58)
    panel = NoticePanel(
      contentRect: NSRect(x: 0, y: 0, width: width, height: h),
      styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    super.init()
    panel.delegate = self
    panel.title = title
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .alertPanel
    panel.contentView = root
    let icon = NSImageView(image: NSApp.applicationIconImage)
    icon.imageScaling = .scaleProportionallyUpOrDown
    icon.setAccessibilityElement(false)
    icon.box(inset, h - inset - iconSize, iconSize, iconSize)
    root.add(icon)
    if y > visibleHeight {
      let wrapper = scrollPane(contents, horizontal: false)
      wrapper.drawsBackground = false
      wrapper.borderType = .noBorder
      wrapper.box(textX, h - inset - visibleHeight, textWidth + inset, visibleHeight)
      root.add(wrapper)
      contents.scroll(.zero)
    } else {
      contents.box(textX, h - inset - ceil((messageHeight + y) * 0.5), textWidth, y)
      root.add(contents)
    }
    primary.target = self
    primary.action = #selector(accept)
    let row = DialogActions(width: width, centerY: 26)
    row.trailing(
      confirm == nil ? [(primary, actionWidth)] : [(cancel, backWidth), (primary, actionWidth)])
    root.add(primary)
    if confirm != nil {
      cancel.target = self
      cancel.action = #selector(back)
      cancel.keyEquivalent = "\r"
      root.add(cancel)
      panel.initialFirstResponder = cancel
      panel.defaultButtonCell = cancel.cell as? NSButtonCell
    } else {
      primary.keyEquivalent = "\r"
      panel.initialFirstResponder = primary
    }
  }
  @objc func accept() { NSApp.stopModal(withCode: .alertFirstButtonReturn) }
  @objc func back() { NSApp.stopModal(withCode: .alertSecondButtonReturn) }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    back()
    return false
  }
  func run() -> Bool { presentModal(panel) == .alertFirstButtonReturn }
}
