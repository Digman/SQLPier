import AppKit

enum SQL {
  /// Swift's String equality folds canonically equivalent spellings that
  /// the database can store as separate names.
  static func sameName(_ lhs: String?, _ rhs: String) -> Bool {
    lhs?.utf8.elementsEqual(rhs.utf8) == true
  }
  static func ident(_ name: String) -> String {
    "`" + name.replacingOccurrences(of: "`", with: "``", options: .literal) + "`"
  }
  static func qualified(_ db: String, _ table: String) -> String {
    db.isEmpty ? ident(table) : ident(db) + "." + ident(table)
  }
  static func literal(_ v: Any, lite: Bool) -> String {
    FieldValue(v).literal(lite: lite)
  }
  static func current(_ sql: String, _ range: NSRange, lite: Bool = false) -> String {
    let script = SQLScript(sql, lite: lite)
    guard let selected = script.range(range, scope: .automatic) else { return "" }
    return script.text.substring(with: selected)
  }
  static func format(_ sql: String, lite: Bool = false) -> String {
    let script = SQLScript(sql, lite: lite)
    return script.formatted(NSRange(location: 0, length: script.text.length))
  }
  static func csv(
    _ data: String, delimiter: UInt8 = 44, rowLimit: Int = .max, columnLimit: Int = .max,
    quote: UInt8? = 34, nullToken: String? = "\\N", cellLimit: Int = .max, stripBOM: Bool = true
  ) throws -> [[String?]] {
    var lines = [[String?]]()
    var fields = [String?]()
    var buffer = [UInt8]()
    var quoted = false
    var hadQuote = false
    var cells = 0
    let bytes = Array(data.utf8)
    var i = stripBOM && bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
    func endField() throws {
      guard cells < cellLimit else { throw PierError(L("file.cellLimit")) }
      cells += 1
      if lines.count >= rowLimit || fields.count >= columnLimit {
        throw PierError(L("ui.paste_at_most_1_000_rows"))
      }
      let text = String(decoding: buffer, as: UTF8.self)
      fields.append(!hadQuote && text == nullToken ? nil : text)
      buffer.removeAll(keepingCapacity: true)
      hadQuote = false
    }
    while i < bytes.count {
      let c = bytes[i]
      if quoted {
        if c == quote {
          if i + 1 < bytes.count && bytes[i + 1] == quote {
            buffer.append(c)
            i += 1
          } else {
            quoted = false
          }
        } else {
          buffer.append(c)
        }
      } else if c == delimiter || c == 10 || c == 13 {
        try endField()
        if c != delimiter {
          if c == 13 && i + 1 < bytes.count && bytes[i + 1] == 10 { i += 1 }
          lines.append(fields)
          fields = []
        }
      } else if c == quote && buffer.isEmpty && !hadQuote {
        hadQuote = true
        quoted = true
      } else if hadQuote || c == quote && delimiter != 9 {
        throw PierError(L("ui.unbalanced_csv_quotes"))
      } else {
        buffer.append(c)
      }
      i += 1
    }
    if quoted { throw PierError(L("ui.unbalanced_csv_quotes")) }
    if hadQuote || !fields.isEmpty || !buffer.isEmpty {
      try endField()
      lines.append(fields)
    }
    return lines
  }
  static func insert(_ table: String, _ cols: [String], _ rows: Cells, lite: Bool) -> String {
    "INSERT INTO \(table) (" + cols.map(ident).joined(separator: ", ") + ") VALUES\n"
      + rows.map { row in "(" + row.map { literal($0, lite: lite) }.joined(separator: ", ") + ")" }
      .joined(separator: ",\n") + ";"
  }
  static func export(
    _ fmt: String, _ cols: [String], _ rows: Cells, table: String, lite: Bool, typed: Bool = false
  )
    throws -> String
  {
    guard let format = ResultFormat(rawValue: fmt) else { throw PierError(L("ui.invalid_result")) }
    var file = ResultFile(format, columns: cols, target: table, lite: lite)
    return try file.start() + file.append(rows, typed: typed) + file.finish()
  }
}
extension SQLLex {
  static func color(_ source: NSString, in area: NSRange, from initial: Mode,
                    words: SQLVocabulary, layout lm: NSLayoutManager) {
    lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: area)
    scan(source, in: area, from: initial, lite: words.dialect.lite) { kind, range in
      let color: NSColor
      switch kind {
      case .string, .identifier: color = Design.positive
      case .comment: color = .secondaryLabelColor
      case .number: color = Design.number
      case .name:
        guard range.length <= 64,
          words.highlighted.contains(source.substring(with: range).uppercased()) else { return }
        color = Design.keyword
      case .punctuation: return
      }
      lm.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
    }
  }
}

