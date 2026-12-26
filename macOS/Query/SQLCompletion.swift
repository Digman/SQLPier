import Foundation

struct SQLBinding: Equatable {
  let database: String?
  let table: String
  let alias: String?
  // nil 才表示可查目录的表。即使推不出输出列，也不能把 CTE 或派生表当成同名实体表。
  var localColumns: [String]?
  var reference: String { alias ?? table }
  func matches(_ name: String) -> Bool {
    SQL.sameName(table, name) || SQL.sameName(alias, name)
  }
}

struct SQLSignature: Equatable {
  let name: String
  let parameters: String
  let current: Int
  var title: String { "\(name)(\(parameters))" }
  var emphasis: NSRange? {
    let items = parameters.components(separatedBy: ", ")
    guard !parameters.isEmpty else { return nil }
    let parameter = min(items.count - 1, current)
    let start = items.prefix(parameter).reduce(name.utf16.count + 1) { $0 + $1.utf16.count + 2 }
    return NSRange(location: start, length: items[parameter].utf16.count)
  }
}

struct SQLInsertion: Equatable {
  let value: String
  let caret: Int
  init(_ value: String, caret: Int? = nil) {
    self.value = value
    self.caret = caret ?? value.utf16.count
  }
}

/// Tokenize a bounded neighbourhood, including the FROM clause to the right
/// of the insertion point. Don't treat identifiers inside comments or literals
/// as sources. Execution still uses SQLScript on the unmodified document.
struct SQLCompletion {
  enum Place { case statement, expression, object, show, columnType }
  private struct Token {
    let text: String
    let upper: String
    let kind: SQLLex.Kind
    let range: NSRange
    let index: Int
    var identifier: Bool { kind == .name || kind == .identifier }
    var symbol: String { kind == .punctuation || kind == .name ? upper : "" }
  }

  let range: NSRange
  let prefix: String
  let path: [String]
  let place: Place
  let sources: [SQLBinding]
  let projections: [String]
  let signature: SQLSignature?
  let word: String
  private let preferred: [String]
  private let continuations: [String]
  private let commonTables: [SQLBinding]
  let join: SQLJoin?
  var qualified: Bool { !path.isEmpty }
  var hasLocalSource: Bool { sources.contains { $0.localColumns != nil } }

  private static let joins: Set<String> = [
    "AS", "WHERE", "JOIN", "NATURAL", "RIGHT", "LEFT", "CROSS", "FULL", "INNER", "OUTER",
    "GROUP", "ORDER", "HAVING", "UNION", "ON", "LIMIT", "OFFSET", "WINDOW", "FOR", "RETURNING",
    "USING", "USE", "IGNORE", "FORCE", "SET", "VALUES", "EXCEPT", "INTERSECT", "PARTITION",
    "STRAIGHT_JOIN", "INDEXED", "NOT", "FETCH", "INTO", "BY",
  ]
  private static let objects: Set<String> = [
    "FROM", "JOIN", "UPDATE", "INTO", "TABLE", "VIEW", "REFERENCES", "DESC", "DESCRIBE",
    "STRAIGHT_JOIN", "USE",
  ]

