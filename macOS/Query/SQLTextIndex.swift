import Foundation

/// Offsets are UTF-16 indices into the backing text storage. Highlighting,
/// folding and completion share quote and comment rules but never rewrite SQL.
enum SQLLex {
  enum Mode: Equatable {
    case code, string(UInt16), block, line
  }
  enum Kind {
    case name, identifier, number, string, comment, punctuation
  }

  static func isName(_ c: UInt16) -> Bool {
    (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c)
      || c == 95 || c == 36 || (c >= 128 && c != 0x2028 && c != 0x2029 && c != 0xFEFF)
  }

  static func isBreak(_ c: UInt16) -> Bool {
    c == 10 || c == 13 || c == 0x2028 || c == 0x2029
  }

  /// A continuation may start in the middle of a multiline string or comment.
  /// With no visitor, skip the cost of classifying words and punctuation.
  @discardableResult
  static func scan(
    _ text: NSString, in range: NSRange, from initial: Mode = .code, lite: Bool,
    backslashEscapes: Bool = true, lineCommentsToLF: Bool = false,
    visit: ((Kind, NSRange) -> Void)? = nil
  ) -> Mode {
    var mode = initial
    var i = range.location
    let end = NSMaxRange(range)
    while i < end {
      let start = i
      if mode == .code {
        let c = text.character(at: i)
        i += 1
        if c <= 32 || isBreak(c) || c == 0xFEFF { continue }
        let next = i < end ? text.character(at: i) : 0
        if c == 39 || c == 34 || c == 96 || (lite && c == 91) {
          mode = .string(c == 91 ? 93 : c)
        } else if c == 47 && next == 42 {
          mode = .block
          i += 1
        } else if (!lite && c == 35)
          || (c == 45 && next == 45 && (lite || i + 1 >= end || text.character(at: i + 1) <= 32))
        {
          mode = .line
        } else if let visit {
          if isName(c) {
            while i < end, isName(text.character(at: i)) { i += 1 }
            visit((48...57).contains(c) ? .number : .name, NSRange(location: start, length: i - start))
          } else {
            visit(.punctuation, NSRange(location: start, length: 1))
          }
        }
      }
      switch mode {
      case .code: break
      case .string(let close):
        while i < end {
          let c = text.character(at: i)
          i += 1
          if c == close {
            if close != 93, i < end, text.character(at: i) == close {
              i += 1
            } else {
              mode = .code
              break
            }
          } else if backslashEscapes, !lite, close != 96, c == 92, i < end {
            i += 1
          }
        }
        let identifier = close == 96 || (lite && (close == 34 || close == 93))
        visit?(identifier ? .identifier : .string, NSRange(location: start, length: i - start))
      case .block:
        while i < end {
          let c = text.character(at: i)
          i += 1
          if c == 42, i < end, text.character(at: i) == 47 {
            i += 1
            mode = .code
            break
          }
        }
        visit?(.comment, NSRange(location: start, length: i - start))
      case .line:
        // A visual line break need not terminate a database comment. Exports
        // must hide everything through LF, including bare CR and Unicode breaks.
        while i < end {
          let c = text.character(at: i)
          if lineCommentsToLF ? c == 10 : isBreak(c) { break }
          i += 1
        }
        visit?(.comment, NSRange(location: start, length: i - start))
        if i < end { mode = .code }
      }
    }
    return mode
  }
}

struct SQLTextIndex {
  private(set) var starts = [0]
  private(set) var length = 0
  private var modes: [SQLLex.Mode] = [.code]
  private var unescapedModes: [SQLLex.Mode] = [.code]
  private var longLine: [(offset: Int, mode: SQLLex.Mode, word: Int)] = []
  private var cachedRow = -1
  private(set) var lite = false

  func line(at offset: Int) -> Int {
    var lo = 0
    var hi = starts.count
    while lo + 1 < hi {
      let middle = (lo + hi) / 2
      if starts[middle] <= offset { lo = middle } else { hi = middle }
    }
    return lo
  }

  /// 只读预览不显示行号，按滚动位置累计词法检查点，无需在首屏扫描全文换行。
  mutating func reset(_ text: NSString, lite: Bool, indexLines: Bool = true) {
    self.lite = lite
    length = text.length
    modes = [.code]
    unescapedModes = [.code]
    longLine.removeAll()
    cachedRow = -1
    starts.removeAll(keepingCapacity: true)
    starts.append(0)
    if indexLines { Self.appendLines(text, from: 0, until: length, into: &starts) }
  }

