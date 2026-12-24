import AppKit

/// A regular modal input panel for synchronous user decisions only.
/// Never perform asynchronous work that requires a reply inside run().
final class FormDialog: NSObject, NSWindowDelegate {
  let panel: NSPanel
  let root = Panel(.windowBackgroundColor)
  let cancel = NSButton(), apply = NSButton()
  init(_ title: String, _ info: String, confirm: String?, content: NSView) {
    let width = max(476, content.frame.width + 52)
    let text = NSTextField(wrappingLabelWithString: info)
    text.font = .systemFont(ofSize: InterfaceType.body)
    text.isSelectable = true
    text.textColor = .secondaryLabelColor
    let noteHeight =
      info.isEmpty
      ? CGFloat(0)
      : max(
        24,
        ceil(
          (info as NSString).boundingRect(
            with: NSSize(width: width - 52, height: 1000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: InterfaceType.body)]
          ).height) + 12)
    let screen = NSApp.keyWindow?.screen?.visibleFrame.height ?? 820
    let allowed = max(142, screen - 255 - noteHeight)
    let areaHeight = min(allowed, content.frame.height)
    let height = areaHeight + noteHeight + 140
    panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: width, height: height),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    super.init()
    panel.isReleasedWhenClosed = false
    panel.contentView = root
    panel.delegate = self
    panel.title = "SQLPier"
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.animationBehavior = .alertPanel
    let heading = label(title, InterfaceType.panelTitle, .semibold)
    heading.box(26, height - 32, width - 52, 28)
    heading.toolTip = title
    root.add(heading)
    if !info.isEmpty {
      text.box(26, height - 38 - noteHeight, width - 52, noteHeight)
      root.add(text)
    }
    if content.frame.height > areaHeight {
      let wrapper = scrollPane(content, horizontal: false)
      wrapper.box(24, 80, width - 48, areaHeight)
      wrapper.drawsBackground = false
      wrapper.borderType = .noBorder
      root.add(wrapper)
      content.scroll(.zero)
    } else {
      content.frame.origin = NSPoint(x: (width - content.frame.width) * 0.5, y: 80)
      root.add(content)
    }
    let separator = NSBox()
    separator.boxType = .separator
    separator.box(0, 58, width, 1)
    cancel.bezelStyle = .rounded
    cancel.title = L("ui.cancel")
    cancel.keyEquivalent = "\u{1b}"
    cancel.action = #selector(back)
    cancel.target = self
    apply.bezelStyle = .rounded
    apply.title = confirm ?? L("ui.close")
    apply.action = #selector(accept)
    apply.target = self
    // Require an explicit click for SQL execution and deletion.
    if confirm == nil || confirm == L("ui.ok_2") { apply.keyEquivalent = "\r" }
    let buttonWidth = max(98, ceil(apply.intrinsicContentSize.width) + 8)
    let row = DialogActions(width: width, centerY: 29)
    row.trailing(confirm == nil ? [(apply, buttonWidth)] : [(cancel, 110), (apply, buttonWidth)])
    root.add(separator, apply)
    if confirm != nil { root.add(cancel) }
    panel.initialFirstResponder = ([content] + content.subviews).first {
      ($0 as? NSTextField)?.isEditable == true || $0 is NSPopUpButton
    }
  }
  @objc func accept() { NSApp.stopModal(withCode: .OK) }
  @objc func back() { NSApp.stopModal(withCode: .cancel) }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    back()
    return false
  }
  func run() -> Bool { presentModal(panel) == .OK }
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
