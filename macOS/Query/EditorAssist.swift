import AppKit

enum SQLPairs {
  private static let closers: [UInt16: UInt16] = [
    40: 41, 91: 93, 123: 125, 34: 34, 39: 39, 96: 96,
  ]
  private static let symbols: Set<UInt16> = [40, 41, 91, 93, 123, 125]
  static func opens(_ key: UInt16) -> Bool { closers[key] != nil }

  static func target(in text: NSString, caret: Int) -> Int? {
    guard caret >= 0, caret <= text.length else { return nil }
    if caret > 0 && symbols.contains(text.character(at: caret - 1)) { return caret - 1 }
    if caret < text.length && symbols.contains(text.character(at: caret)) { return caret }
    return nil
  }

  static func match(in text: NSString, at target: Int, lines: inout SQLTextIndex) -> [NSRange]? {
    // Look behind the search window only to recover a complete lexical token.
    let lower = max(0, target - 8192)
    let start = SQLTextIndex.safeStart(in: text, before: lower)
    let area = NSRange(location: start, length: min(text.length, target + 8192) - start)
    let mode = lines.mode(in: text, at: start)
    var stack = [(UInt16, NSRange)]()
    var match: [NSRange]?
    SQLLex.scan(text, in: area, from: mode, lite: lines.lite) { kind, range in
      guard match == nil, kind == .punctuation, range.location >= lower else { return }
      let key = text.character(at: range.location)
      if let close = closers[key] {
        stack.append((close, range))
      } else if key == stack.last?.0, let first = stack.popLast(),
        first.1.location == target || range.location == target
      {
        match = [first.1, range]
      }
    }
    return match
  }

  static func skip(_ key: UInt16, text: NSString, caret: Int) -> Bool {
    closers.values.contains(key) && caret < text.length && text.character(at: caret) == key
  }
  static func empty(_ text: NSString, caret: Int) -> Bool {
    guard caret > 0 && caret < text.length else { return false }
    return closers[text.character(at: caret - 1)] == text.character(at: caret)
  }
  static func wrap(
    _ key: UInt16, text: NSString, selection: NSRange, mode: SQLLex.Mode
  ) -> SQLInsertion? {
    guard let close = closers[key], mode == .code else { return nil }
    if selection.length == 0 && selection.location < text.length {
      let next = text.character(at: selection.location)
      guard !SQLLex.isName(next), next != 96, next != 34, next != 39 else { return nil }
    }
    let openText = String(decoding: [key], as: UTF16.self)
    let endText = String(decoding: [close], as: UTF16.self)
    return SQLInsertion(openText + text.substring(with: selection) + endText, caret: selection.length + 1)
  }
}

final class EditorAssist {
  private weak var editor: Editor?
  private let catalog = EditorCatalog()
  private var generation = 0
  private var delayed: DispatchWorkItem?
  private var surface: SQLSuggestions?
  private var active: SQLCompletion?
  private var activeScope: EditorCatalog.Scope?
  private var remote = [SQLCandidate]()
  var visible: Bool { surface?.superview != nil }
  var hasChoices: Bool { visible && surface?.choice != nil }

  init(_ editor: Editor) { self.editor = editor }

  func dismiss() {
    delayed?.cancel()
    delayed = nil
    generation &+= 1
    if visible { surface?.close() }
    active = nil
    activeScope = nil
    remote.removeAll(keepingCapacity: true)
  }

  func move(_ step: Int) { surface?.move(step) }

