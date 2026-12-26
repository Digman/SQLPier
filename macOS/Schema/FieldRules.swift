import Foundation

/// 网格和独立表单共用。只拆分可安全重组的参数，ENUM 等原始定义不做大小写转换。
struct FieldSpec {
  let base: String
  let length: String
  static let temporal = ["DATETIME", "TIMESTAMP", "TIME"]
  static let integers = ["INTEGER", "BIGINT", "SMALLINT", "INT", "MEDIUMINT", "TINYINT"]
  static let lengths = ["VARCHAR", "CHAR", "VARBINARY", "BINARY", "DECIMAL", "BIT"] + temporal
  static let choices = ColumnDraft.types.reduce(into: [String]()) { result, type in
    let base = FieldSpec(type).base
    if !result.contains(base) { result.append(base) }
  }

  init(_ type: String) {
    let text = type.trimmingCharacters(in: .whitespacesAndNewlines)
    if let open = text.firstIndex(of: "("), text.last == ")" {
      let name = String(text[..<open]).uppercased()
      let arg = text[text.index(after: open)...].dropLast()
      if (Self.lengths.contains(name) || Self.integers.contains(name)), !arg.isEmpty,
        arg.utf8.allSatisfy({ (48...57).contains($0) || $0 == 44 }) {
        base = name
        length = String(arg)
        return
      }
    }
    base = text
    length = ""
  }

  static func compose(_ type: String, length: String) -> String {
    let name = type.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    let arg = length.trimmingCharacters(in: .whitespacesAndNewlines)
    return name + (arg.isEmpty ? "" : "(\(arg))")
  }

  static func valid(_ type: String) -> Bool {
    if ColumnDraft.types.contains(type) { return true }
    let spec = FieldSpec(type)
    guard !spec.length.isEmpty, compose(spec.base, length: spec.length) == type else { return false }
    let args = spec.length.split(separator: ",", omittingEmptySubsequences: false)
    guard let n = Int(args[0]), args[0].count <= 5 else { return false }
    if spec.base == "DECIMAL" {
      guard (1...65).contains(n), args[0].first != "0" else { return false }
      if args.count == 1 { return true }
      guard args.count == 2, args[1].count <= 2, let scale = Int(args[1]) else { return false }
      return scale <= min(30, n)
    }
    guard args.count == 1 else { return false }
    if temporal.contains(spec.base) { return args[0].count == 1 && n <= 6 }
    guard args[0].first != "0" else { return false }
    switch spec.base {
    case "BIT": return n <= 64
    case "BINARY", "CHAR": return n <= 255
    case "VARBINARY", "VARCHAR": return n <= 65535
    default: return integers.contains(spec.base) && n <= 255
    }
  }

  static func clock(_ type: String) -> String? {
    let spec = FieldSpec(type)
    guard ["DATETIME", "TIMESTAMP"].contains(spec.base.uppercased()),
      spec.length.isEmpty || (spec.length.count == 1 && (Int(spec.length) ?? 7) <= 6) else { return nil }
    return "CURRENT_TIMESTAMP" + (spec.length.isEmpty ? "" : "(\(spec.length))")
  }

  static func checkClock(_ time: String, type: String) throws {
    guard clock(type) != nil,
      let parts = MySQLColumn.capture(#"^CURRENT_TIMESTAMP(?:\(([0-6]?)\))?\z"#, time),
      (Int(parts[1]) ?? 0) == (Int(FieldSpec(type).length) ?? 0)
    else { throw PierError(L("column.invalidDefault")) }
  }
}

enum FieldDefault {
  case none, null, clock(String), literal(String), number(String)

  init(_ text: String, type: String, lite: Bool) throws {
    switch text.uppercased() {
    case "": self = .none
    case "NULL": self = .null
    case let time where time == "CURRENT_TIMESTAMP" || time.hasPrefix("CURRENT_TIMESTAMP("):
      guard !lite || time == "CURRENT_TIMESTAMP" else { throw PierError(L("column.invalidDefault")) }
      try FieldSpec.checkClock(time, type: type)
      self = .clock(time)
    default:
      if text.utf8.first == 39 {
        guard MySQLColumn.capture(#"^'(?:[^']|'')*'\z"#, text) != nil else {
          throw PierError(L("inline.badLiteral"))
        }
        self = .literal(MySQLColumn.Attributes.unquote(text))
      } else if ColumnDraft.numericType(type),
        text.range(of: #"^[+-]?[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil {
        self = .number(text)
      } else { self = .literal(text) }
    }
  }

  func clause(required: Bool, lite: Bool) throws -> String {
    switch self {
    case .none: return ""
    case .null:
      guard !required else { throw PierError(L("column.invalidDefault")) }
      return " DEFAULT NULL"
    case .clock(let time), .number(let time): return " DEFAULT " + time
    case .literal(let text): return " DEFAULT " + (try ColumnDraft.literal(text, lite: lite))
    }
  }
}

/// 表级 COMMENT 只能来自列定义括号之后，不能把列注释或字符串中的 COMMENT 当成表注释。
enum TableComment {
  static func read(_ ddl: String) -> String? {
    let sql = SQLScript(ddl, lite: false)
    let text = sql.text
    var depth = 0, end: Int?, i = 0, span = 0
    while i < text.length {
      if span < sql.spans.count, sql.spans[span].range.location == i {
        i = NSMaxRange(sql.spans[span].range)
        span += 1
        continue
      }
      if text.character(at: i) == 40 { depth += 1 }
      if text.character(at: i) == 41 {
        depth -= 1
        if depth == 0 { end = i + 1; break }
      }
      i += 1
    }
    guard let end else { return nil }
    var start = end
    for item in sql.spans.dropFirst(span) {
      let prefix = text.substring(with: NSRange(location: start, length: item.range.location - start))
      if prefix.range(of: #"(?i)\bPARTITION\b"#, options: .regularExpression) != nil { break }
      if prefix.range(of: #"(?i)\bCOMMENT\s*=?\s*\z"#, options: .regularExpression) != nil {
        let value = text.substring(with: item.range)
        guard item.kind == .quoted, MySQLColumn.capture(#"^'(?:[^'\\]|'')*'\z"#, value) != nil else { return nil }
        return MySQLColumn.Attributes.unquote(value)
      }
      start = NSMaxRange(item.range)
    }
    return ""
  }
}