  init?(_ text: NSString, caret: Int, index: inout SQLTextIndex, vocabulary: SQLVocabulary) {
    guard caret >= 0, caret <= text.length, index.length == text.length,
      index.mode(in: text, at: caret) == .code
    else { return nil }
    let lower = max(0, caret - 16384)
    let upper = min(text.length, caret + 12288)
    var tokens = [Token]()
    var ended = false
    let initial = index.mode(in: text, at: lower)
    SQLLex.scan(
      text, in: NSRange(location: lower, length: upper - lower), from: initial,
      lite: vocabulary.dialect.lite
    ) { kind, r in
      guard !ended, kind != .comment else { return }
      if kind == .punctuation, text.character(at: r.location) == 59 {
        if NSMaxRange(r) <= caret { tokens.removeAll(keepingCapacity: true) } else { ended = true }
        return
      }
      var value = ""
      if kind != .string && r.length <= 512 {
        value = text.substring(with: r)
        if kind == .identifier, let first = value.first, value.count >= 2 {
          let quote = String(first)
          value = String(value.dropFirst().dropLast()).replacingOccurrences(
            of: quote + quote, with: quote, options: .literal)
        }
      }
      tokens.append(Token(text: value, upper: value.uppercased(), kind: kind, range: r, index: tokens.count))
    }
    let left = tokens.prefix { $0.range.location < caret }
    let part = left.last.flatMap { token -> Token? in
      guard NSMaxRange(token.range) >= caret, token.kind == .name || token.kind == .number else {
        return nil
      }
      return token
    }
    let offset = part?.range.location ?? caret
    guard caret - offset <= 512 else { return nil }
    range = part?.range ?? NSRange(location: caret, length: 0)
    prefix = text.substring(with: NSRange(location: offset, length: caret - offset))
    word = tokens.first { $0.identifier && $0.range.location <= caret && NSMaxRange($0.range) >= caret }?.text ?? ""
    let before = left.dropLast(part == nil ? 0 : 1)
    var start = before.count
    var parts = [String]()
    while start >= 2, tokens[start - 1].symbol == ".", tokens[start - 2].identifier,
      parts.count < 2
    {
      parts.insert(tokens[start - 2].text, at: 0)
      start -= 2
    }
    path = parts
    signature = Self.call(in: before, vocabulary: vocabulary)

    // 预先配对括号。每个查询只看本层语句，子查询的 FROM 不改变外层候选。
    var opens = [Int](), closing = [Int: Int](), scopes = [0]
    for i in tokens.indices {
      if tokens[i].symbol == "(" { opens.append(i) }
      if tokens[i].symbol == ")", let open = opens.popLast() { closing[open] = i }
    }
    for i in before.indices where tokens[i].symbol == "(" && (closing[i] ?? tokens.count) >= before.count {
      if i + 1 < tokens.count && ["SELECT", "WITH"].contains(tokens[i + 1].symbol) {
        scopes.append(i + 1)
      }
    }
    let active = scopes.last ?? 0
    let current = part?.range
    var bindings = [SQLBinding](), ctes = [SQLBinding](), outputs = [String]()
    var clause = [Token]()
    // 限制畸形输入的嵌套工作量。最内层的绑定优先于外部关联查询。
    for begin in scopes.suffix(12) {
      let end = begin == 0 ? tokens.count : (closing[begin - 1] ?? tokens.count)
      let level = Self.level(tokens, begin..<end, closing: closing)
      let tables = Self.ctes(level, tokens: tokens, closing: closing, caret: caret)
      ctes.insert(contentsOf: tables, at: 0)
      let arm = Self.unionArm(level, caret: caret)
      let local = Self.resolve(arm, tokens: tokens, closing: closing, ctes: ctes, current: current)
      if begin == active {
        outputs = Self.columns(arm, aliasesOnly: true)
        clause = arm.prefix { $0.range.location < offset }.map { $0 }
      }
      if !bindings.isEmpty {
        // 别名和 CTE 按局部名字解析；MySQL 实体表仅按原始字节遮蔽。
        let exact = Set(local.map { Data($0.reference.utf8) })
        let folded = Set(local.compactMap { source -> Data? in
          guard vocabulary.dialect.lite || source.alias != nil || source.localColumns != nil else { return nil }
          return Data(source.reference.lowercased().utf8)
        })
        bindings.removeAll { exact.contains(Data($0.reference.utf8)) || folded.contains(Data($0.reference.lowercased().utf8)) }
      }
      bindings.insert(contentsOf: local, at: 0)
    }
    sources = bindings
    commonTables = ctes
    projections = outputs
    let inside = before.indices.last { i in
      i >= active && tokens[i].symbol == "(" && (closing[i] ?? tokens.count) >= before.count
    }
    let position = parts.isEmpty ? clause : clause.filter { $0.index < start }
    let context = Self.position(position, inside: inside != nil)
    place = context.place
    preferred = context.words
    var next = [String]()
    let afterOn = clause.last?.symbol == "ON"
    if parts.isEmpty && inside == nil && !afterOn {
      for length in (1...3).reversed() where clause.count >= length {
        let key = clause.suffix(length).map(\.symbol).joined(separator: " ")
        if let tails = vocabulary.continuations[key] {
          next = tails
          break
        }
      }
    }
    continuations = next
    if parts.isEmpty, inside == nil, clause.last?.symbol == "ON",
      let boundary = clause.dropLast().last(where: { ["FROM", "JOIN", "ON", "WHERE", "SET", "VALUES"].contains($0.symbol) }),
      boundary.symbol == "JOIN" {
      let left = Self.resolve(clause[...], tokens: tokens, closing: closing, ctes: ctes, current: current)
      join = SQLJoin(sources: left)
    } else { join = nil }
  }

