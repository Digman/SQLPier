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
        throw PierError(L("file.unbalancedQuotes"))
      } else {
        buffer.append(c)
      }
      i += 1
    }
    if quoted { throw PierError(L("file.unbalancedQuotes")) }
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
}
extension SQLLex {
  fileprivate static let keywordLimit = 64

  static func color(_ source: NSString, in area: NSRange, from initial: Mode,
                    words: SQLVocabulary, layout lm: NSLayoutManager,
                    clip: NSRange? = nil, firstWord: Int? = nil) {
    lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: clip ?? area)
    scan(source, in: area, from: initial, lite: words.dialect.lite) { kind, range in
      let visible = clip.map { NSIntersectionRange($0, range) } ?? range
      guard visible.length > 0 else { return }
      let color: NSColor
      switch kind {
      case .string, .identifier: color = Design.positive
      case .comment: color = .secondaryLabelColor
      case .name, .number:
        let start = range.location == area.location ? firstWord ?? range.location : range.location
        if (48...57).contains(source.character(at: start)) {
          color = Design.number
        } else {
          let word = NSRange(location: start, length: NSMaxRange(range) - start)
          guard word.length <= keywordLimit,
            words.highlighted.contains(source.substring(with: word).uppercased()) else { return }
          color = Design.keyword
        }
      case .punctuation: return
      }
      lm.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: visible)
    }
  }
}

extension SQLTextIndex {
  // The viewport can cut through a word or a comment marker. Read enough
  // context to classify both ends, but only paint the requested interval.
  mutating func color(_ source: NSString, in area: NSRange, words: SQLVocabulary, layout: NSLayoutManager) {
    guard area.length > 0 else { return }
    let start = Self.safeStart(in: source, before: area.location)
    let initial = mode(in: source, at: start)
    let head = initial == .code && SQLLex.isName(source.character(at: start))
      ? wordStart(in: source, at: start) : start
    let limit = NSMaxRange(area)
    let end = SQLLex.isBreak(source.character(at: limit - 1))
      ? limit : min(source.length, limit + SQLLex.keywordLimit)
    let scan = NSRange(location: start, length: end - start)
    SQLLex.color(source, in: scan, from: initial, words: words, layout: layout,
      clip: scan == area ? nil : area, firstWord: head)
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
  var queryLayout: EditorLayout?
  // NSTextView 的便利初始化会重入子类初始化，等文本系统建好再创建折叠状态。
  private(set) lazy var folding = SQLFolding()
  lazy var assistant = EditorAssist(self)
  private var painted = [NSRange]()
  private var changedLines: NSRange?
  private var pendingPaint = false
  private var matching = [NSRange]()
  private var pairTarget: Int?
  private var previousSelection: NSRange?
  private var rulerViewport = NSRect.zero
  private var keyboardEdit = false
  // Only pairs inserted by this editor participate in skip/delete. Ranges
  // enclose both delimiters, in the same UTF-16 offsets as NSTextStorage.
  private var generatedPairs = [NSRange]()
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
    let viewport = visibleRect
    if viewport.minY != rulerViewport.minY || viewport.size != rulerViewport.size {
      rulerViewport = viewport
      invalidateLineRuler()
    }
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
    if !generatedPairs.isEmpty {
      let previousEnd = NSMaxRange(editedRange) - delta
      // Keep the enclosing pairs while typing inside them. Replacing either
      // endpoint (including undo, paste and document replacement) retires it.
      generatedPairs.removeAll { editedRange.location <= $0.location || previousEnd >= NSMaxRange($0) }
      for i in generatedPairs.indices { generatedPairs[i].length += delta }
    }
    pairTarget = nil
    previousSelection = nil
    let dirty = lines.update(textStorage.mutableString, edited: editedRange, delta: delta)
    if let dirty, changedLines == nil, painted.count == 1,
      dirty.location >= painted[0].location, NSMaxRange(dirty) <= NSMaxRange(painted[0]) + delta
    {
      painted[0].length += delta
      changedLines = dirty
    } else {
      changedLines = nil
      painted.removeAll(keepingCapacity: true)
    }
    invalidateLineRuler()
    queuePaint()
  }

  func highlight() {
    isAutomaticTextCompletionEnabled = false
    textStorage?.delegate = self
    clearPairHighlight()
    lines.reset(sqlSource, lite: vocabulary.dialect.lite)
    refreshVisibleLayout()
  }

  func refreshVisibleLayout() {
    invalidateLineRuler()
    previousSelection = nil
    pendingPaint = false
    changedLines = nil
    painted.removeAll(keepingCapacity: true)
    renderVisibleSQL()
  }

