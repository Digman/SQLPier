import AppKit

/// A temporary editor over the original label. The cell remains a display
/// cell. Losing focus, reloading its parent or pressing Escape cancels.
final class InlineName: InlineFieldCell, NSTextFieldDelegate {
  let input = InlineTextField()
  private let original: String
  private var commit: ((String) -> Void)?
  private let validate: (String) -> String?
  private let problem = NSImageView()

  private init(
    _ value: String, title: String, validate: @escaping (String) -> String?,
    commit: @escaping (String) -> Void
  ) {
    original = value
    self.validate = validate
    self.commit = commit
    super.init(input)
    input.setAccessibilityLabel(title)
    input.stringValue = value
    input.delegate = self
    input.cell?.isScrollable = true
    input.cell?.wraps = false
    problem.image = NSImage(
      systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)
    problem.contentTintColor = .systemRed
    problem.isHidden = true
    addSubview(problem)
    autoresizingMask = [.width]
  }
  required init?(coder: NSCoder) { fatalError() }

  @discardableResult
  static func begin(
    in host: NSView, over label: NSTextField? = nil, value: String,
    title: String, font: NSFont? = nil, retry: String? = nil,
    validate: @escaping (String) -> String? = { _ in nil },
    commit: @escaping (String) -> Void
  ) -> InlineName? {
    guard let window = host.window else { return nil }
    host.layoutSubtreeIfNeeded()
    let editor = InlineName(value, title: title, validate: validate, commit: commit)
    if let retry { editor.input.stringValue = retry }
    editor.input.font = font ?? label?.font ?? InterfaceType.actionFont
    var area = host.bounds
    if let button = host as? Button {
      area.size.width = max(1, area.width - button.trailingInset)
    }
    if let label, label.superview === host {
      let bounds = label.frame
      let height = min(max(22, bounds.height), area.height)
      let left = max(0, bounds.minX - 4)
      area = NSRect(
        x: left, y: max(0, floor(bounds.midY - height / 2)),
        width: max(1, area.maxX - left), height: height)
    }
    editor.frame = area
    host.addSubview(editor)
    editor.layoutSubtreeIfNeeded()
    guard window.makeFirstResponder(editor.input) else {
      editor.removeFromSuperview()
      return nil
    }
    // selectText on the control ends and restarts editing. Keep the field
    // editor acquired above so a focus-loss cancellation cannot run here.
    editor.input.currentEditor()?.selectAll(nil)
    return editor
  }

  override func layout() {
    super.layout()
    problem.box(bounds.width - 19, floor((bounds.height - 14) / 2), 14, 14)
    if !problem.isHidden { input.frame.size.width = max(0, bounds.width - 28) }
  }

  func controlTextDidChange(_ obj: Notification) {
    problem.isHidden = true
    input.toolTip = nil
    needsLayout = true
  }
  func controlTextDidEndEditing(_ obj: Notification) { finish(false) }
  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    if textView.hasMarkedText() { return false }
    switch selector {
    case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
      finish(true)
    case #selector(NSResponder.cancelOperation(_:)):
      finish(false)
    default: return false
    }
    return true
  }
  func finish(_ save: Bool) {
    guard let commit else { return }
    let value = input.currentEditor()?.string ?? input.stringValue
    let changed = save && !SQL.sameName(value, original)
    if changed, let issue = !StoredObject.valid(value) ? L("object.invalidName") : validate(value) {
      problem.isHidden = false
      problem.toolTip = issue
      problem.setAccessibilityLabel(issue)
      input.toolTip = issue
      needsLayout = true
      NSAccessibility.post(
        element: input, notification: .announcementRequested,
        userInfo: [.announcement: issue, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
      return
    }
    self.commit = nil
    input.delegate = nil
    input.abortEditing()
    removeFromSuperview()
    if changed { commit(value) }
  }
}