  func schedule(immediate: Bool = false) {
    dismiss()
    guard let editor, editor.canSuggest, EditorOptions.current.automatic else { return }
    let delay = immediate ? 0 : EditorOptions.current.delay
    if delay == 0 {
      show(manual: false)
      return
    }
    let ticket = generation
    let job = DispatchWorkItem { [weak self] in
      guard let self, ticket == self.generation else { return }
      self.delayed = nil
      self.show(manual: false)
    }
    delayed = job
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay), execute: job)
  }

  func show(manual: Bool, hintOnly: Bool = false) {
    dismiss()
    guard let editor, editor.canSuggest, let tab = editor.delegate as? QueryPane,
      let workspace = tab.workspace, let context = editor.completionContext()
    else { return }
    let options = EditorOptions.current
    let showHint = (manual || options.parameters) && context.signature != nil
    let showList = !hintOnly && (manual || (options.automatic &&
      NSMaxRange(context.range) == editor.selectedRange().location
      && (context.prefix.count >= options.minimum
        || (context.qualified && (options.dot || !context.prefix.isEmpty)))
      && context.prefix.first?.isNumber != true))
    guard showList || showHint else { return }
    active = context
    let ticket = generation
    let focus = editor.selectedRange()
    let revision = tab.editRevision
    let origin = EditorCatalog.Scope(workspace, tab)
    activeScope = origin
    let base = showList && !context.qualified ? editor.localObjects(context.prefix).filter {
      !context.hasLocalSource || $0.kind != .column
    } : []
    let words = editor.vocabulary
    let receive: ([SQLCandidate]) -> Void = { [weak self, weak editor, weak tab] more in
      guard let self, let editor, let tab, self.generation == ticket, editor.canSuggest,
        editor.selectedRange() == focus, tab.editRevision == revision,
        let ws = tab.workspace, EditorCatalog.Scope(ws, tab) == origin
      else { return }
      self.remote.append(contentsOf: more)
      var items = [SQLCandidate]()
      if showList {
        items = context.choices(
          vocabulary: words, options: options, catalog: self.remote + base, snippets: SQLSnippet.available(in: words))
        if !manual, let first = items.first, first.kind != .function, first.kind != .snippet,
          first.qualifier == nil, SQL.sameName(first.name, context.prefix) {
          items = []
        }
      }
      guard !items.isEmpty || showHint else {
        self.surface?.close()
        return
      }
      let popup = self.surface ?? SQLSuggestions(frame: .zero)
      self.surface = popup
      popup.accept = { [weak self] item in self?.accept(item) }
      popup.present(items, hint: showHint ? context.signature : nil, in: editor)
    }
    receive([])
    if showList {
      catalog.lookup(context, tab: tab, options: options, manual: manual, done: receive)
    }
  }

  func acceptSelected() {
    if let item = surface?.choice { accept(item) }
  }

  private func accept(_ candidate: SQLCandidate) {
    guard let editor, editor.canSuggest, let context = active,
      let tab = editor.delegate as? QueryPane, let ws = tab.workspace,
      EditorCatalog.Scope(ws, tab) == activeScope, let now = editor.completionContext(), context.range == now.range,
      SQL.sameName(now.prefix, context.prefix), context.path == now.path
    else { dismiss(); return }
    if candidate.kind == .snippet,
      !SQLSnippet.available(in: editor.vocabulary).contains(where: {
        $0.trigger == candidate.name && SQL.sameName(candidate.expansion, $0.body)
      }) {
      dismiss()
      return
    }
    let end = NSMaxRange(context.range)
    let text = editor.sqlSource
    let existing = end < text.length && text.character(at: end) == 40
    let insertion = context.insertion(
      candidate, vocabulary: editor.vocabulary, options: EditorOptions.current,
      followsOpenParen: existing)
    dismiss()
    editor.applyInsertion(insertion, range: context.range)
    if candidate.kind == .function {
      if !existing && insertion.value.hasSuffix("()") { editor.rememberFunctionPair() }
      if existing, EditorOptions.current.parentheses {
        editor.setSelectedRange(NSRange(location: context.range.location + insertion.caret + 1, length: 0))
      }
      if EditorOptions.current.parameters { show(manual: false, hintOnly: true) }
    }
  }
}

extension Editor {
  var canSuggest: Bool {
    guard isEditable, !hasMarkedText(), selectedRange().length == 0, selectedRanges.count == 1,
      let window, window.isKeyWindow, window.firstResponder === self, window.attachedSheet == nil,
      let tab = delegate as? QueryPane, tab.acceptsEditorCommands, !tab.closedSession,
      let workspace = tab.workspace, workspace.current === tab, workspace.owner?.active === workspace
    else { return false }
    return true
  }

