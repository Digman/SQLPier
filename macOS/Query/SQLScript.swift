import Foundation
import SQLite3

/// Editor positions, including statements containing non-BMP characters, use
/// the same UTF-16 offsets as NSTextView. The service still checks the final SQL.
struct SQLScript {
  enum Scope { case automatic, current, selection, all }
  enum Kind { case quoted, comment, line, directive, delimiter, invalid }
  struct Span {
    let range: NSRange
    let kind: Kind
  }
  let text: NSString
  private(set) var statements = [NSRange]()
  private(set) var spans = [Span]()
  private(set) var hasExecutableComment = false

  // The file runner carries a client delimiter across buffers and consumes only
  // terminated statements. The editor may still execute the last incomplete line.
  private(set) var completeThrough = 0
  private(set) var activeDelimiter = ";"
  private let lite: Bool
  private var escapedQuote = false

  init(_ sql: String, lite: Bool, initialDelimiter: String = ";", backslashEscapes: Bool = true) {
    self.lite = lite
    text = sql as NSString
    let units = Array(sql.utf16)
    let count = units.count
    var delimiter = Array((lite || initialDelimiter.isEmpty ? ";" : initialDelimiter).utf16)
    var i = 0
    var start = 0
    var code = false
    func at(_ index: Int) -> UInt16 { index < count ? units[index] : 0 }
    func endLine(_ offset: Int) -> Int {
      var end = offset
      while end < count, units[end] != 10, units[end] != 13 { end += 1 }
      return end
    }
    func lineStart(_ offset: Int) -> Bool {
      var j = offset
      while j > 0, units[j - 1] == 32 || units[j - 1] == 9 { j -= 1 }
      return j == 0 || units[j - 1] == 10 || units[j - 1] == 13 || units[j - 1] == 0xFEFF
    }
    func matches(_ value: [UInt16]) -> Bool {
      guard i + value.count <= count else { return false }
      return value.indices.allSatisfy { units[i + $0] == value[$0] }
    }
    while i < count {
      let c = units[i]
      let next = at(i + 1)
      let begin = i
      if c <= 32 || (i == 0 && c == 0xFEFF) {
        i += 1
        continue
      }
      if !lite, !code, c == 68 || c == 100, i + 9 <= count, at(i + 9) <= 32,
        lineStart(i),
        String(decoding: units[i..<(i + 9)], as: UTF16.self).uppercased() == "DELIMITER"
      {
        i = endLine(i + 9)
        let line = NSRange(location: begin, length: i - begin)
        let token = String(decoding: units[(begin + 9)..<i], as: UTF16.self)
          .trimmingCharacters(in: .whitespaces)
        let valid =
          !token.isEmpty && token.utf8.count <= 255
          && token.utf8.allSatisfy { (33...126).contains($0) && ![34, 39, 92, 96].contains($0) }
        spans.append(Span(range: line, kind: valid ? .directive : .invalid))
        if valid { delimiter = Array(token.utf16) }
        start = i
        continue
      }
      if c == delimiter[0] && (delimiter.count == 1 || matches(delimiter)) {
        i += delimiter.count
        let range = NSRange(location: start, length: i - start)
        if lite, code, sqlite3_complete(text.substring(with: range)) == 0 { continue }
        if code { statements.append(range) }
        if delimiter != [59] {
          spans.append(Span(range: NSRange(location: begin, length: i - begin), kind: .delimiter))
        }
        code = false
        start = i
        continue
      }
      let kind: Kind
      if [39, 34, 96].contains(c) || (lite && c == 91) {
        let close: UInt16 = c == 91 ? 93 : c
        code = true
        kind = .quoted
        i += 1
        while i < count {
          let v = units[i]
          i += 1
          if v == close {
            if c != 91 && at(i) == close { i += 1 } else { break }
          } else if backslashEscapes && !lite && c != 96 && v == 92 && i < count {
            if units[i] == close { escapedQuote = true }
            i += 1
          }
        }
      } else if (!lite && c == 35) || (c == 45 && next == 45 && (lite || at(i + 2) <= 32)) {
        kind = .line
        i = endLine(i + 1)
      } else if c == 47 && next == 42 {
        kind = .comment
        let marker = at(i + 2)
        if !lite, marker == 33 || ((marker == 77 || marker == 109) && at(i + 3) == 33) {
          hasExecutableComment = true
          code = true
        }
        i += 2
        while i < count && !(units[i] == 42 && at(i + 1) == 47) { i += 1 }
        i = min(count, i + 2)
      } else {
        code = true
        i += 1
        continue
      }
      spans.append(Span(range: NSRange(location: begin, length: i - begin), kind: kind))
    }
    completeThrough = start
    activeDelimiter = String(decoding: delimiter, as: UTF16.self)
    if code { statements.append(NSRange(location: start, length: count - start)) }
  }

