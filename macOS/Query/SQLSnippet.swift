import AppKit

struct SQLSnippet: Codable, Equatable {
  enum Scope: String, Codable, CaseIterable {
    case all, mysql, maria, server, sqlite
    var title: String {
      switch self {
      case .all: return L("snippet.scope.all")
      case .mysql: return "MySQL"
      case .maria: return "MariaDB"
      case .server: return "MySQL / MariaDB"
      case .sqlite: return "SQLite"
      }
    }
    func includes(_ db: SQLDialect) -> Bool {
      switch self {
      case .all: return true
      case .server: return !db.lite
      case .mysql: return db.engine == .mysql
      case .maria: return db.engine == .maria
      case .sqlite: return db.lite
      }
    }
  }

  let trigger: String
  let body: String
  // Older entries have just the trigger and SQL. Built-in metadata stays out of preferences.
  var name: String?
  var scope: Scope?
  var group: Group = .mine
  var requires: Feature?
  private enum CodingKeys: CodingKey { case trigger, body, name, scope }
  var title: String { name ?? trigger }
  var engine: Scope { scope ?? .all }
  var label: String { title == trigger ? trigger : title + "  ·  " + trigger }
  private static let storageKey = "editor.snippets"
  static let limit = 64
  private var triggerKey: String { trigger.uppercased() }
  private static let reserved = Set(builtIn.map(\.triggerKey))
  private var inputError: String? {
    guard trigger.range(of: #"\A[A-Za-z_][A-Za-z0-9_]{0,31}\z"#, options: .regularExpression) != nil
    else { return "snippet.badTrigger" }
    guard body.utf8.count <= 32768, !body.utf8.contains(0),
      !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "snippet.badBody" }
    return nil
  }
  var valid: Bool { inputError == nil }
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.trigger == rhs.trigger && SQL.sameName(lhs.body, rhs.body)
      && lhs.name == rhs.name && lhs.scope == rhs.scope && lhs.group == rhs.group && lhs.requires == rhs.requires
  }
  private(set) static var custom: [SQLSnippet] = {
    guard previewFolder == nil,
      let data = Preferences.storage.data(forKey: storageKey),
      let templates = try? JSONDecoder().decode([SQLSnippet].self, from: data)
    else { return [] }
    return Array(templates.filter(\.valid).prefix(limit))
  }()

  // A newly shipped trigger must not displace an existing personal snippet.
  static func available(in words: SQLVocabulary, personal: [SQLSnippet] = custom) -> [SQLSnippet] {
    let mine = personal.filter { $0.engine.includes(words.dialect) }
    let taken = Set(mine.map(\.triggerKey))
    return mine + builtIn.filter { $0.supports(words) && !taken.contains($0.triggerKey) }
  }

  func duplicate(in personal: [SQLSnippet]) -> SQLSnippet {
    let used = Self.reserved.union(personal.map(\.triggerKey))
    var number = 1
    while true {
      let suffix = number == 1 ? "_copy" : "_copy\(number)"
      let key = String(trigger.prefix(32 - suffix.count)) + suffix
      if !used.contains(key.uppercased()) {
        return SQLSnippet(trigger: key, body: body, name: name, scope: scope)
      }
      number += 1
    }
  }

  var candidate: SQLCandidate {
    SQLCandidate(trigger, .snippet, detail: name ?? String(body.prefix(96).prefix { !$0.isNewline }), expansion: body)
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

  static func validationError(_ list: [SQLSnippet], replacing original: [SQLSnippet]) -> String? {
    guard list.count <= limit else { return "snippet.limit" }
    var used = reserved.subtracting(original.map(\.triggerKey))
    for item in list {
      if let error = item.inputError { return error }
      guard item.group == .mine else { return "snippet.badBody" }
      guard used.insert(item.triggerKey).inserted else { return "snippet.duplicateTrigger" }
    }
    return nil
  }

  static func save(_ list: [SQLSnippet], replacing original: [SQLSnippet]) -> String? {
    guard original == custom else { return "editor.changed" }
    if let error = validationError(list, replacing: original) { return error }
    guard let data = try? JSONEncoder().encode(list) else { return "editor.invalid" }
    if previewFolder == nil { Preferences.storage.set(data, forKey: storageKey) }
    custom = list
    return nil
  }
}

extension Editor {
  func snippetMenu(_ menu: NSMenu) {
    guard let tab = delegate as? QueryPane, let ws = tab.workspace else { return }
    let items = menu.group("editor.templates")
    let selection = selectedRanges, revision = tab.editRevision, words = vocabulary
    let database = ws.database, documentDatabase = tab.dbName
    let current = { [weak self, weak tab, weak ws] in
      guard let self, let window = self.window, let tab, let ws, tab.workspace === ws else { return false }
      return ws.current === tab && ws.owner?.active === ws && tab.acceptsEditorCommands
        && SQL.sameName(ws.database, database) && SQL.sameName(tab.dbName, documentDatabase)
        && tab.editRevision == revision && self.selectedRanges == selection && self.vocabulary.dialect == words.dialect
        && window.attachedSheet == nil && self.isEditable && !self.hasMarkedText()
    }
    let insert: (SQLSnippet) -> Void = { [weak self] template in
      guard let self, current(), SQLSnippet.available(in: words).contains(template) else { return }
      let range = self.selectedRange()
      let expansion = SQLSnippet.expand(template.body, selection: self.sqlSource.substring(with: range))
      self.applyInsertion(expansion, range: range)
      self.window?.makeFirstResponder(self)
    }
    items.entry("editor.manage", "square.and.pencil") { [weak self] in
      guard current(), let window = self?.window else { return }
      let manager = SQLSnippetController(words: words)
      let sheet = NSWindow(contentViewController: manager)
      sheet.title = L("editor.manage")
      sheet.styleMask = [.titled, .resizable]
      sheet.contentMinSize = manager.minimumSize
      window.beginSheet(sheet) { [weak self] _ in
        // AppKit still reports the old sheet as attached inside this callback.
        DispatchQueue.main.async { [weak self, template = manager.insertion] in
          if let template { insert(template) }
          else if current() { self?.window?.makeFirstResponder(self) }
        }
      }
    }
    items.divide()
    let original = SQLSnippet.custom
    let groups = Dictionary(grouping: SQLSnippet.available(in: words, personal: original), by: \.group)
    for group in SQLSnippet.Group.allCases {
      guard let templates = groups[group] else { continue }
      let submenu = items.group(group.key)
      for template in templates {
        let item = CommandItem(template.label) { insert(template) }
        item.available = { original == SQLSnippet.custom || SQLSnippet.available(in: words).contains(template) }
        item.toolTip = String(template.body.prefix(150))
        submenu.addItem(item)
      }
    }
    items.requireTarget(current)
  }
}
