import AppKit

/// Use the editor's UTF-16 line offsets, including CRLF and a final empty line.
final class EditorLineJump: NSBox, NSTextFieldDelegate {
  private weak var editor: Editor?
  private var offsets = [Int]()
  let entry = field()
  private let caption = label(L("menu.line"), 12, .medium)

  static func show(in parent: NSView, editor: Editor, offsets: [Int]) {
    guard let scroll = editor.enclosingScrollView, let window = editor.window else { return }
    if let active = parent.subviews.compactMap({ $0 as? EditorLineJump }).first {
      if active.entry.currentEditor() == nil { window.makeFirstResponder(active.entry) }
      active.entry.currentEditor()?.selectAll(nil)
      return
    }
    let view = EditorLineJump()
    view.editor = editor
    view.offsets = offsets
    view.boxType = .custom
    view.titlePosition = .noTitle
    view.contentViewMargins = .zero
    view.fillColor = Design.chrome
    view.borderWidth = 1
    view.borderColor = Design.rule
    view.cornerRadius = 8
    let width = min(228, max(144, scroll.frame.width - 24))
    let y = parent.isFlipped ? scroll.frame.minY + 8 : scroll.frame.maxY - 50
    view.box(scroll.frame.maxX - width - 12, y, width, 42)
    view.autoresizingMask = [.minXMargin, parent.isFlipped ? .maxYMargin : .minYMargin]
    view.caption.textColor = Design.glyph
    let left = min(width - 91, view.caption.intrinsicContentSize.width + 22)
    view.caption.box(10, 10, left - 16, 19)
    view.entry.box(left, 7, width - left - 10, 26)
    view.entry.placeholderString = "1–" + String(offsets.count)
    view.entry.setAccessibilityLabel(L("menu.goto"))
    view.entry.delegate = view
    view.contentView?.add(view.caption, view.entry)
    parent.addSubview(view)
    if !window.makeFirstResponder(view.entry) { view.removeFromSuperview() }
  }

  private var target: Int? {
    guard let line = Int(entry.currentEditor()?.string ?? entry.stringValue),
      line > 0, line <= offsets.count
    else { return nil }
    return offsets[line - 1]
  }

  func controlTextDidChange(_ obj: Notification) {
    caption.textColor = target == nil && !entry.stringValue.isEmpty ? .systemRed : Design.glyph
  }
  func controlTextDidEndEditing(_ obj: Notification) { removeFromSuperview() }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    guard !textView.hasMarkedText(), let editor else { return false }
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      guard let target, target <= (editor.string as NSString).length else {
        caption.textColor = .systemRed
        entry.currentEditor()?.selectAll(nil)
        return true
      }
      let range = NSRange(location: target, length: 0)
      editor.setSelectedRange(range)
      editor.scrollRangeToVisible(range)
    case #selector(NSResponder.cancelOperation(_:)): break
    default: return false
    }
    entry.delegate = nil
    editor.window?.makeFirstResponder(editor)
    removeFromSuperview()
    return true
  }
}
