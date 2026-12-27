import AppKit

enum AIDraft {
  /// Keep the original SQL bytes, including routing comments, indentation and line endings.
  /// Only complete SQL fences are candidates. Text outside fenced blocks is never joined to SQL.
  static func blocks(_ input: String) -> [String] {
    guard input.utf8.count <= SQLDocument.limit, !input.utf8.contains(0) else { return [] }
    let text = input as NSString
    var fence: (marker: unichar, width: Int, start: Int, sql: Bool)?
    var found = false, result = [String]()
    var i = 0
    while i < text.length {
      var end = 0, content = 0
      text.getLineStart(nil, end: &end, contentsEnd: &content, for: NSRange(location: i, length: 0))
      defer { i = end }
      var first = i
      while first < content && text.character(at: first) == 32 { first += 1 }
      guard first - i <= 3, first < content else { continue }
      let marker = text.character(at: first)
      guard marker == 96 || marker == 126 else { continue }
      var last = first
      while last < content && text.character(at: last) == marker { last += 1 }
      guard last - first >= 3 else { continue }
      let tag = text.substring(with: NSRange(location: last, length: content - last))
        .trimmingCharacters(in: .whitespaces)
      if let open = fence {
        guard open.marker == marker, last - first >= open.width, tag.isEmpty else { continue }
        if open.sql {
          let sql = text.substring(with: NSRange(location: open.start, length: i - open.start))
          if !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append(sql) }
        }
        fence = nil
      } else {
        found = true
        let lang = tag.split(whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
        let sql = ["", "sql", "mysql", "mariadb", "sqlite", "oceanbase", "obsql"].contains(lang)
        fence = (marker, last - first, end, sql)
      }
    }
    if found { return fence == nil ? result : [] }
    return input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [input]
  }
}

/// Same read-only preview for outbound context and inbound drafts. Opening the
/// dialog does not change the pasteboard, a tab or the current query session.
final class AIReview: NSObject, NSComboBoxDataSource, NSComboBoxDelegate {
  private let variants: [String]
  private let context: AIContext?
  private let choices: [(AIContext.Part, NSButton)]
  private let picker = NSComboBox()
  private var index = 0
  private let preview = SQLPreview()
  private let dialog: FormDialog
  private let lite: Bool

  convenience init(context: AIContext) {
    self.init([], target: nil, lite: false, context: context)
  }

  convenience init(_ variants: [String], target: String, lite: Bool) {
    self.init(variants, target: target, lite: lite, context: nil)
  }

  private init(_ variants: [String], target: String?, lite: Bool, context: AIContext?) {
    self.variants = variants
    self.lite = lite
    self.context = context
    let selected = context?.defaults ?? []
    choices = (context?.available ?? []).map { part in
      let button = NSButton(checkboxWithTitle: part.title, target: nil, action: nil)
      button.font = InterfaceType.actionFont
      button.state = selected.contains(part) ? .on : .off
      button.autoresizingMask = .minYMargin
      return (part, button)
    }
    let root = Panel(.clear)
    let options = variants.count > 1
    let height: CGFloat = 306
    let width: CGFloat = 620
    let cellWidth = choices.map { ceil($0.1.intrinsicContentSize.width) + 12 }.max() ?? width
    let columns = min(4, max(1, Int(width / cellWidth)))
    let rows = (choices.count + columns - 1) / columns
    root.box(0, 0, width, height + (options ? 38 : CGFloat(rows) * 28))
    for (i, choice) in choices.enumerated() {
      let y = root.bounds.height - CGFloat(i / columns + 1) * 28
      let span = floor(width / CGFloat(columns))
      choice.1.box(CGFloat(i % columns) * span, y + 4, span - 4, 22)
      root.add(choice.1)
    }
    preview.isRichText = false
    preview.font = TextRole.sql.font
    preview.isVerticallyResizable = true
    preview.textContainerInset = NSSize(width: 10, height: 10)
    preview.textContainer?.widthTracksTextView = true
    let scroll = scrollPane(preview, horizontal: false)
    scroll.borderType = .bezelBorder
    scroll.box(0, 0, root.bounds.width, height)
    preview.frame = scroll.contentView.bounds
    preview.autoresizingMask = [.width]
    scroll.autoresizingMask = [.width, .height]
    root.add(scroll)
    if options {
      picker.box(0, height + 7, root.bounds.width, 28)
      picker.autoresizingMask = [.width, .minYMargin]
      picker.setAccessibilityLabel(L("ai.block"))
      picker.isEditable = false
      picker.usesDataSource = true
      root.add(picker)
    }
    dialog = FormDialog(L(context == nil ? "ai.import" : "ai.copy"),
      target.map { L("ai.draftNote", ["target": $0]) } ?? L("ai.privacy"),
      confirm: L(context == nil ? "ai.open" : "ui.copy"), content: root,
      symbol: context == nil ? "doc.badge.plus" : "doc.on.doc", resizable: true)
    super.init()
    for (_, button) in choices {
      button.target = self
      button.action = #selector(show)
    }
    if options {
      picker.dataSource = self
      picker.selectItem(at: 0)
      picker.delegate = self
    }
    show()
  }

  func numberOfItems(in comboBox: NSComboBox) -> Int { variants.count }
  func comboBox(_ comboBox: NSComboBox, objectValueForItemAt i: Int) -> Any? {
    guard variants.indices.contains(i) else { return nil }
    let title = variants[i].prefix(72).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return "\(i + 1)   " + title
  }
  func comboBoxSelectionDidChange(_ notification: Notification) {
    let i = picker.indexOfSelectedItem
    guard variants.indices.contains(i), i != index else { return }
    index = i
    show()
  }
  @objc private func show() {
    if let context {
      let selected = Set(choices.compactMap { part, button in button.state == .on ? part : nil })
      let text = context.text(selected)
      dialog.apply.isEnabled = text != nil
      preview.string = text ?? ""
    } else {
      preview.showSQL(variants[index], lite: lite, originalDDL: true)
    }
    preview.setSelectedRange(NSRange(location: 0, length: 0))
    preview.scrollToBeginningOfDocument(nil)
  }

  func run() -> String? {
    guard dialog.run(), dialog.apply.isEnabled else { return nil }
    return context == nil ? variants[index] : preview.string
  }
}

extension Workspace {
  func importAIDraft(from text: String? = NSPasteboard.general.string(forType: .string)) {
    guard owner?.active === self, let tab = current, tab.window?.attachedSheet == nil else { return }
    let blocks = AIDraft.blocks(text ?? "")
    guard !blocks.isEmpty else { notice(L("ai.import"), L("ai.invalid")); return }
    let target = [MCPAccess.name(profile), profileLabel(profile.str("environment")), database]
      .filter { !$0.isEmpty }.joined(separator: " / ")
    let source = EditorCatalog.Scope(self, tab)
    guard let sql = AIReview(blocks, target: target, lite: profile.lite).run(),
      owner?.active === self, current === tab, EditorCatalog.Scope(self, tab) == source else { return }
    newTab(sql: sql, title: L("ai.draft"), draft: true)
  }
}