  func userEdited() {
    assistant.dismiss()
    folding.expand(in: self)
    if lines.length != textStorage?.length || textStorage?.delegate !== self {
      highlight()
    } else {
      paintIfNeeded()
    }
  }

  private func queuePaint() {
    guard !pendingPaint else { return }
    pendingPaint = true
    DispatchQueue.main.async { [weak self] in self?.paintIfNeeded() }
  }

  func paintIfNeeded() {
    guard pendingPaint else { return }
    pendingPaint = false
    renderVisibleSQL()
  }

  /// Use temporary attributes only. A scroll within the buffered window
  /// does not retokenize any text. Layout and undo never see formatting edits.
  private func renderVisibleSQL() {
    guard let lm = layoutManager, let container = textContainer else { return }
    let source = sqlSource
    guard source.length == lines.length, source.length > 0 else { return }
    let words = vocabulary
    let dirty = changedLines
    changedLines = nil
    var visible = NSRange(location: 0, length: min(4096, source.length))
    if source.length > 4096 && enclosingScrollView != nil && !visibleRect.isEmpty {
      let viewport = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
      let glyphs = lm.glyphRange(forBoundingRect: viewport, in: container)
      let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
      if isHorizontallyResizable, chars.length > 8192 {
        if dirty != nil { painted.removeAll(keepingCapacity: true) }
        paintHorizontalLines(glyphs, viewport: viewport, layout: lm)
        return
      }
      if chars.location != NSNotFound, chars.length > 0 { visible = chars }
    }
    if painted.count == 1, NSIntersectionRange(painted[0], visible) == visible {
      if let dirty, dirty.length > 0 {
        lines.color(source, in: dirty, words: words, layout: lm)
      }
      return
    }
    let startLine = max(0, lines.line(at: visible.location) - 12)
    let endLine = lines.line(at: NSMaxRange(visible)) + 13
    let start = max(lines.starts[startLine], visible.location - 8192)
    let end = min(
      endLine < lines.starts.count ? lines.starts[endLine] : source.length,
      NSMaxRange(visible) + 8192)
    guard end > start else { return }
    let area = NSRange(location: start, length: end - start)
    painted = [area]
    lines.color(source, in: area, words: words, layout: lm)
    // Keep the input modes of the painted lines for the next local edit.
    let boundary = lines.starts[lines.line(at: end)]
    if boundary > start { _ = lines.mode(in: source, at: boundary) }
  }

  // TextKit 在不换行时返回整段字形。按各行的左右边界着色，避免将离屏长行一并扫描。
  private func paintHorizontalLines(_ glyphs: NSRange, viewport: NSRect, layout lm: NSLayoutManager) {
    let source = sqlSource, words = vocabulary
    var next = [NSRange]()
    lm.enumerateLineFragments(forGlyphRange: glyphs) { frame, used, _, line, _ in
      guard used.maxX >= viewport.minX, line.length > 0 else { return }
      // Mixed-direction text can expose disjoint logical spans. The two
      // viewport edges alone cannot bound them. Keep TextKit's full fragment.
      let visible = lm.horizontalGlyphs(in: line, frame: frame, used: used, viewport: viewport)
        ?? NSIntersectionRange(line, glyphs)
      guard visible.length > 0 else { return }
      let chars = lm.characterRange(forGlyphRange: visible, actualGlyphRange: nil)
      if self.painted.indices.contains(next.count) {
        let cached = self.painted[next.count]
        if NSIntersectionRange(cached, chars) == chars {
          next.append(cached)
          return
        }
      }
      let row = self.lines.line(at: chars.location)
      let start = max(self.lines.starts[row], chars.location - 1024)
      let last = self.lines.line(at: max(chars.location, NSMaxRange(chars) - 1))
      let rowEnd = last + 1 < self.lines.starts.count ? self.lines.starts[last + 1] : source.length
      let end = min(rowEnd, NSMaxRange(chars) + 256)
      let area = NSRange(location: start, length: end - start)
      self.lines.color(source, in: area, words: words, layout: lm)
      next.append(area)
    }
    painted = next
  }

  private func clearPairHighlight() {
    pairTarget = nil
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
    updateLineHighlights(selected)
    guard let lm = layoutManager else { return }
    let text = sqlSource
    guard !hasMarkedText(), selected.length == 0, text.length == lines.length,
      let target = SQLPairs.target(in: text, caret: selected.location)
    else { clearPairHighlight(); return }
    guard pairTarget != target else { return }
    let pair = SQLPairs.match(in: text, at: target, lines: &lines) ?? []
    if pair == matching {
      pairTarget = target
      return
    }
    clearPairHighlight()
    pairTarget = target
    matching = pair
    for range in pair {
      lm.addTemporaryAttribute(.backgroundColor, value: Design.selectedRow, forCharacterRange: range)
    }
  }

