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
    if v is NSNull { return "NULL" }
    if v is BinaryCell || v is SQLiteNumber { return FieldValue(v).literal(lite: lite) }
    let s = cellText(v)
    if lite && s.utf8.contains(0) { return FieldValue.text(s).literal(lite: true) }
    if !lite && (s.utf8.contains(92) || s.utf8.contains(0)) {
      return "CONVERT(X'" + FieldCodec.hex(Data(s.utf8)) + "' USING utf8mb4)"
    }
    return "'" + s.replacingOccurrences(of: "'", with: "''", options: .literal) + "'"
  }
  static func current(_ sql: String, _ range: NSRange, lite: Bool = false) -> String {
    let script = SQLScript(sql, lite: lite)
    guard let selected = script.range(range, scope: .automatic) else { return "" }
    return script.text.substring(with: selected)
  }
  static let lex = try! NSRegularExpression(
    pattern:
      #"(?is)'(?:''|\\.|[^'\\])*'|"(?:""|\\.|[^"\\])*"|`(?:``|[^`])*`|--[ \t][^\n]*|#[^\n]*|/\*.*?\*/|\b(?:select|from|where|join|left|right|inner|outer|full|on|and|or|not|as|like|in|is|null|distinct|count|sum|avg|max|min|coalesce|case|when|then|else|end|by|group|order|limit|offset|having|desc|asc|values|update|insert|into|delete|create|alter|drop|table|show|index|view|explain|with|recursive|primary|key|default|begin|commit|rollback|union|all|set)\b|\b[0-9]+(?:\.[0-9]+)?\b"#
  )
  static func format(_ sql: String, lite: Bool = false) -> String {
    let script = SQLScript(sql, lite: lite)
    return script.formatted(NSRange(location: 0, length: script.text.length))
  }
  static func csv(
    _ data: String, delimiter: UInt8 = 44, rowLimit: Int = .max, columnLimit: Int = .max,
    quote: UInt8? = 34, nullToken: String? = "\\N", cellLimit: Int = .max
  ) throws -> [[String?]] {
    var lines = [[String?]]()
    var fields = [String?]()
    var buffer = [UInt8]()
    var quoted = false
    var hadQuote = false
    var cells = 0
    let bytes = Array(data.utf8)
    var i = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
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
final class Editor: NSTextView {
  override func menu(for event: NSEvent) -> NSMenu? {
    let m = super.menu(for: event)?.copy() as? NSMenu ?? NSMenu()
    guard let pane = delegate as? QueryPane else { return m }
    pane.workspace?.owner?.selectFocus(self)
    return pane.editorMenu(m)
  }
  var options = [String]()
  private var completionID = 0
  private var directoryOptions = [String]()
  private var starts = [0]

  func goToLine() {
    guard let container = enclosingScrollView?.superview else { return }
    rebuildLineIndex()
    EditorLineJump.show(in: container, editor: self, offsets: starts)
  }

  var position: String {
    let idx = selectedRange().location
    var a = 0
    var b = starts.count
    while a < b {
      let m = (a + b) / 2
      if starts[m] <= idx { a = m + 1 } else { b = m }
    }
    let line = max(1, a)
    return L("classic.cursor", ["line": String(line), "col": String(idx - starts[line - 1] + 1)])
  }
  private func rebuildLineIndex() {
    starts = [0]
    let text = string as NSString
    var i = 0
    while i < text.length {
      i = NSMaxRange(text.lineRange(for: NSRange(location: i, length: 0)))
      if i < text.length || [10, 13].contains(text.character(at: i - 1)) { starts.append(i) }
    }
    needsDisplay = true
  }
  override func drawBackground(in rect: NSRect) {
    super.drawBackground(in: rect)
    guard Preferences.numbers else { return }
    guard let lm = layoutManager, let container = textContainer else { return }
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
      let value = String(number) as NSString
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
      var lo = 0
      var hi = self.starts.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if self.starts[mid] < idx { lo = mid + 1 } else { hi = mid }
      }
      if lo < self.starts.count, self.starts[lo] == idx {
        drawLine(
          frame.minY, lo + 1,
          selected >= idx
            && (lo + 1 == self.starts.count || selected < self.starts[lo + 1]
              || (lo + 2 == self.starts.count && lm.extraLineFragmentTextContainer == nil))
        )
      }
    }
    if lm.extraLineFragmentTextContainer != nil {
      drawLine(lm.extraLineFragmentRect.minY, starts.count, true)
    }
  }
  override func complete(_ sender: Any?) {
    completionID += 1
    let id = completionID
    let range = rangeForUserCompletion
    guard let tab = delegate as? QueryPane, let ws = tab.workspace,
      SQL.sameName(tab.dbName, ws.database), let service = ws.directory?.service,
      range.location != NSNotFound, NSMaxRange(range) <= (string as NSString).length
    else {
      super.complete(sender)
      return
    }
    let prefix = (string as NSString).substring(with: range)
    service.complete(prefix) { [weak self, weak service] words in
      guard let self, let service, self.completionID == id, self.window?.firstResponder === self,
        (self.delegate as? QueryPane)?.workspace?.directory?.service === service,
        NSEqualRanges(self.rangeForUserCompletion, range),
        SQL.sameName((self.string as NSString).substring(with: range), prefix)
      else { return }
      self.showCompletions(words)
    }
  }
  private func showCompletions(_ words: [String]) {
    directoryOptions = words
    super.complete(nil)
    directoryOptions.removeAll()
  }
  override func completions(
    forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>?
  ) -> [String] {
    let prefix = (string as NSString).substring(with: charRange).lowercased()
    let words =
      [
        "SELECT", "FROM", "WHERE", "ORDER BY", "GROUP BY", "LIMIT", "JOIN", "EXPLAIN", "UPDATE",
        "INSERT INTO", "DELETE FROM", "CREATE TABLE", "COUNT(*)",
      ] + directoryOptions
    var matches = words.filter { $0.lowercased().hasPrefix(prefix) }
    for word in options {
      if matches.count >= 100 { break }
      if word.lowercased().hasPrefix(prefix) { matches.append(word) }
    }
    return Array(matches.prefix(100))
  }
  override func insertTab(_ sender: Any?) {
    guard Preferences.indent > 0, selectedRange().length == 0 else {
      super.insertTab(sender)
      return
    }
    insertText(String(repeating: " ", count: Preferences.indent), replacementRange: selectedRange())
  }
  override func keyDown(with e: NSEvent) {
    if e.keyCode == 49 && e.modifierFlags.contains(.control) {
      complete(nil)
      return
    }
    super.keyDown(with: e)
  }
  func highlight() {
    guard let lm = layoutManager, let container = textContainer else { return }
    rebuildLineIndex()
    let len = (string as NSString).length
    let area = NSRange(location: 0, length: len)
    if len > 150000 { return }
    lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: area)
    let source = string as NSString
    SQL.lex.enumerateMatches(in: string, range: area) { m, _, _ in
      guard let r = m?.range else { return }
      let c = source.character(at: r.location)
      let color: NSColor =
        [39, 34, 96].contains(c)
        ? Design.positive
        : ([35, 45, 47].contains(c)
          ? .secondaryLabelColor : ((48...57).contains(c) ? Design.number : Design.keyword))
      lm.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: r)
    }
    _ = container
  }
}
