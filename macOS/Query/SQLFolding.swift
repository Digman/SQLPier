import AppKit

enum SQLFold {
  /// Keep the header line and the trailing line separator. This is display
  /// metadata only; it never replaces text in the document or the undo stack.
  static func range(_ text: NSString, selection: NSRange, lite: Bool) -> NSRange? {
    guard selection.location <= text.length,
      selection.length <= text.length - selection.location else { return nil }
    var best: NSRange?
    func consider(_ region: NSRange, closing: Int = 0) {
      guard region.location <= selection.location, NSMaxRange(region) >= NSMaxRange(selection)
      else { return }
      var firstEnd = 0
      text.getLineStart(nil, end: nil, contentsEnd: &firstEnd,
        for: NSRange(location: region.location, length: 0))
      var end = NSMaxRange(region)
      while end > firstEnd && SQLLex.isBreak(text.character(at: end - 1)) { end -= 1 }
      guard firstEnd > 0 else { return }
      // Keep the closing token visible next to the fold marker.
      end -= closing
      guard end > firstEnd else { return }
      let hidden = NSRange(location: firstEnd, length: end - firstEnd)
      if best == nil || hidden.length < best!.length { best = hidden }
    }
    if selection.length > 0 {
      consider(selection)
      if let best { return best }
    }
    var brackets = [Int]()
    var blocks = [Int]()
    var lastWord = ""
    SQLLex.scan(text, in: NSRange(location: 0, length: text.length), lite: lite) { kind, range in
      switch kind {
      case .comment:
        let closed = range.length >= 4 && text.character(at: range.location) == 47
          && text.character(at: NSMaxRange(range) - 2) == 42
          && text.character(at: NSMaxRange(range) - 1) == 47
        consider(range, closing: closed ? 2 : 0)
      case .punctuation:
        let c = text.character(at: range.location)
        if c == 40 { brackets.append(range.location) }
        if c == 41, let start = brackets.popLast() {
          consider(NSRange(location: start, length: NSMaxRange(range) - start), closing: 1)
        }
        lastWord = ""
      case .name:
        let value = range.length <= 8 ? text.substring(with: range).uppercased() : ""
        if value == "BEGIN" || (value == "CASE" && lastWord != "END") {
          blocks.append(range.location)
        } else if value == "END" {
          var i = NSMaxRange(range)
          while i < text.length && text.character(at: i) <= 32 { i += 1 }
          let start = i
          while i < text.length && SQLLex.isName(text.character(at: i)) { i += 1 }
          let next = text.substring(with: NSRange(location: start, length: i - start)).uppercased()
          if !["IF", "LOOP", "WHILE", "REPEAT"].contains(next), let open = blocks.popLast() {
            consider(NSRange(location: open, length: NSMaxRange(range) - open), closing: range.length)
          }
        }
        lastWord = value
      default: break
      }
    }
    if best == nil {
      let script = SQLScript(text as String, lite: lite)
      for statement in script.statements
      where statement.location <= selection.location && NSMaxRange(statement) >= selection.location {
        var first = statement.location
        while first < NSMaxRange(statement) && text.character(at: first) <= 32 { first += 1 }
        let last = NSMaxRange(statement)
        consider(NSRange(location: first, length: last - first),
          closing: last > first && text.character(at: last - 1) == 59 ? 1 : 0)
      }
    }
    return best
  }
}

final class SQLFolding: NSObject, NSLayoutManagerDelegate {
  private(set) var regions = [NSRange]()

  func layoutManager(
    _ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
    properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
    characterIndexes indexes: UnsafePointer<Int>, font: NSFont, forGlyphRange range: NSRange
  ) -> Int {
    guard range.length > 0, !regions.isEmpty else { return 0 }
    let first = indexes[0]
    let last = indexes[range.length - 1]
    guard regions.contains(where: { $0.location <= last && NSMaxRange($0) > first }) else {
      return 0
    }
    var adjusted = Array(UnsafeBufferPointer(start: props, count: range.length))
    var output = Array(UnsafeBufferPointer(start: glyphs, count: range.length))
    var symbol: UniChar = 0x2026
    var marker = CGGlyph()
    let hasMarker = CTFontGetGlyphsForCharacters(font as CTFont, &symbol, &marker, 1)
    for index in adjusted.indices {
      guard let region = regions.first(where: { NSLocationInRange(indexes[index], $0) }) else { continue }
      // Draw a real glyph for the first hidden line break. All offsets still
      // refer to the original UTF-16 text, including CRLF and non-BMP text.
      if hasMarker && indexes[index] == region.location {
        output[index] = marker
        adjusted[index] = []
      } else {
        adjusted[index] = .null
      }
    }
    layoutManager.setGlyphs(
      output, properties: adjusted, characterIndexes: indexes, font: font, forGlyphRange: range)
    return range.length
  }

  func layoutManager(
    _ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
    forControlCharacterAt index: Int
  ) -> NSLayoutManager.ControlCharacterAction {
    regions.contains { NSLocationInRange(index, $0) } ? .zeroAdvancement : action
  }

  func collapsed(on line: Int, in editor: Editor) -> NSRange? {
    regions.first { editor.lines.line(at: $0.location) == line }
  }

  func collapse(_ range: NSRange, in editor: Editor) {
    guard let layout = editor.layoutManager,
      layout.delegate == nil || layout.delegate === self
    else { return }
    layout.delegate = self
    regions.removeAll { NSIntersectionRange($0, range).length > 0 }
    regions.append(range)
    editor.setSelectedRange(NSRange(location: range.location, length: 0))
    invalidate([range], in: editor)
    editor.scrollRangeToVisible(editor.selectedRange())
  }

  func expand(_ region: NSRange? = nil, in editor: Editor) {
    guard !regions.isEmpty else { return }
    let removed = region.map { [$0] } ?? regions
    regions.removeAll { region == nil || region == $0 }
    if regions.isEmpty, editor.layoutManager?.delegate === self {
      editor.layoutManager?.delegate = nil
    }
    invalidate(removed, in: editor)
  }

  private func invalidate(_ regions: [NSRange], in editor: Editor) {
    guard let layout = editor.layoutManager else { return }
    let total = NSRange(location: 0, length: editor.sqlSource.length)
    for region in regions {
      let r = NSIntersectionRange(region, total)
      if r.length > 0 {
        layout.invalidateGlyphs(forCharacterRange: r, changeInLength: 0, actualCharacterRange: nil)
        layout.invalidateLayout(forCharacterRange: r, actualCharacterRange: nil)
      }
    }
    editor.needsDisplay = true
    editor.invalidateLineRuler()
  }
}

extension Editor {
  func toggleFold() {
    guard !hasMarkedText() else { return }
    let selection = selectedRange()
    let line = lines.line(at: selection.location)
    if let found = folding.collapsed(on: line, in: self) {
      folding.expand(found, in: self)
    } else if let hidden = SQLFold.range(sqlSource, selection: selection, lite: lines.lite) {
      folding.collapse(hidden, in: self)
    }
  }
}