  /// 本层的括号只保留开、闭标记及原始偏移，供派生表和 CTE 解析输出列。
  private static func level(_ tokens: [Token], _ range: Range<Int>, closing: [Int: Int]) -> [Token] {
    var i = range.lowerBound
    var result = [Token]()
    while i < range.upperBound {
      result.append(tokens[i])
      if tokens[i].symbol == "(" {
        guard let end = closing[i], end < range.upperBound else { break }
        i = end
        result.append(tokens[i])
      }
      i += 1
    }
    return result
  }

  private static func unionArm(_ level: [Token], caret: Int) -> ArraySlice<Token> {
    var start = 0
    for i in level.indices where ["UNION", "INTERSECT", "EXCEPT"].contains(level[i].symbol) {
      if level[i].range.location >= caret { return level[start..<i] }
      start = i + 1
    }
    return level[start...]
  }

  private static func columns(_ level: ArraySlice<Token>, aliasesOnly: Bool = false) -> [String] {
    guard let select = level.firstIndex(where: { $0.symbol == "SELECT" }) else { return [] }
    let projection = level[(select + 1)...].prefix { !["FROM", "UNION", "INTERSECT", "EXCEPT", "WHERE", "ORDER", "LIMIT"].contains($0.symbol) }
    return projection.split(whereSeparator: { $0.symbol == "," }).compactMap { field in
      let part = field.drop(while: { ["DISTINCT", "ALL", "DISTINCTROW"].contains($0.symbol) })
      guard let last = part.last, last.identifier, !last.text.isEmpty else { return nil }
      let previous = part.dropLast().last
      if previous?.symbol == "AS" { return last.text }
      if let previous, (previous.identifier || previous.symbol == ")" || previous.kind == .number || previous.kind == .string),
        !["END", "NULL", "TRUE", "FALSE"].contains(last.symbol) { return last.text }
      guard !aliasesOnly, part.count == 1 || previous?.symbol == "." else { return nil }
      return last.text
    }
  }

  private static func output(_ open: Token, tokens: [Token], closing: [Int: Int], namesOnly: Bool = false) -> [String] {
    guard let end = closing[open.index] else { return [] }
    let inner = level(tokens, (open.index + 1)..<end, closing: closing)
    if namesOnly { return inner.filter(\.identifier).map(\.text) }
    return columns(inner[...])
  }

  private static func ctes(_ level: [Token], tokens: [Token], closing: [Int: Int], caret: Int) -> [SQLBinding] {
    guard level.first?.symbol == "WITH" else { return [] }
    var i = 1, result = [SQLBinding]()
    func take(_ word: String) -> Bool {
      guard i < level.count, level[i].symbol == word else { return false }
      i += 1
      return true
    }
    let recursive = take("RECURSIVE")
    repeat {
      guard i < level.count, level[i].identifier, level[i].range.location < caret else { break }
      let name = level[i].text
      i += 1
      var names: [String]?
      if take("(") {
        names = output(level[i - 1], tokens: tokens, closing: closing, namesOnly: true)
        guard take(")") else { break }
      }
      guard take("AS") else { break }
      _ = take("NOT")
      _ = take("MATERIALIZED")
      guard take("(") else { break }
      let open = level[i - 1]
      let complete = i < level.count && level[i].range.location < caret
      guard complete || recursive else { break }
      let columns = names ?? (complete ? output(open, tokens: tokens, closing: closing) : [])
      result.append(SQLBinding(database: nil, table: name, alias: nil, localColumns: columns))
      guard take(")") else { break }
    } while take(",")
    return result
  }

  private static func resolve(
    _ level: ArraySlice<Token>, tokens: [Token], closing: [Int: Int], ctes: [SQLBinding], current: NSRange?
  ) -> [SQLBinding] {
    var result = [SQLBinding](), tableList = false
    var i = level.startIndex
    let end = level.endIndex
    while i < end {
      let value = level[i].symbol
      i += 1
      if ["WHERE", "ORDER", "GROUP", "LIMIT", "ON", "VALUES", "SET", "HAVING"].contains(value) { tableList = false }
      if value == "FROM" { tableList = true }
      guard ["FROM", "JOIN", "STRAIGHT_JOIN", "UPDATE", "INTO", "REFERENCES"].contains(value)
        || (tableList && value == ","), i < end else { continue }
      let first = level[i]
      var database: String?, local: [String]?
      var table = first.text
      if first.symbol == "(", i + 1 < end, level[i + 1].symbol == ")" {
        local = output(first, tokens: tokens, closing: closing)
        i += 2
      } else {
        guard first.identifier, first.range != current, !table.isEmpty else { continue }
        i += 1
        if i + 1 < end, level[i].symbol == ".", level[i + 1].identifier {
          database = table
          table = level[i + 1].text
          i += 2
        } else {
          local = ctes.first { $0.table.caseInsensitiveCompare(table) == .orderedSame }?.localColumns
        }
        if i < end, level[i].symbol == "(" && value != "INTO" { continue }
      }
      if i < end, level[i].symbol == "AS" { i += 1 }
      var alias: String?
      if i < end, level[i].range != current, level[i].identifier, !joins.contains(level[i].symbol) {
        alias = level[i].text
        i += 1
      }
      if first.symbol == "(" {
        guard let alias else { continue }
        table = alias
      }
      result.append(SQLBinding(database: database, table: table, alias: alias, localColumns: local))
    }
    return result
  }