final class Editor: NSTextView, NSTextStorageDelegate {
  override func menu(for event: NSEvent) -> NSMenu? {
    let m = super.menu(for: event)?.copy() as? NSMenu ?? NSMenu()
    guard let pane = delegate as? QueryPane else { return m }
    pane.workspace?.owner?.selectFocus(self)
    return pane.editorMenu(m)
  }
  var options = [String]()
  var lines = SQLTextIndex()
  let folding = SQLFolding()
  lazy var assistant = EditorAssist(self)
  private var painted: NSRange?
  private var pendingPaint = false
  private var matching = [NSRange]()
  private var keyboardEdit = false
  private var userInput: UInt16?
  private var markedDuringKeystroke = false
  private var observations = [NSObjectProtocol]()
  private var syntax: SQLVocabulary?
  var sqlSource: NSString {
    if let textStorage { return textStorage.mutableString }
    return string as NSString
  }
  var vocabulary: SQLVocabulary {
    let tab = delegate as? QueryPane
    let server = tab?.workspace?.profile.str("serverVersion") ?? ""
    let dialect = SQLDialect(lite: tab?.profile.lite == true, serverVersion: server)
    if let syntax, dialect == syntax.dialect { return syntax }
    let words = SQLVocabulary.shared(dialect)
    syntax = words
    return words
  }

  func goToLine() {
    guard let container = enclosingScrollView?.superview else { return }
    folding.expand(in: self)
    EditorLineJump.show(in: container, editor: self, offsets: lines.starts)
  }

  var position: String {
    let idx = selectedRange().location
    let row = lines.line(at: idx)
    return L("classic.cursor", [
      "line": String(row + 1), "col": String(idx - lines.starts[row] + 1),
    ])
  }

  deinit {
    for observer in observations { NotificationCenter.default.removeObserver(observer) }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NotificationCenter.default
    for observer in observations { center.removeObserver(observer) }
    observations.removeAll()
    assistant.dismiss()
    guard let window else { return }
    observations.append(center.addObserver(
      forName: NSWindow.didResignKeyNotification, object: window, queue: .main
    ) { [weak self] _ in self?.assistant.dismiss() })
    if let clip = enclosingScrollView?.contentView {
      clip.postsBoundsChangedNotifications = true
      observations.append(center.addObserver(
        forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
      ) { [weak self] _ in self?.editorScrolled() })
    }
  }

  private func editorScrolled() {
    if assistant.visible { assistant.dismiss() }
    queuePaint()
  }
  override func resignFirstResponder() -> Bool {
    let resigned = super.resignFirstResponder()
    if resigned { assistant.dismiss() }
    return resigned
  }