  // TextKit handles text selection. Only the caret fragment and the first
  // fragment of its logical line own extra decoration, which may be separate.
  private func updateLineHighlights(_ selection: NSRange) {
    defer { previousSelection = selection }
    guard previousSelection != selection, let lm = layoutManager else { return }
    let viewport = visibleRect
    guard let old = previousSelection, lines.length == textStorage?.length,
      old.location <= lines.length, selection.location <= lines.length else {
      // After an edit the old offsets no longer describe the same lines.
      // Let TextKit lay out the viewport here. Deferring it can make
      // didChangeText compute display rectangles for the entire suffix.
      setNeedsDisplay(viewport)
      invalidateLineRuler()
      return
    }
    let origin = textContainerOrigin
    func strip(_ offset: Int) -> NSRect {
      let frame: NSRect
      if offset == lines.length, lm.extraLineFragmentTextContainer != nil {
        frame = lm.extraLineFragmentRect
      } else {
        let index = min(offset, lines.length - 1)
        guard index >= 0, index < lm.firstUnlaidCharacterIndex() else { return viewport }
        frame = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: index),
          effectiveRange: nil, withoutAdditionalLayout: true)
      }
      guard frame.height > 0 else { return viewport }
      return NSRect(x: viewport.minX, y: frame.minY + origin.y, width: viewport.width, height: frame.height)
    }
    let before = lines.line(at: old.location), after = lines.line(at: selection.location)
    if before != after && (queryLayout?.numbers ?? Preferences.numbers) {
      for row in [before, after] {
        let rect = strip(lines.starts[row])
        if isHorizontallyResizable, let ruler = enclosingScrollView?.verticalRulerView {
          let y = ruler.convert(rect, from: self).minY
          ruler.setNeedsDisplay(NSRect(x: 0, y: y, width: ruler.bounds.width, height: rect.height))
        } else {
          setNeedsDisplay(rect, avoidAdditionalLayout: true)
        }
      }
    }
    if queryLayout?.highlightsLine ?? Preferences.numbers {
      let from = old.length == 0 ? strip(old.location) : nil
      let to = selection.length == 0 ? strip(selection.location) : nil
      if from != to || from == viewport {
        if let from { setNeedsDisplay(from, avoidAdditionalLayout: true) }
        if let to { setNeedsDisplay(to, avoidAdditionalLayout: true) }
      }
    }
  }

  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    drawLines(in: rect)
  }

  func drawLines(in rect: NSRect, ruler: EditorLineRuler? = nil) {
    let numbers = ruler != nil || ((queryLayout?.numbers ?? Preferences.numbers) && queryLayout?.wraps != false)
    let selection = selectedRange()
    let highlight = ruler == nil && selection.length == 0 && (queryLayout?.highlightsLine ?? numbers)
    guard numbers || highlight, let lm = layoutManager, let container = textContainer else { return }
    let origin = ruler?.convert(textContainerOrigin, from: self) ?? textContainerOrigin
    let gutter = numbers ? (ruler.map { $0.bounds.width - 1 } ?? (origin.x - 6)) : -1
    if numbers {
      Design.chrome.setFill()
      NSRect(x: 0, y: rect.minY, width: gutter, height: rect.height).fill()
      Design.rule.setFill()
      NSRect(x: gutter, y: rect.minY, width: 1, height: rect.height).fill()
    }
    let lineFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    let offset = queryLayout == nil ? 2
      : lm.defaultBaselineOffset(for: font ?? lineFont) - lm.defaultBaselineOffset(for: lineFont)
    let current = lines.line(at: selection.location)
    func drawLine(_ frame: NSRect, row: Int, first: Bool, caret: Bool) {
      let y = frame.minY + origin.y
      if highlight && caret {
        Design.chrome.setFill()
        NSRect(x: gutter + 1, y: y, width: bounds.width - gutter - 1, height: frame.height).fill()
      }
      guard numbers && first else { return }
      let hidden = !folding.regions.isEmpty && folding.collapsed(on: row, in: self) != nil
      let value = ((hidden ? "▸" : "") + String(row + 1)) as NSString
      let attrs: [NSAttributedString.Key: Any] = [
        .font: lineFont,
        .foregroundColor: row == current ? Design.accent : Design.muted.withAlphaComponent(0.75),
      ]
      value.draw(at: NSPoint(x: round(gutter - value.size(withAttributes: attrs).width - 7),
        y: round(y + offset)), withAttributes: attrs)
    }
    let viewport = NSRect(x: 0, y: rect.minY - origin.y, width: rect.width, height: rect.height)
    let range = lm.glyphRange(forBoundingRect: viewport, in: container)
    lm.enumerateLineFragments(forGlyphRange: range) { frame, _, _, glyph, _ in
      let idx = lm.characterIndexForGlyph(at: glyph.location)
      let row = self.lines.line(at: idx)
      let first = self.lines.starts[row] == idx
      var caret = false
      if highlight && current == row {
        let end = NSMaxRange(lm.characterRange(forGlyphRange: glyph, actualGlyphRange: nil))
        caret = selection.location >= idx && (selection.location < end || end == self.lines.length)
      }
      drawLine(frame, row: row, first: first, caret: caret)
    }
    if lm.extraLineFragmentTextContainer != nil {
      drawLine(lm.extraLineFragmentRect, row: lines.starts.count - 1, first: true,
        caret: selection.location == lines.starts.last)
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
    if Preferences.numbers, point.x < textContainerOrigin.x, expandFold(at: point) { return }
    super.mouseDown(with: event)
  }

  @discardableResult
  func expandFold(at point: NSPoint) -> Bool {
    guard !folding.regions.isEmpty else { return false }
    let row = lines.line(at: characterIndexForInsertion(at: point))
    guard let region = folding.collapsed(on: row, in: self) else { return false }
    folding.expand(region, in: self)
    return true
  }

  override func insertNewline(_ sender: Any?) {
    let caret = selectedRange()
    guard isEditable, delegate is QueryPane, EditorOptions.current.autoIndent == true,
      !hasMarkedText(), !markedDuringKeystroke, caret.length == 0, selectedRanges.count == 1,
      let pad = SQLIndent.continuation(sqlSource, at: caret.location, lines: &lines)
    else { super.insertNewline(sender); return }
    super.insertText("\n" + pad, replacementRange: caret)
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
      if range.length == 0, let pair = generatedPairs.last, NSMaxRange(pair) == range.location + 1,
        SQLPairs.skip(key, text: text, caret: range.location) {
        generatedPairs.removeLast()
        setSelectedRange(NSRange(location: range.location + 1, length: 0))
        return
      }
      if SQLPairs.opens(key), let pair = SQLPairs.wrap(
        key, text: text, selection: range, mode: lines.mode(in: text, at: range.location))
      {
        let length = text.length
        super.insertText(pair.value, replacementRange: range)
        guard sqlSource.length == length + 2 else { return }
        generatedPairs.append(NSRange(location: range.location, length: range.length + 2))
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
        case 48: assistant.acceptSelected(); return
        case 36, 76:
          if EditorOptions.current.tabOnly != true { assistant.acceptSelected(); return }
        default: break
        }
      }
    }
    let wasOpen = assistant.visible
    assistant.dismiss()
    let key = event.keyCode
    let range = selectedRange()
    if key == 51, modifiers.isEmpty, range.length == 0, selectedRanges.count == 1,
      generatedPairs.last == NSRange(location: range.location - 1, length: 2),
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
    if let c = userInput, !SQLLex.isBreak(c), (SQLLex.isName(c) || [40, 41, 44, 46].contains(c) || wasOpen) {
      assistant.schedule(immediate: wasOpen || [40, 41, 44, 46].contains(c))
    } else if wasOpen && key == 51 {
      assistant.schedule(immediate: true)
    }
  }

  func rememberFunctionPair() {
    let caret = selectedRange().location
    if SQLPairs.empty(sqlSource, caret: caret) {
      generatedPairs.append(NSRange(location: caret - 1, length: 2))
    }
  }
}

enum SQLIndent {
  /// 仅复制光标前已有的前导空白，不能向多行字符串或带引号的标识符写入空格。
  static func continuation(_ text: NSString, at caret: Int, lines: inout SQLTextIndex) -> String? {
    guard lines.length == text.length, (0...text.length).contains(caret) else { return nil }
    let start = lines.starts[lines.line(at: caret)]
    var end = start
    while end < caret {
      let c = text.character(at: end)
      guard c == 32 || c == 9 else { break }
      end += 1
    }
    guard end > start, lines.canIndent(in: text, at: caret) else { return nil }
    return text.substring(with: NSRange(location: start, length: end - start))
  }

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