  func range(_ selection: NSRange, scope: Scope) -> NSRange? {
    guard selection.location >= 0, selection.location <= text.length,
      selection.length >= 0, selection.length <= text.length - selection.location
    else { return nil }
    switch scope {
    case .selection: return selection.length > 0 ? selection : nil
    case .all: return NSRange(location: 0, length: text.length)
    case .automatic where selection.length > 0: return selection
    default:
      let caret = selection.location
      let line = text.lineRange(for: NSRange(location: caret, length: 0))
      for span in spans
      where span.range.location <= NSMaxRange(line) && NSMaxRange(span.range) >= line.location {
        switch span.kind {
        case .directive, .invalid:
          if NSIntersectionRange(span.range, line).length > 0 { return nil }
        case .line, .comment:
          if caret >= span.range.location {
            let end = NSMaxRange(span.range)
            if caret < end || span.kind == .line { return nil }
            // A closed block may touch the next token. Its trailing padding
            // alone must never select a statement on a later line.
            let tail = NSRange(location: end, length: NSMaxRange(line) - end)
            if text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: [], range: tail)
              .location == NSNotFound
            {
              return nil
            }
          }
          // Indentation on a standalone comment belongs to the comment, not
          // to the statement that happens to follow it.
          if caret < span.range.location && span.range.location < NSMaxRange(line),
            text.substring(with: NSRange(location: caret, length: span.range.location - caret))
              .trimmingCharacters(in: .whitespaces).isEmpty
          {
            return nil
          }
        default: break
        }
      }
      if let previous = statements.last(where: { NSMaxRange($0) <= caret }),
        NSMaxRange(previous) >= line.location,
        text.substring(
          with: NSRange(location: NSMaxRange(previous), length: caret - NSMaxRange(previous))
        )
        .trimmingCharacters(in: .whitespaces).isEmpty,
        caret == text.length || [9, 10, 13, 32].contains(text.character(at: caret))
      {
        return previous
      }
      if let current = statements.first(where: { NSMaxRange($0) > caret }) {
        return current.location <= caret ? current : nil
      }
      guard let last = statements.last else { return nil }
      let tail = text.substring(
        with: NSRange(location: NSMaxRange(last), length: caret - NSMaxRange(last)))
      return tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? last : nil
    }
  }

  /// 会话可在任意语句中切换 NO_BACKSLASH_ESCAPES。只在出现被转义的引号时
  /// 比较两种词法规则；需要自动切分时，不能猜测应用层分隔符的位置。
  func alternateBoundaries(initialDelimiter: String = ";") -> SQLScript? {
    guard escapedQuote else { return nil }
    return SQLScript(text as String, lite: false, initialDelimiter: initialDelimiter, backslashEscapes: false)
  }

  /// Strip only recognized client commands. SQL literals, comments and stored
  /// program bodies remain byte-for-byte intact inside the execution preview.
  func executable(_ selection: NSRange, all: Bool = false) throws -> String {
    if !all && selection.length == 0
      && spans.contains(where: {
        $0.kind == .invalid && $0.range.location <= selection.location
      })
    {
      throw PierError(L("script.delimiter"))
    }
    guard let range = range(selection, scope: all ? .all : .automatic) else { return "" }
    if lite {
      // 选区可能只覆盖一个字符串或注释的一部分，必须以实际发送的文本计数。
      let count = all ? statements.count : selection.length == 0 ? 1
        : SQLScript(text.substring(with: range), lite: true).statements.count
      guard count <= 128 else { throw PierError(L("script.sqliteLimit")) }
    } else if !all, selection.length == 0, let alternate = alternateBoundaries(),
      alternate.range(selection, scope: .automatic) != range {
      throw PierError(L("script.ambiguous"))
    }
    let end = NSMaxRange(range)
    var offset = range.location
    var result = ""
    for span in spans
    where span.kind == .directive || span.kind == .delimiter || span.kind == .invalid {
      if span.kind == .invalid && span.range.location < end {
        throw PierError(L("script.delimiter"))
      }
      guard NSIntersectionRange(span.range, range).length > 0 else { continue }
      guard span.kind != .invalid, span.range.location >= offset, NSMaxRange(span.range) <= end
      else { throw PierError(L("script.delimiter")) }
      result += text.substring(
        with: NSRange(location: offset, length: span.range.location - offset))
      if span.kind == .delimiter { result += ";" }
      offset = NSMaxRange(span.range)
    }
    result += text.substring(with: NSRange(location: offset, length: end - offset))
    if result.first == "\u{feff}" { result.removeFirst() }
    return result
  }

  /// Keep client directives in history. A statement taken from the middle of
  /// a stored program script needs the delimiter in effect at its start.
  func historySource(_ selection: NSRange, all: Bool) -> String? {
    guard spans.contains(where: { $0.kind == .directive }),
      let range = range(selection, scope: all ? .all : .automatic)
    else { return nil }
    let source = text.substring(with: range)
    guard
      let prior = spans.last(where: {
        $0.kind == .directive && NSMaxRange($0.range) <= range.location
      })
    else { return source }
    let directive = text.substring(with: prior.range)
    let token = String(directive.dropFirst(9)).trimmingCharacters(in: .whitespaces)
    guard token != ";" else { return source }
    let reset =
      source.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(token)
      ? "\nDELIMITER ;" : ""
    return directive + "\n" + source + reset
  }

  /// 分隔符替换、选区或文本变化后只分析实际发送的字节。Swift 等值字符串可能编码不同。
  func execution(_ sql: String) -> SQLScript {
    (text as String).utf8.elementsEqual(sql.utf8) ? self : SQLScript(sql, lite: lite)
  }

  /// 这里只判断是否必须收到切库回执。不能把文本里的标识符当作服务器确认的库名。
  var selectsDatabase: Bool {
    guard !lite, !hasExecutableComment, statements.count == 1 else { return false }
    let sql = withoutLeadingComments()
    return sql.prefix(3).uppercased() == "USE"
      && sql.dropFirst(3).first.map { $0.isWhitespace || $0 == "/" || $0 == "`" || $0 == "#" } == true
  }

  enum TransactionEnd { case commit, rollback }

  /// The first explicit boundary settles writes made before the batch.
  /// AND CHAIN and COMMIT; BEGIN can leave a new transaction active.
  var transactionEnd: TransactionEnd? {
    guard !hasExecutableComment else { return nil }
    var rest = spans[...]
    for range in statements {
      rest = rest.drop { $0.range.location < range.location }
      let comments = rest.prefix { $0.range.location < NSMaxRange(range) }
      guard comments.allSatisfy({ $0.kind == .line || $0.kind == .comment }) else { continue }
      var start = range.location, sql = ""
      for span in comments {
        sql += text.substring(with: NSRange(location: start, length: span.range.location - start)) + " "
        start = NSMaxRange(span.range)
      }
      sql += text.substring(with: NSRange(location: start, length: NSMaxRange(range) - start))
      if let end = boundary(sql) { return end }
    }
    return nil
  }

  private func boundary(_ sql: String) -> TransactionEnd? {
    let words = sql.split(maxSplits: 1) { $0.isWhitespace || $0 == ";" || $0 == "\u{feff}" }
    guard let verb = words.first?.uppercased(),
      verb == "COMMIT" || verb == "ROLLBACK" || (lite && verb == "END") else { return nil }
    var args = (words.dropFirst().first?.uppercased() ?? "").split { $0.isWhitespace || $0 == ";" }[...]
    if lite {
      guard args.isEmpty || args.elementsEqual(["TRANSACTION"]) else { return nil }
    } else {
      if args.first == "WORK" { args.removeFirst() }
      if args.first == "AND" {
        args.removeFirst()
        if args.first == "NO" { args.removeFirst() }
        guard args.popFirst() == "CHAIN" else { return nil }
      }
      guard args.isEmpty || args.elementsEqual(["RELEASE"]) || args.elementsEqual(["NO", "RELEASE"]) else { return nil }
    }
    return verb == "ROLLBACK" ? .rollback : .commit
  }

  private func withoutLeadingComments() -> String {
    var start = 0
    for span in spans {
      guard span.kind == .line || span.kind == .comment,
        text.substring(with: NSRange(location: start, length: span.range.location - start))
          .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { break }
      start = NSMaxRange(span.range)
    }
    return text.substring(from: start).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func plan(_ sql: String, dialect: SQLDialect, source: SQLScript? = nil) throws -> String {
    let parsed: SQLScript
    if let source, source.lite == dialect.lite { parsed = source.execution(sql) }
    else { parsed = SQLScript(sql, lite: dialect.lite) }
    guard !parsed.hasExecutableComment else {
      throw PierError(L("error.policy.executable_comment"), policy: true)
    }
    let trimmed = parsed.withoutLeadingComments()
    let first = trimmed.prefix { $0.isLetter || $0.isNumber || $0 == "_" }.uppercased()
    guard first == "SELECT" || first == "WITH",
      parsed.statements.count == 1
    else {
      throw PierError(L("script.oneQuery"))
    }
    // 仅检查起始关键字时跳过注释，代理路由与优化器提示仍需随原文发送。
    return dialect.explainCommand + " " + sql
  }
}