  func binding(for name: String) -> SQLBinding? {
    if let hit = sources.first(where: { $0.matches(name) }) { return hit }
    let matches = sources.filter {
      ($0.alias != nil || $0.localColumns != nil) && $0.reference.caseInsensitiveCompare(name) == .orderedSame
    }
    return matches.count == 1 ? matches[0] : nil
  }

  /// 只对当前子句的合法后续词提权，不过滤其他前缀匹配。短语只插入尚未输入的部分。
  private static func position(_ clause: [Token], inside: Bool)
    -> (place: Place, words: [String])
  {
    guard let last = clause.last else { return (.statement, ["SELECT", "INSERT INTO", "UPDATE", "DELETE FROM"]) }
    let word = last.symbol
    let head = clause.first?.symbol
    let prior = clause.dropLast().last?.symbol
    if inside {
      if head == "CREATE" && clause.contains(where: { $0.symbol == "TABLE" }) { return (.columnType, []) }
      return (.expression, [])
    }
    if head == "SHOW" {
      switch word {
      case "CREATE": return (.show, ["TABLE", "VIEW", "DATABASE", "PROCEDURE", "FUNCTION", "TRIGGER"])
      case "FULL": return (.show, ["TABLES", "COLUMNS", "PROCESSLIST"])
      case "GLOBAL", "SESSION": return (.show, ["STATUS", "VARIABLES"])
      case "COLUMNS", "INDEX", "KEYS": return (.show, ["FROM"])
      case "FROM", "TABLE", "VIEW", "IN": return (.object, [])
      default: return (.show, ["TABLES", "CREATE TABLE", "DATABASES", "COLUMNS", "PROCESSLIST", "VARIABLES", "STATUS"])
      }
    }
    if word == "UPDATE" && prior == "FOR" { return (.expression, ["NOWAIT", "SKIP LOCKED"]) }
    if word == "UPDATE" && prior == "KEY" { return (.expression, []) }
    if Self.objects.contains(word) && (word != "DESC" || clause.count == 1) { return (.object, []) }
    if head == "ALTER" || head == "CREATE" || head == "DROP" {
      switch word {
      case "ADD": return (.expression, ["COLUMN", "INDEX", "CONSTRAINT", "PRIMARY KEY", "UNIQUE INDEX"])
      case "MODIFY", "CHANGE": return (.expression, ["COLUMN"])
      case "ALTER", "CREATE", "DROP": return (.expression, ["TABLE", "VIEW", "INDEX", "DATABASE", "COLUMN"])
      case "PRIMARY", "FOREIGN": return (.expression, ["KEY"])
      default:
        if head == "ALTER" && (clause.count == 3 || clause.count == 5 && prior == ".") {
          return (.expression, ["ADD COLUMN", "MODIFY COLUMN", "CHANGE COLUMN", "DROP COLUMN", "ADD INDEX"])
        }
        return (.columnType, [])
      }
    }
    switch word {
    case "DELETE": return (.expression, ["FROM"])
    case "INSERT", "REPLACE", "IGNORE": return (.expression, ["INTO"])
    case "ORDER", "GROUP", "PARTITION": return (.expression, ["BY"])
    case "LEFT", "RIGHT", "INNER", "CROSS", "OUTER", "FULL": return (.expression, ["JOIN"])
    case "FOR": return (.expression, ["UPDATE", "SHARE"])
    case "UNION": return (.expression, ["ALL", "SELECT"])
    case "IS": return (.expression, ["NULL", "NOT NULL"])
    case "DUPLICATE" where prior == "ON": return (.expression, ["KEY UPDATE"])
    case "KEY" where prior == "DUPLICATE": return (.expression, ["UPDATE"])
    default: break
    }
    let markers: Set<String> = ["SELECT", "FROM", "JOIN", "STRAIGHT_JOIN", "WHERE", "ON", "HAVING",
      "ORDER", "GROUP", "LIMIT", "UPDATE", "SET", "INTO", "VALUES", "RETURNING"]
    guard let i = clause.lastIndex(where: { markers.contains($0.symbol) }) else { return (.expression, []) }
    let section = clause[i].symbol
    if word == "," && section == "FROM" { return (.object, []) }
    let wildcard = word == "*" && (prior == "SELECT" || prior == "." || prior == "," || prior == "DISTINCT" || prior == "ALL")
    guard i < clause.count - 1, last.kind != .punctuation || word == ")" || wildcard,
      !["AS", "BY", "AND", "OR", "NOT", "IN", "LIKE", "DISTINCT", "ALL", "BETWEEN", "WHEN", "THEN", "ELSE"].contains(word)
    else { return (.expression, []) }
    switch section {
    case "SELECT": return (.expression, ["FROM", "AS"])
    case "UPDATE": return (.expression, ["SET", "JOIN", "LEFT JOIN"])
    case "INTO": return (.expression, ["VALUES", "SELECT"])
    case "SET": return (.expression, ["WHERE", "ORDER BY", "LIMIT"])
    case "GROUP": return (.expression, ["HAVING", "ORDER BY", "LIMIT"])
    case "ORDER": return (.expression, ["ASC", "DESC", "LIMIT"])
    case "LIMIT": return (.expression, ["OFFSET"])
    case "FROM", "JOIN", "STRAIGHT_JOIN", "ON", "WHERE", "HAVING":
      var words = ["ORDER BY", "LIMIT"]
      if section != "HAVING" { words.append("GROUP BY") }
      if !["WHERE", "HAVING"].contains(section) {
        if section == "JOIN" || section == "STRAIGHT_JOIN" { words.insert(contentsOf: ["ON", "USING"], at: 0) }
        words += ["WHERE", "JOIN", "LEFT JOIN", "INNER JOIN", "RIGHT JOIN", "FULL JOIN", "CROSS JOIN"]
      }
      return (.expression, words)
    default: return (.expression, [])
    }
  }