  /// NSTextStorage reports the edited range in the *new* text. Include one
  /// neighbour on each side so splitting or joining a CRLF stays unambiguous.
  /// Returns the changed whole lines when the old lexical suffix is reusable.
  /// A nil range asks the highlighter to rebuild its viewport, never the file.
  @discardableResult
  mutating func update(_ text: NSString, edited: NSRange, delta: Int) -> NSRange? {
    guard length + delta == text.length, edited.location <= text.length,
      NSMaxRange(edited) <= text.length, edited.length >= delta
    else {
      reset(text, lite: lite)
      return nil
    }
    let row = line(at: edited.location)
    let oldEnd = NSMaxRange(edited) - delta
    if cachedRow == row {
      // A change immediately after a slash or dash can affect the token just before it.
      while let last = longLine.last, last.offset + 2 >= edited.location { longLine.removeLast() }
    } else if cachedRow > row {
      longLine.removeAll(keepingCapacity: true)
      cachedRow = -1
    }
    // Ordinary typing neither inserts nor removes a newline. In particular, do
    // not ask NSString for the range of an entire unwrapped SQL dump each time.
    if edited.length <= 256, line(at: oldEnd) == row,
      edited.location == 0 || text.character(at: edited.location - 1) != 13,
      !(edited.location..<NSMaxRange(edited)).contains(where: { Self.isLineEnd(text.character(at: $0)) })
    {
      if delta != 0 {
        for i in (row + 1)..<starts.count { starts[i] += delta }
      }
      return repair(text, from: row, oldSuffix: row + 1, newSuffix: row + 1)
    }
    let first = line(at: max(0, edited.location - 1))
    let after = line(at: NSMaxRange(edited) - delta) + 2
    let end = after < starts.count ? starts[after] + delta : text.length
    var found = [Int]()
    Self.appendLines(text, from: starts[first], until: end, into: &found)
    let stop = min(starts.count, after)
    if stop < starts.count {
      if found.last == end { found.removeLast() }
      if delta != 0 {
        for i in stop..<starts.count { starts[i] += delta }
      }
    }
    starts.replaceSubrange((first + 1)..<stop, with: found)
    return repair(text, from: first, oldSuffix: stop, newSuffix: first + 1 + found.count)
  }

  private mutating func repair(_ text: NSString, from row: Int, oldSuffix: Int, newSuffix: Int) -> NSRange? {
    length = text.length
    // The suffix is unchanged but may have moved. Rejoin only at a line
    // boundary whose input mode matches under the same escape convention.
    let offsets = starts, sqlite = lite
    let budget = 4096
    func reconcile(_ cache: inout [SQLLex.Mode], escapes: Bool) -> Int? {
      let first = row + 1
      guard cache.count > first else { return nil }
      if oldSuffix < cache.count {
        var state = cache[row]
        var changed = [SQLLex.Mode]()
        for next in first..<offsets.count {
          guard offsets[next] - offsets[row] <= budget else { break }
          let range = NSRange(location: offsets[next - 1], length: offsets[next] - offsets[next - 1])
          state = SQLLex.scan(text, in: range, from: state, lite: sqlite, backslashEscapes: escapes)
          if next >= newSuffix {
            let old = oldSuffix + (next - newSuffix)
            guard old < cache.count else { break }
            if state == cache[old] {
              if old != first || !changed.isEmpty { cache.replaceSubrange(first..<old, with: changed) }
              return offsets[next]
            }
          }
          changed.append(state)
        }
      }
      cache.removeSubrange(first...)
      return nil
    }
    let end = reconcile(&modes, escapes: true)
    if !lite { _ = reconcile(&unescapedModes, escapes: false) }
    // At EOF there is no suffix to reconcile. A large paste must still
    // respect the same limit and let the editor color just its viewport.
    guard let limit = newSuffix == starts.count ? length : end, limit - starts[row] <= budget else { return nil }
    // Foundation splits lines at NEL, which can be part of a SQL token.
    // A matching mode alone cannot prove that coloring can stop or start there.
    if starts[row] > 0 && text.character(at: starts[row] - 1) == 0x85
      || limit < length && limit > 0 && text.character(at: limit - 1) == 0x85 { return nil }
    return NSRange(location: starts[row], length: limit - starts[row])
  }