extension SQLScript {
  private static let whitespace = try! NSRegularExpression(pattern: #"[ \t\r\n]+"#)
  private static let keywords = try! NSRegularExpression(
    pattern:
      #"(?i)(?<![\w$.@:])(?:select|from|where|join|left|right|inner|outer|on|and|or|not|as|like|in|is|null|distinct|case|when|then|else|end|by|group|order|limit|having|desc|asc|values|update|insert|into|delete|create|alter|drop|table|show|index|explain|with|recursive|primary|key|default|union|all|set|trigger|procedure|return|declare|call|exists|between|using|cross|natural|over|partition)(?![\w$])"#
  )
  private static let breaks: Set<String> = [
    "FROM", "WHERE", "LIMIT", "HAVING", "GROUP", "ORDER", "UNION", "VALUES", "SET",
  ]

  func formatted(_ range: NSRange, normalize: Bool = false) -> String {
    var out = ""
    let source = text as String
    var offset = range.location
    func code(to end: Int) {
      guard end > offset else { return }
      let r = NSRange(location: offset, length: end - offset)
      if normalize {
        let part = text.substring(with: r)
        let flat = Self.whitespace.stringByReplacingMatches(
          in: part, range: NSRange(location: 0, length: r.length), withTemplate: " ")
        if (out.isEmpty || out.last == "\n") && flat.hasPrefix(" ") {
          out += flat.dropFirst()
        } else {
          out += flat
        }
        return
      }
      var cursor = r.location
      Self.keywords.enumerateMatches(in: source, options: .withTransparentBounds, range: r) {
        hit, _, _ in
        guard let word = hit?.range else { return }
        let replacement = text.substring(with: word).uppercased()
        var previous = word.location
        if Self.breaks.contains(replacement) {
          while previous > cursor, [9, 32].contains(text.character(at: previous - 1)) {
            previous -= 1
          }
          if previous == range.location
            || (previous > 0 && [10, 13].contains(text.character(at: previous - 1)))
          {
            previous = word.location
          }
        }
        out += text.substring(with: NSRange(location: cursor, length: previous - cursor))
        if previous < word.location { out += "\n" }
        out += replacement
        cursor = NSMaxRange(word)
      }
      out += text.substring(with: NSRange(location: cursor, length: end - cursor))
    }
    for span in spans {
      let part = NSIntersectionRange(span.range, range)
      guard part.length > 0 else { continue }
      code(to: part.location)
      if normalize && (span.kind == .directive || span.kind == .invalid), !out.isEmpty,
        out.last != "\n"
      {
        if out.last == " " { out.removeLast() }
        if !out.isEmpty && out.last != "\n" { out += "\n" }
      }
      out += text.substring(with: part)
      if normalize && (span.kind == .line || span.kind == .directive || span.kind == .invalid) {
        out += "\n"
      }
      offset = NSMaxRange(part)
    }
    code(to: NSMaxRange(range))
    return normalize ? out.trimmingCharacters(in: .whitespacesAndNewlines) : out
  }
}