  private static func call(in tokens: ArraySlice<Token>, vocabulary: SQLVocabulary) -> SQLSignature? {
    var depth = 0
    var argument = 0
    for i in tokens.indices.reversed() {
      switch tokens[i].symbol {
      case ")": depth += 1
      case "(":
        if depth > 0 { depth -= 1; continue }
        guard i > tokens.startIndex,
          let variants = vocabulary.functions[tokens[i - 1].symbol] else { return nil }
        let params =
          variants.first { !$0.isEmpty && $0.components(separatedBy: ", ").count > argument }
          ?? variants.last ?? ""
        return SQLSignature(name: tokens[i - 1].text, parameters: params, current: argument)
      case "," where depth == 0: argument += 1
      default: break
      }
    }
    return nil
  }

  /// Prefer exact matches within the appropriate role. Preserve object names
  /// byte-for-byte; canonically equivalent spellings can denote different tables.
  func choices(
    vocabulary: SQLVocabulary, options: EditorOptions, catalog: [SQLCandidate],
    snippets: [SQLSnippet] = [], limit: Int = 100
  ) -> [SQLCandidate] {
    let needle = prefix.uppercased()
    var choices = [(rank: Int, length: Int, item: SQLCandidate)]()
    var seen = Set<Data>()
    var scopedFields = Set<Data>()
    func add(_ item: SQLCandidate) {
      let name = item.lookup
      var score = 0
      if !name.hasPrefix(needle) {
        guard options.fuzzy && !needle.isEmpty else { return }
        var tail = name[...]
        for character in needle {
          guard let index = tail.firstIndex(of: character) else { return }
          tail = tail[tail.index(after: index)...]
        }
        score += 80
      }
      let group: String
      switch item.kind {
      case .column, .key: group = "column"
      case .view, .table: group = "relation"
      default: group = item.kind.rawValue
      }
      let identity = group + "\u{0}" + (item.qualifier ?? "") + "\u{0}" + item.name
      guard seen.insert(Data(identity.utf8)).inserted else { return }
      if name != needle { score += 5 }
      if options.context {
        switch (place, item.kind) {
        case (_, .condition): score -= 30
        case (_, .keyword) where preferred.contains(name): score -= 20
        case (_, .keyword) where continuations.contains(item.name): score -= 10
        case (.expression, .column), (.expression, .key):
          if item.sourceTable != nil { score -= 7 }
        case (.object, .table), (.object, .view), (.object, .database),
             (.columnType, .type), (.expression, .alias), (.statement, .keyword): break
        case (.expression, .function):
          score += ["COUNT", "GROUP_CONCAT", "CONCAT", "SUM", "AVG", "IFNULL"].contains(name) ? 2 : 4
        case (_, .snippet): score += name == needle ? 0 : 13
        case (_, .keyword): score += 10
        default: score += 20
        }
      }
      if item.kind == .keyword && name.contains(" ") { score += 2 }
      choices.append((score, name.count, item))
    }
    if !qualified {
      if place == .object {
        for table in commonTables { add(SQLCandidate(table.table, .table, detail: "CTE")) }
      }
      if options.context {
        for tail in continuations { add(SQLCandidate(tail, .keyword)) }
        if place == .expression {
          for source in sources {
            for name in source.localColumns ?? [] {
              add(field(SQLCandidate(name, .column), from: source, options: options))
            }
          }
        }
      }
      for item in vocabulary.matching(needle, fuzzy: options.fuzzy) { add(item) }
      for template in snippets { add(template.candidate) }
      if options.alias {
        for source in sources {
          if let alias = source.alias { add(SQLCandidate(alias, .alias, detail: source.table)) }
        }
        for alias in projections { add(SQLCandidate(alias, .alias)) }
      }
    } else if path.count == 1, let source = binding(for: path[0]), let columns = source.localColumns {
      if options.alias || source.alias == nil {
        for name in columns { add(SQLCandidate(name, .column, detail: source.reference)) }
      }
      return sorted(choices, limit: limit)
    }
    for item in catalog {
      if item.qualifier != nil { scopedFields.insert(Data(item.name.utf8)) }
      if item.qualifier == nil && (item.kind == .column || item.kind == .key)
        && scopedFields.contains(Data(item.name.utf8)) { continue }
      add(item)
    }
    return sorted(choices, limit: limit)
  }