  override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
    guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    else { return false }
    folding.expand(in: self)
    clearPairHighlight()
    return true
  }

  func textStorage(
    _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
    range editedRange: NSRange, changeInLength delta: Int
  ) {
    guard editedMask.contains(.editedCharacters) else { return }
    lines.update(textStorage.mutableString, edited: editedRange, delta: delta)
    painted = nil
    queuePaint()
  }

  func highlight() {
    isAutomaticTextCompletionEnabled = false
    textStorage?.delegate = self
    lines.reset(sqlSource, lite: vocabulary.dialect.lite)
    painted = nil
    renderVisibleSQL()
  }

  func userEdited() {
    assistant.dismiss()
    folding.expand(in: self)
    if lines.length != textStorage?.length || textStorage?.delegate !== self {
      highlight()
    } else {
      renderVisibleSQL()
    }
  }

  private func queuePaint() {
    guard !pendingPaint else { return }
    pendingPaint = true
    DispatchQueue.main.async { [weak self] in
      self?.pendingPaint = false
      self?.renderVisibleSQL()
    }
  }

  /// Use temporary attributes only. A scroll within the buffered window
  /// does not retokenize any text. Layout and undo never see formatting edits.
  private func renderVisibleSQL() {
    guard let lm = layoutManager, let container = textContainer else { return }
    let source = sqlSource
    guard source.length == lines.length, source.length > 0 else { return }
    let words = vocabulary
    var visible = NSRange(location: 0, length: min(4096, source.length))
    if source.length > 4096 && enclosingScrollView != nil && !visibleRect.isEmpty {
      let viewport = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
      let glyphs = lm.glyphRange(forBoundingRect: viewport, in: container)
      let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
      if chars.location != NSNotFound, chars.length > 0 { visible = chars }
    }
    if let painted, NSIntersectionRange(painted, visible) == visible { return }
    let startLine = max(0, lines.line(at: visible.location) - 12)
    let endLine = lines.line(at: NSMaxRange(visible)) + 13
    let start = max(lines.starts[startLine], visible.location - 8192)
    let end = min(
      endLine < lines.starts.count ? lines.starts[endLine] : source.length,
      NSMaxRange(visible) + 8192)
    guard end > start else { return }
    let area = NSRange(location: start, length: end - start)
    painted = area
    SQLLex.color(source, in: area, from: lines.mode(in: source, at: start), words: words, layout: lm)
  }

  private func clearPairHighlight() {
    guard !matching.isEmpty, let lm = layoutManager else { return }
    for range in matching where NSMaxRange(range) <= sqlSource.length {
      lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
    }
    matching.removeAll(keepingCapacity: true)
  }

  func userSelectionChanged() {
    assistant.dismiss()
    let selected = selectedRange()
    if selected.length == 0, let region = folding.regions.first(where: {
      selected.location > $0.location && selected.location < NSMaxRange($0)
    }) { folding.expand(region, in: self) }
    guard let lm = layoutManager else { return }
    let text = sqlSource
    clearPairHighlight()
    guard !hasMarkedText(), selected.length == 0, text.length == lines.length,
      let pair = SQLPairs.match(in: text, caret: selected.location, lines: &lines) else { return }
    matching = pair
    for range in pair {
      lm.addTemporaryAttribute(.backgroundColor, value: Design.selectedRow, forCharacterRange: range)
    }
  }

  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    guard Preferences.numbers else { return }
    guard let lm = layoutManager, let container = textContainer else { return }
    let starts = lines.starts
    let origin = textContainerOrigin
    let gutter = origin.x - 6
    Design.chrome.setFill()
    NSRect(x: 0, y: rect.minY, width: gutter, height: rect.height).fill()
    Design.rule.setFill()
    NSRect(x: gutter, y: rect.minY, width: 1, height: rect.height).fill()
    let range = lm.glyphRange(
      forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
    let lineFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    let selected = selectedRange().location
    func drawLine(_ y: CGFloat, _ number: Int, _ current: Bool) {
      if current && selectedRange().length == 0 {
        Design.chrome.setFill()
        let height = ceil(font.map { $0.ascender - $0.descender + $0.leading } ?? 16) + 2
        NSRect(
          x: gutter + 1, y: round(y + origin.y), width: bounds.width - gutter - 1,
          height: height
        ).fill()
      }
      let hidden = !folding.regions.isEmpty && folding.collapsed(on: number - 1, in: self) != nil
      let value = (hidden ? "▸" + String(number) : String(number)) as NSString
      let attrs: [NSAttributedString.Key: Any] = [
        .font: lineFont,
        .foregroundColor: current ? Design.accent : Design.muted.withAlphaComponent(0.75),
      ]
      value.draw(
        at: NSPoint(
          x: round(gutter - value.size(withAttributes: attrs).width - 7), y: round(y + origin.y + 2)
        ), withAttributes: attrs)
    }
    lm.enumerateLineFragments(forGlyphRange: range) { frame, _, _, glyph, _ in
      let idx = lm.characterIndexForGlyph(at: glyph.location)
      let row = self.lines.line(at: idx)
      if starts[row] == idx {
        drawLine(frame.minY, row + 1, self.lines.line(at: selected) == row)
      }
    }
    if lm.extraLineFragmentTextContainer != nil {
      drawLine(lm.extraLineFragmentRect.minY, starts.count, selected == starts.last)
    }
  }
  override func complete(_ sender: Any?) {
    assistant.show(manual: true)
  }

  override func completions(
    forPartialWordRange range: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>?
  ) -> [String] {
    let source = sqlSource
    guard range.location != NSNotFound, NSMaxRange(range) <= source.length else { return [] }
    let prefix = source.substring(with: range)
    let words = vocabulary
    var matches = Array(words.matching(prefix.uppercased(), fuzzy: false))
    matches += localObjects(prefix)
    if let context = completionContext(at: NSMaxRange(range)) {
      matches = context.choices(vocabulary: words, options: EditorOptions.current, catalog: localObjects(prefix))
    }
    return matches.prefix(100).map { $0.kind == .function && $0.name == "COUNT" ? "COUNT(*)" : $0.displayName }
  }

  override func mouseDown(with event: NSEvent) {
    assistant.dismiss()
    let point = convert(event.locationInWindow, from: nil)
    if Preferences.numbers, point.x < textContainerOrigin.x, !folding.regions.isEmpty {
      let offset = characterIndexForInsertion(at: point)
      let row = lines.line(at: offset)
      if let region = folding.collapsed(on: row, in: self) {
        folding.expand(region, in: self)
        return
      }
    }
    super.mouseDown(with: event)
  }

  override func insertTab(_ sender: Any?) {
    if hasMarkedText() { super.insertTab(sender); return }
    if assistant.hasChoices {
      assistant.acceptSelected()
    } else if selectedRange().length > 0 {
      indentLines(reverse: false)
    } else if Preferences.indent > 0 {
      insertText(String(repeating: " ", count: Preferences.indent), replacementRange: selectedRange())
    } else {
      super.insertTab(sender)
    }
  }

  override func insertBacktab(_ sender: Any?) {
    if hasMarkedText() { super.insertBacktab(sender); return }
    indentLines(reverse: true)
  }

  private func indentLines(reverse: Bool) {
    let text = sqlSource
    let selection = selectedRange()
    let range = text.lineRange(for: selection)
    let result = SQLIndent.shift(text.substring(with: range), spaces: Preferences.indent, reverse: reverse)
    if SQL.sameName(text.substring(with: range), result) { return }
    insertText(result, replacementRange: range)
    if selection.length > 0 {
      setSelectedRange(NSRange(location: range.location, length: result.utf16.count))
    } else {
      let target = max(range.location, selection.location + result.utf16.count - range.length)
      setSelectedRange(NSRange(location: target, length: 0))
    }
  }

  override func setMarkedText(
    _ string: Any, selectedRange: NSRange, replacementRange: NSRange
  ) {
    markedDuringKeystroke = true
    assistant.dismiss()
    super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
  }

  override func insertText(_ input: Any, replacementRange replacement: NSRange) {
    let text = sqlSource
    let range = replacement.location == NSNotFound ? selectedRange() : replacement
    let value = (input as? String) ?? (input as? NSAttributedString)?.string ?? ""
    guard keyboardEdit, !hasMarkedText(), !markedDuringKeystroke, value.utf16.count == 1,
      let key = value.utf16.first, range == selectedRange(), selectedRanges.count == 1,
      NSMaxRange(range) <= text.length, lines.length == text.length
    else {
      super.insertText(input, replacementRange: replacement)
      return
    }
    userInput = key
    if EditorOptions.current.pairs {
      if range.length == 0, SQLPairs.skip(key, text: text, caret: range.location) {
        setSelectedRange(NSRange(location: range.location + 1, length: 0))
        return
      }
      if SQLPairs.opens(key), let pair = SQLPairs.wrap(
        key, text: text, selection: range, mode: lines.mode(in: text, at: range.location))
      {
        super.insertText(pair.value, replacementRange: range)
        setSelectedRange(NSRange(location: range.location + 1, length: range.length))
        return
      }
    }
    super.insertText(input, replacementRange: replacement)
  }

  override func keyDown(with event: NSEvent) {
    guard isEditable, !hasMarkedText(), delegate is QueryPane else {
      assistant.dismiss()
      super.keyDown(with: event)
      return
    }
    let modifiers = event.modifierFlags.intersection([.control, .command, .option, .shift])
    if !event.modifierFlags.isDisjoint(with: [.control, .command, .function]),
      canSuggest, Shortcuts.shared.matches("ui.complete", Chord(event))
    {
      complete(nil)
      return
    }
    if assistant.visible, modifiers.isEmpty {
      if event.keyCode == 53 { assistant.dismiss(); return }
      if assistant.hasChoices {
        switch event.keyCode {
        case 125: assistant.move(1); return
        case 126: assistant.move(-1); return
        case 36, 48, 76: assistant.acceptSelected(); return
        default: break
        }
      }
    }
    let wasOpen = assistant.visible
    assistant.dismiss()
    let key = event.keyCode
    let range = selectedRange()
    if key == 51, modifiers.isEmpty, range.length == 0, selectedRanges.count == 1,
      EditorOptions.current.pairs, SQLPairs.empty(sqlSource, caret: range.location)
    {
      super.insertText("", replacementRange: NSRange(location: range.location - 1, length: 2))
      return
    }
    userInput = nil
    keyboardEdit = modifiers.isDisjoint(with: [.control, .command])
    markedDuringKeystroke = false
    super.keyDown(with: event)
    keyboardEdit = false
    guard !markedDuringKeystroke, !hasMarkedText(), EditorOptions.current.automatic else { return }
    if let c = userInput, (SQLLex.isName(c) || [40, 41, 44, 46].contains(c) || wasOpen) {
      assistant.schedule(immediate: wasOpen || [40, 41, 44, 46].contains(c))
    } else if wasOpen && key == 51 {
      assistant.schedule(immediate: true)
    }
  }
}

enum SQLIndent {
  static func shift(_ source: String, spaces: Int, reverse: Bool) -> String {
    let pad = spaces > 0 ? String(repeating: " ", count: spaces) : "\t"
    let text = source as NSString
    var result = ""
    var i = 0
    while i < text.length {
      let line = text.lineRange(for: NSRange(location: i, length: 0))
      let raw = text.substring(with: line)
      if reverse {
        let cut = raw.hasPrefix("\t") ? 1 : raw.prefix(spaces == 0 ? 4 : spaces).prefix { $0 == " " }.count
        result += raw.dropFirst(cut)
      } else {
        result += pad + raw
      }
      i = NSMaxRange(line)
    }
    return result
  }
}
