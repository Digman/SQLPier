import AppKit

/// New tables and existing tables share the same header, field toolbar and SQL split.
struct TableDesignLayout {
  let width: CGFloat
  let height: CGFloat
  var toolbarY: CGFloat { height - 123 }
  var contentTop: CGFloat { height - 94 }

  init(_ view: NSView) {
    width = view.bounds.width
    height = view.bounds.height
  }

  func header(_ heading: NSTextField, name: NSTextField, noteLabel: NSTextField, note: NSTextField,
              target: NSTextField, tabs: NSSegmentedControl, count: NSTextField,
              retry: Button? = nil, reload: Button? = nil) {
    let options = tabs.segmentCount > TableSections.optionsPage
    let labelHeight = ceil(heading.intrinsicContentSize.height)
    heading.box(20, height - 29 - labelHeight / 2, ceil(heading.intrinsicContentSize.width) + 6, labelHeight)
    let end = width - (retry?.isHidden == false ? 130 : 22)
    let targetWidth = options ? min(218, width * 0.21) : 250
    target.alignment = .right
    let targetHeight = ceil(target.intrinsicContentSize.height)
    target.box(end - targetWidth, height - 29 - targetHeight / 2, targetWidth, targetHeight)
    retry?.box(width - 120, height - 41, 99, 27)
    let nameX = max(68, heading.frame.maxX + 4)
    let space = target.frame.minX - nameX
    let showNote = options && !note.isHidden
    name.box(nameX, height - 43, showNote ? floor(space * 0.39) : space - 12, 28)
    if showNote {
      noteLabel.box(name.frame.maxX + 16, heading.frame.minY, ceil(noteLabel.intrinsicContentSize.width) + 4, labelHeight)
      let x = noteLabel.frame.maxX + 4
      note.box(x, height - 43, target.frame.minX - x - 12, 28)
    }
    tabs.box(17, height - 85, min(width - 41, TableSections.width(options: options)), 30)
    reload?.iconBox(width - 46, height - 84)
    count.alignment = .right
    let right = reload.map { $0.frame.minX - 8 } ?? (width - 19)
    let countHeight = ceil(count.intrinsicContentSize.height)
    count.box(tabs.frame.maxX + 9, tabs.frame.midY - countHeight / 2, right - tabs.frame.maxX - 9, countHeight)
  }

  func toolbar(_ buttons: [Button], advanced: Button? = nil) {
    var x: CGFloat = 17
    for button in buttons where !button.isHidden {
      let w = button.style == .icon ? ToolbarGeometry.button : button.intrinsicContentSize.width + 5
      button.box(x, toolbarY, w, ToolbarGeometry.button)
      x += w + DialogActions.iconGap
    }
    if let advanced {
      let w = advanced.intrinsicContentSize.width
      advanced.box(width - 17 - w, toolbarY, w, ToolbarGeometry.button)
    }
  }

  func gridFrame(bottom: CGFloat, toolbar: Bool = true) -> NSRect {
    let top = toolbar ? toolbarY - 8 : contentTop
    return NSRect(x: 20, y: bottom, width: max(1, width - 40), height: max(1, top - bottom))
  }

  @discardableResult
  func preview(_ pane: NSScrollView, title: Button, grip: PreviewGrip, copy: Button,
               collapsed: Bool, preferred: CGFloat?, wide: Bool = false, storage: Bool = false) -> CGFloat {
    let limit = storage ? max(68, height - 467) : max(78, height - 325)
    let h = min(max(78, preferred ?? min(198, floor(height * 0.2))), limit)
    let hide = collapsed && !wide
    let bottom = wide ? contentTop : hide ? 96 : h + 102
    grip.isHidden = hide || wide
    grip.box(20, bottom - 8, width - 40, 8)
    pane.isHidden = hide
    title.symbol = hide ? "chevron.right" : "chevron.down"
    title.needsDisplay = true
    title.box(15, bottom - 38, title.intrinsicContentSize.width + 6, 28)
    copy.iconBox(width - 46, bottom - 38)
    pane.box(20, 61, width - 40, max(0, bottom - 102))
    pane.documentView?.frame.size.width = pane.contentSize.width
    return bottom
  }

  func footer(_ actions: [(NSButton, CGFloat)], status: NSTextField, locate: Button?) {
    let edge = DialogActions(width: width, centerY: 29).trailing(actions)
    locate?.iconBox(16, 15)
    let start: CGFloat = locate?.isHidden == false ? 50 : 21
    let h = ceil(status.intrinsicContentSize.height)
    status.box(start, 29 - h / 2, edge - start - DialogActions.gap, h)
  }
}