  func field(_ candidate: SQLCandidate, from source: SQLBinding, options: EditorOptions) -> SQLCandidate {
    var item = candidate
    item.sourceTable = source.table
    if !qualified, sources.count > 1, options.alias || source.alias == nil {
      item.qualifier = source.reference
    }
    return item
  }

  private func sorted(_ choices: [(rank: Int, length: Int, item: SQLCandidate)], limit: Int) -> [SQLCandidate] {
    let sorted = choices.sorted { a, b in
      if a.rank != b.rank { return a.rank < b.rank }
      if a.length != b.length { return a.length < b.length }
      if a.item.lookup != b.item.lookup { return a.item.lookup < b.item.lookup }
      if a.item.kind != b.item.kind { return a.item.kind.rawValue < b.item.kind.rawValue }
      return a.item.displayName.utf8.lexicographicallyPrecedes(b.item.displayName.utf8)
    }
    return sorted.prefix(limit).map { $0.item }
  }

  func insertion(
    _ candidate: SQLCandidate, vocabulary: SQLVocabulary, options: EditorOptions,
    followsOpenParen: Bool = false
  ) -> SQLInsertion {
    func styled(_ input: String, style: String) -> String {
      if style == "lower" || (style == "typed" && prefix.first?.isLowercase == true) {
        return input.lowercased()
      }
      return input
    }
    switch candidate.kind {
    case .function:
      let name = styled(candidate.name, style: options.functionCase)
      if options.parentheses && !followsOpenParen {
        return SQLInsertion(name + "()", caret: name.utf16.count + (candidate.detail == "()" ? 2 : 1))
      }
      return SQLInsertion(name)
    case .keyword, .type: return SQLInsertion(styled(candidate.name, style: options.keywordCase))
    case .snippet: return SQLSnippet.expand(candidate.expansion ?? "", selection: "")
    case .condition: return SQLInsertion(candidate.name)
    default:
      func identifier(_ name: String) -> String {
        let quoted = name.first?.isNumber == true || vocabulary.keywords.contains(name.uppercased())
          || !name.utf16.allSatisfy(SQLLex.isName)
        return quoted ? SQL.ident(name) : name
      }
      let owner = candidate.qualifier.map { identifier($0) + "." } ?? ""
      return SQLInsertion(owner + identifier(candidate.name))
    }
  }
}
