import AppKit

struct SQLSnippet: Codable, Equatable {
  let trigger: String
  let body: String
  private static let storageKey = "editor.snippets"
  static let builtIn = [
    SQLSnippet(trigger: "selall", body: "SELECT *\nFROM ${selection}${cursor}\nLIMIT 100;"),
    SQLSnippet(trigger: "selwhere", body: "SELECT *\nFROM ${selection}\nWHERE ${cursor}\nLIMIT 100;"),
    SQLSnippet(trigger: "selcount", body: "SELECT COUNT(*)\nFROM ${selection}${cursor};"),
    SQLSnippet(trigger: "joinleft", body: "LEFT JOIN ${selection}\n  ON ${cursor}"),
    SQLSnippet(trigger: "groupcount", body: "SELECT ${selection}, COUNT(*)\nFROM ${cursor}\nGROUP BY ${selection};"),
    SQLSnippet(trigger: "casewhen", body: "CASE WHEN ${selection}${cursor} THEN 1 ELSE 0 END"),
  ]
  var valid: Bool {
    trigger.range(of: #"\A[A-Za-z_][A-Za-z0-9_]{0,31}\z"#, options: .regularExpression) != nil
      && body.utf8.count <= 32768 && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !body.utf8.contains(0)
  }
  private(set) static var custom: [SQLSnippet] = {
    guard previewFolder == nil,
      let data = Preferences.storage.data(forKey: storageKey),
      let templates = try? JSONDecoder().decode([SQLSnippet].self, from: data)
    else { return [] }
    return Array(templates.filter(\.valid).prefix(64))
  }()
  static var all: [SQLSnippet] { builtIn + custom }
  var candidate: SQLCandidate {
    SQLCandidate(
      trigger, .snippet, detail: String(body.prefix(96).prefix { !$0.isNewline }), expansion: body)
  }

  /// Interpret placeholders only in the template itself. Text selected in the
  /// query may contain the exact same characters and must remain literal.
  static func expand(_ template: String, selection: String) -> SQLInsertion {
    let parts = template.components(separatedBy: "${cursor}")
    func filled(_ text: String) -> String {
      text.replacingOccurrences(of: "${selection}", with: selection, options: .literal)
    }
    let start = filled(parts[0])
    return SQLInsertion(start + parts.dropFirst().map(filled).joined(), caret: start.utf16.count)
  }

  static func save(_ list: [SQLSnippet]) -> Bool {
    guard list.count <= 64, list.allSatisfy(\.valid),
      Set((builtIn + list).map { $0.trigger.uppercased() }).count == builtIn.count + list.count,
      let data = try? JSONEncoder().encode(list)
    else { return false }
    if previewFolder == nil { Preferences.storage.set(data, forKey: storageKey) }
    custom = list
    return true
  }
}

extension Editor {
  func snippetMenu(_ menu: NSMenu) {
    let items = menu.group("editor.templates")
    for template in SQLSnippet.all {
      let item = CommandItem(template.trigger, { [weak self] in
        guard let self, self.isEditable, !self.hasMarkedText() else { return }
        let range = self.selectedRange()
        let expansion = SQLSnippet.expand(
          template.body, selection: (self.string as NSString).substring(with: range))
        self.applyInsertion(expansion, range: range)
        self.window?.makeFirstResponder(self)
      })
      item.toolTip = String(template.body.prefix(150))
      items.addItem(item)
    }
    items.divide()
    items.entry("editor.manage", "square.and.pencil") { [weak self] in
      guard let window = self?.window, window.attachedSheet == nil else { return }
      let sheet = NSWindow(contentViewController: SQLSnippetController())
      sheet.title = L("editor.manage")
      sheet.styleMask = [.titled]
      window.beginSheet(sheet)
    }
  }
}

private final class SQLSnippetController: NSViewController, NSTextViewDelegate, NSTextFieldDelegate {
  private let original = SQLSnippet.custom
  private let input = field("", "toprows")
  private let code = NSTextView()
  private let message = label("", InterfaceType.caption)
  private let select = NSPopUpButton()
  private lazy var remove = NSButton(
    checkboxWithTitle: L("editor.remove"), target: self, action: #selector(update))
  private var chosen: Int { select.indexOfSelectedItem - 1 }

  override func loadView() {
    let root = Panel(.windowBackgroundColor)
    root.frame = NSRect(x: 0, y: 0, width: 554, height: 376)
    view = root
    select.addItems(withTitles: [L("editor.newTemplate")] + original.map(\.trigger))
    select.target = self
    select.action = #selector(choose)
    select.setAccessibilityLabel(L("editor.templates"))
    select.box(16, 328, 244, 28)
    let name = label(L("editor.trigger"))
    name.alignment = .right
    name.box(270, 333, 86, 19)
    input.box(366, 328, 168, 28)
    input.delegate = self
    input.setAccessibilityLabel(name.stringValue)
    let guide = label(L("editor.syntax"), InterfaceType.body)
    guide.textColor = Design.muted
    guide.box(19, 297, 516, 22)
    code.configureLiteralInput()
    code.font = TextRole.sql.font
    code.allowsUndo = true
    code.textContainerInset = NSSize(width: 6, height: 7)
    code.setAccessibilityLabel("SQL")
    code.box(0, 0, 512, 205)
    code.autoresizingMask = [.width]
    code.isVerticallyResizable = true
    code.textContainer?.widthTracksTextView = true
    code.delegate = self
    let scroll = scrollPane(code, horizontal: false)
    scroll.box(18, 88, 518, 205)
    scroll.borderType = .lineBorder
    message.box(20, 60, 516, 21)
    message.textColor = .systemRed
    remove.box(17, 20, 270, 25)
    let cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(closeSheet))
    cancel.box(322, 14, 102, 32)
    cancel.useLocalKey("\u{1b}")
    let save = NSButton(title: L("ui.save"), target: self, action: #selector(saveTemplate))
    save.box(432, 14, 104, 32)
    save.useLocalKey("\r")
    root.add(select, name, input, guide, scroll, message, remove, cancel, save)
    choose()
  }

  @objc private func choose() {
    let old = original.indices.contains(chosen) ? original[chosen] : nil
    input.stringValue = old?.trigger ?? ""
    code.string = old?.body ?? ""
    code.undoManager?.removeAllActions(withTarget: code)
    remove.state = .off
    remove.isHidden = old == nil
    update()
  }

  func textDidChange(_ notification: Notification) { update() }
  func controlTextDidChange(_ obj: Notification) { update() }

  @objc private func update() {
    let old = original.indices.contains(chosen) ? original[chosen] : nil
    let editing = remove.state == .off
    code.isEditable = editing
    input.isEnabled = editing
    select.isEnabled =
      editing && SQL.sameName(input.stringValue, old?.trigger ?? "")
      && SQL.sameName(code.string, old?.body ?? "")
    message.stringValue = ""
  }

  @objc private func saveTemplate() {
    guard original == SQLSnippet.custom else {
      message.stringValue = L("editor.changed")
      return
    }
    var next = original
    let item = SQLSnippet(trigger: input.stringValue, body: code.string)
    if next.indices.contains(chosen) {
      if remove.state == .on { next.remove(at: chosen) } else { next[chosen] = item }
    } else {
      next.append(item)
    }
    guard SQLSnippet.save(next) else {
      message.stringValue = L("editor.invalid")
      return
    }
    closeSheet()
  }
  @objc private func closeSheet() {
    if let sheet = view.window { sheet.sheetParent?.endSheet(sheet) }
  }
}