  private static func isLineEnd(_ c: UInt16) -> Bool { c == 0x85 || SQLLex.isBreak(c) }

  private static func appendLines(
    _ text: NSString, from start: Int, until end: Int, into offsets: inout [Int]
  ) {
    var i = start
    while i < end {
      i = NSMaxRange(text.lineRange(for: NSRange(location: i, length: 0)))
      if i < text.length || isLineEnd(text.character(at: i - 1)) { offsets.append(i) }
    }
  }

  private static func lineMode(
    in text: NSString, row: Int, starts: [Int], modes: inout [SQLLex.Mode],
    lite: Bool, backslashEscapes: Bool
  ) -> SQLLex.Mode {
    while modes.count <= row {
      let i = modes.count
      let range = NSRange(location: starts[i - 1], length: starts[i] - starts[i - 1])
      let result = SQLLex.scan(
        text, in: range, from: modes[i - 1], lite: lite, backslashEscapes: backslashEscapes)
      modes.append(result)
    }
    return modes[row]
  }

  /// 会话可切换 NO_BACKSLASH_ESCAPES。只在回车续缩进时按另一种规则核对光标位置。
  mutating func canIndent(in text: NSString, at offset: Int) -> Bool {
    guard mode(in: text, at: offset) == .code else { return false }
    if lite { return true }
    let row = line(at: offset)
    let initial = Self.lineMode(
      in: text, row: row, starts: starts, modes: &unescapedModes, lite: false, backslashEscapes: false)
    let range = NSRange(location: starts[row], length: offset - starts[row])
    return SQLLex.scan(text, in: range, from: initial, lite: false, backslashEscapes: false) == .code
  }

  /// Only compute lexical states as far as the viewport or the caret.
  mutating func mode(in text: NSString, at offset: Int) -> SQLLex.Mode {
    let row = line(at: offset)
    var start = starts[row]
    var mode = Self.lineMode(
      in: text, row: row, starts: starts, modes: &modes, lite: lite, backslashEscapes: true)
    if offset - start > 4096 {
      if cachedRow != row {
        longLine.removeAll(keepingCapacity: true)
        cachedRow = row
      }
      if let anchor = longLine.last(where: { $0.offset <= offset }) {
        start = anchor.offset
        mode = anchor.mode
      }
      while offset - start > 4096 {
        var end = start + 4096
        // Avoid splitting an escape, doubled quote, --, /* or */ token.
        while end < offset, Self.mayContinue(text.character(at: end - 1)) { end += 1 }
        guard end < offset else { break }
        mode = SQLLex.scan(text, in: NSRange(location: start, length: end - start), from: mode, lite: lite)
        start = end
        if (longLine.last?.offset ?? 0) < end {
          let word = mode == .code && SQLLex.isName(text.character(at: end)) ? wordStart(in: text, at: end) : end
          longLine.append((end, mode, word))
        }
      }
    }
    return SQLLex.scan(text, in: NSRange(location: start, length: offset - start), from: mode, lite: lite)
  }

  // Preserve the first character of a token across long-line checkpoints.
  // A number may contain non-digits and cannot be classified from its tail.
  func wordStart(in text: NSString, at offset: Int) -> Int {
    let anchor = cachedRow == line(at: offset) ? longLine.last(where: { $0.offset <= offset }) : nil
    let lower = anchor?.offset ?? 0
    var start = offset
    while start > lower && SQLLex.isName(text.character(at: start - 1)) { start -= 1 }
    return start == lower ? anchor?.word ?? 0 : start
  }

  /// 从相邻引号、转义、注释边界之前开始，确保扫描起点不会拆开 SQL 词元。
  static func safeStart(in text: NSString, before offset: Int) -> Int {
    var start = offset
    while start > 0 && mayContinue(text.character(at: start - 1)) { start -= 1 }
    return start
  }

  private static func mayContinue(_ c: UInt16) -> Bool {
    switch c {
    case 34, 39, 42, 45, 47, 92, 96: return true
    default: return false
    }
  }
}