  func completionContext(at index: Int? = nil) -> SQLCompletion? {
    let source = sqlSource
    let words = vocabulary
    return SQLCompletion(source, caret: index ?? selectedRange().location, index: &lines, vocabulary: words)
  }

  func localObjects(_ prefix: String) -> [SQLCandidate] {
    let needle = prefix.lowercased()
    var items = [SQLCandidate]()
    let tab = delegate as? QueryPane
    let ws = tab?.workspace
    func append(_ names: [String], as kind: SQLCandidate.Kind, limit: Int = 140) {
      for name in names where name.lowercased().hasPrefix(needle) {
        items.append(SQLCandidate(name, kind))
        if items.count == limit { break }
      }
    }
    if let ws { append(ws.databaseNames, as: .database, limit: 40) }
    // The streamed MySQL directory is queried separately, never materialized
    // in a text view. SQLite and the initial small catalog use local names.
    append(options, as: .table)
    if items.count < 140, let ws, let tab, ws.sharesColumnOptions(with: tab) {
      append(ws.columnOptions.names, as: .column)
    }
    return items
  }

  func applyInsertion(_ insertion: SQLInsertion, range: NSRange) {
    guard isEditable, !hasMarkedText(), NSMaxRange(range) <= sqlSource.length else { return }
    insertText(insertion.value, replacementRange: range)
    let target = range.location + insertion.caret
    guard target <= sqlSource.length else { return }
    setSelectedRange(NSRange(location: target, length: 0))
  }

  func assistMenu(_ menu: NSMenu) {
    let context = completionContext()
    let location = selectedRange()
    menu.entry("editor.parameterInfo", "function", context?.signature != nil) { [weak self] in
      self?.assistant.show(manual: true, hintOnly: true)
    }
    let relation = context.flatMap { value -> SQLBinding? in
      let name = value.path.last ?? value.word
      if let target = value.binding(for: name) { return target.localColumns == nil ? target : nil }
      if !name.isEmpty && (value.qualified || value.place == .object) {
        return SQLBinding(
          database: value.path.count > 1 ? value.path.first : nil, table: name, alias: nil)
      }
      return nil
    }
    menu.entry("editor.structure", "arrow.turn.down.right", relation != nil) { [weak self] in
      guard let self, self.selectedRange() == location, let relation else { return }
      self.inspect(relation)
    }
    menu.divide()
    menu.entry("editor.fold", "chevron.right", lines.starts.count > 1) { [weak self] in
      self?.toggleFold()
    }
    menu.entry("editor.expand", "chevron.down", !folding.regions.isEmpty) { [weak self] in
      guard let self else { return }
      self.folding.expand(in: self)
    }
    menu.divide()
    snippetMenu(menu)
  }

  private func inspect(_ source: SQLBinding) {
    guard let tab = delegate as? QueryPane, let ws = tab.workspace, ws.current === tab,
      SQL.sameName(source.database ?? tab.dbName, ws.database),
      SQL.sameName(tab.dbName, ws.database)
    else { return }
    let db = ws.database
    let token = ws.refreshID
    let show: (String?) -> Void = { [weak ws, weak tab] kind in
      guard let ws, let tab, ws.current === tab, ws.owner?.active === ws, token == ws.refreshID,
        SQL.sameName(db, ws.database), !tab.closedSession, !tab.sessionLost else { return }
      guard let kind, ["table", "view"].contains(kind) else {
        notice(L("ui.select_a_table_or_view"))
        return
      }
      ws.presentStructure(TableShape(
        database: db, table: source.table, lite: ws.profile.lite, view: kind == "view"))
    }
    if let directory = ws.directory?.service {
      directory.lookup(source.table) { show(try? $0.get()) }
    } else {
      let match = ws.nodes.prefix(2).lazy.flatMap(\.children).first { SQL.sameName($0.title, source.table) }
      show(match?.kind)
    }
  }
}
