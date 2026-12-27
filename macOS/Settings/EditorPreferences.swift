import AppKit

struct EditorOptions: Codable, Equatable {
  var automatic = true
  var minimum = 2
  var delay = 200
  var dot = true
  var parameters = true
  var parentheses = true
  var pairs = true
  var alias = true
  var context = true
  var fuzzy = false
  var keywordCase = "upper"
  var functionCase = "upper"
  // 旧版 editor.input 不含这两项。缺省时保留原来的回车和补全行为。
  var autoIndent: Bool?
  var tabOnly: Bool?

  static let delays = [0, 100, 200, 300, 500, 750, 1000, 1500]
  static let minimums = [1, 2, 3, 4, 5]
  static let cases = ["upper", "lower", "typed"]
  static var caseTitles: [String] { [L("editor.upper"), L("editor.lower"), L("editor.typed")] }
  static let storageKey = "editor.input"
  static var current: EditorOptions = {
    guard previewFolder == nil,
      let data = Preferences.storage.data(forKey: storageKey),
      let options = try? JSONDecoder().decode(Self.self, from: data),
      delays.contains(options.delay), minimums.contains(options.minimum),
      cases.contains(options.keywordCase), cases.contains(options.functionCase)
    else { return Self() }
    return options
  }()

  func save() {
    Self.current = self
    if previewFolder == nil, let data = try? JSONEncoder().encode(self) {
      Preferences.storage.set(data, forKey: Self.storageKey)
    }
  }
}

extension Settings {
  @objc func changeEditorAssist(_ sender: NSSwitch) {
    var options = EditorOptions.current
    options.automatic = sender.state == .on
    options.save()
  }

  @objc func showEditorPreferences() {
    guard let window, window.attachedSheet == nil else { return }
    let sheet = NSWindow(contentViewController: EditorPreferencesController())
    sheet.styleMask = [.titled]
    sheet.title = L("editor.input")
    window.beginSheet(sheet)
  }
}

/// Apply all input preferences together so Escape always leaves the editor as it was.
private final class EditorPreferencesController: NSViewController {
  private let options = EditorOptions.current
  private var flags: [(WritableKeyPath<EditorOptions, Bool>, NSSwitch)] = []
  private let delay = popup(EditorOptions.delays.map { "\($0) ms" })
  private let count = popup(EditorOptions.minimums.map { String($0) })
  private let keywords = popup(EditorOptions.caseTitles)
  private let functions = popup(EditorOptions.caseTitles)
  private let indent = NSSwitch()
  private let acceptance = popup([L("editor.tabReturn"), L("editor.tabOnly")])

  override func loadView() {
    let root = Panel(.windowBackgroundColor)
    root.frame = NSRect(x: 0, y: 0, width: 458, height: 492)
    view = root
    let card = SettingGroup(width: 418)
    func toggle(_ title: String, _ state: WritableKeyPath<EditorOptions, Bool>) {
      let button = NSSwitch()
      flags.append((state, button))
      card.row(title, button, width: 40, height: 31)
    }
    card.row("editor.delay", delay, width: 144, height: 34)
    card.row("editor.minimum", count, width: 144, height: 34)
    acceptance.identifier = .init("editor.accept")
    card.row("editor.accept", acceptance, width: 144, height: 34)
    indent.identifier = .init("editor.autoIndent")
    card.row("editor.autoIndent", indent, width: 40, height: 31)
    toggle("editor.dot", \.dot)
    toggle("editor.parameters", \.parameters)
    toggle("editor.parentheses", \.parentheses)
    toggle("editor.pairs", \.pairs)
    toggle("editor.alias", \.alias)
    toggle("editor.context", \.context)
    toggle("editor.fuzzy", \.fuzzy)
    card.row("editor.keywords", keywords, width: 144, height: 34)
    card.row("editor.functions", functions, width: 144, height: 34)
    populate(options)
    card.frame.origin = NSPoint(x: 20, y: root.bounds.height - card.frame.height - 14)
    let cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(dismissOptions))
    cancel.box(224, 14, 101, 32)
    cancel.useLocalKey("\u{1b}")
    let apply = NSButton(title: L("ui.save"), target: self, action: #selector(save))
    apply.box(333, 14, 105, 32)
    apply.useLocalKey("\r")
    let reset = NSButton(title: L("editor.resetInput"), target: self, action: #selector(resetInput))
    reset.box(18, 14, 195, 32)
    root.add(card, reset, cancel, apply)
  }

  @objc private func resetInput() { populate(EditorOptions()) }

  private func populate(_ value: EditorOptions) {
    for (key, button) in flags { button.state = value[keyPath: key] ? .on : .off }
    count.selectItem(at: EditorOptions.minimums.firstIndex(of: value.minimum) ?? 1)
    delay.selectItem(at: EditorOptions.delays.firstIndex(of: value.delay) ?? 2)
    keywords.selectItem(at: EditorOptions.cases.firstIndex(of: value.keywordCase) ?? 0)
    functions.selectItem(at: EditorOptions.cases.firstIndex(of: value.functionCase) ?? 0)
    acceptance.selectItem(at: value.tabOnly == true ? 1 : 0)
    indent.state = value.autoIndent == true ? .on : .off
  }

  @objc private func save() {
    var value = options
    value.autoIndent = indent.state == .on
    value.tabOnly = acceptance.indexOfSelectedItem == 1
    for (key, button) in flags { value[keyPath: key] = button.state == .on }
    value.minimum = EditorOptions.minimums[count.indexOfSelectedItem]
    value.delay = EditorOptions.delays[delay.indexOfSelectedItem]
    value.keywordCase = EditorOptions.cases[keywords.indexOfSelectedItem]
    value.functionCase = EditorOptions.cases[functions.indexOfSelectedItem]
    value.save()
    dismissOptions()
  }

  @objc private func dismissOptions() {
    if let sheet = view.window { sheet.sheetParent?.endSheet(sheet) }
  }
}
