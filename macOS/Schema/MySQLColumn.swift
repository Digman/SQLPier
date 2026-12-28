import Foundation

/// Parses the leading type and encoding separately. Unsupported attributes,
/// e.g. generated expressions, are never reconstructed from SHOW COLUMNS.
struct MySQLColumn {
  let type: String, numberFlags: String
  let charset: String, collation: String, encodingClause: String
  let tail: String
  let attributes: Attributes?
  var text: Bool { ColumnDraft.characterType(type) }

  /// SHOW CREATE returns one backtick-quoted column per line. Keep the
  /// original bytes and reject ambiguous names or multi-line definitions.
  static func definitions(_ ddl: String) -> [Data: String] {
    let lines = ddl.components(separatedBy: .newlines).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    var values: [Data: String] = [:]
    var seen = Set<Data>()
    for index in lines.indices.dropLast() {
      let line = lines[index]
      guard line.hasPrefix("`") else { continue }
      let bytes = Array(line.utf8)
      var key = Data()
      var i = 1
      while i < bytes.count {
        let byte = bytes[i]
        i += 1
        if byte == 96 {
          guard i < bytes.count, bytes[i] == 96 else { break }
          i += 1
        }
        key.append(byte)
      }
      guard !key.isEmpty, i < bytes.count, bytes[i] == 32 else { continue }
      guard seen.insert(key).inserted else {
        values[key] = nil
        continue
      }
      let comma = line.hasSuffix(",")
      guard comma || lines[index + 1].hasPrefix(")") else { continue }
      let definition = String(
        decoding: bytes.dropFirst(i + 1).dropLast(comma ? 1 : 0), as: UTF8.self)
      if singleDefinition(definition) { values[key] = definition }
    }
    return values
  }

  static func capture(_ pattern: String, _ text: String) -> [String]? {
    guard
      let match = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        .firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    else { return nil }
    return (0..<match.numberOfRanges).map {
      let range = match.range(at: $0)
      return range.location == NSNotFound ? "" : (text as NSString).substring(with: range)
    }
  }

  init?(_ raw: String) {
    let prefix =
      #"^([A-Z]+(?:\((?:[^()'\\]|'(?:[^'\\]|''|\\.)*')*\))?)((?:\s+(?:UNSIGNED|ZEROFILL))*)(?:\s+(?:CHARACTER\s+SET|CHARSET)\s+([A-Z0-9_]+))?(?:\s+COLLATE\s+([A-Z0-9_]+))?((?:\s+.*)?)\z"#
    guard let parts = Self.capture(prefix, raw) else { return nil }
    type = parts[1]
    numberFlags = parts[2]
    charset = parts[3].lowercased()
    collation = parts[4].lowercased()
    tail = parts[5]
    encodingClause = String(raw.dropFirst(type.count + numberFlags.count).dropLast(tail.count))
    attributes = Attributes(tail)
  }

  func characterOptions(_ catalog: MySQLCatalog) -> CharacterOptions? {
    if !text { return nil }
    if charset.isEmpty && collation.isEmpty { return CharacterOptions() }
    var name = charset.isEmpty ? (catalog.charset(for: collation) ?? "") : charset
    if name == "utf8" && !catalog.charsets.contains("utf8") { name = "utf8mb3" }
    let set = CharacterOptions(charset: name, collation: collation)
    return catalog.supports(set) ? set : nil
  }

  func encoded(_ pair: CharacterOptions, _ catalog: MySQLCatalog) throws -> String {
    guard text, characterOptions(catalog) != nil else {
      throw PierError(L("options.invalidEncoding"))
    }
    let fragment = try pair.sql(using: catalog)
    return type + numberFlags + (fragment.isEmpty ? "" : " " + fragment) + tail
  }

  struct Attributes {
    let nullable: String, defaultRaw: String, extra: String, commentRaw: String
    var required: Bool { nullable.uppercased().hasPrefix("NOT") }
    var kind: Int {
      switch defaultRaw.uppercased() {
      case "": return 0
      case "NULL": return 2
      case let function where function.hasPrefix("CURRENT_TIMESTAMP"): return 3
      default: return 1
      }
    }
    var value: String { kind == 1 ? Self.unquote(defaultRaw) : "" }
    var comment: String { Self.unquote(commentRaw) }
    static func unquote(_ s: String) -> String {
      guard s.utf8.count >= 2, s.utf8.first == 39, s.utf8.last == 39 else { return s }
      return String(decoding: s.utf8.dropFirst().dropLast(), as: UTF8.self)
        .replacingOccurrences(of: "''", with: "'", options: .literal)
    }
    init?(_ tail: String) {
      // Allow only constants and recognised attributes. Keep backslash escapes,
      // expression defaults and version-specific clauses in the full editor.
      let pattern =
        #"^(?:\s+(NOT NULL|NULL))?(?:\s+DEFAULT\s+('(?:[^'\\]|'')*'|NULL|[+-]?[0-9]+(?:\.[0-9]+)?|CURRENT_TIMESTAMP(?:\([0-6]?\))?))?((?:\s+(?:ON UPDATE CURRENT_TIMESTAMP(?:\([0-6]?\))?|AUTO_INCREMENT))?)(?:\s+COMMENT\s+('(?:[^'\\]|'')*'))?\z"#
      guard let parts = MySQLColumn.capture(pattern, tail) else { return nil }
      nullable = parts[1]
      defaultRaw = parts[2]
      extra = parts[3]
      commentRaw = parts[4]
    }
    func render(
      required: Bool, kind: Int, value: String, comment: String, spec: String,
      editedDefault: FieldDefault? = nil, onUpdate: Bool? = nil
    ) throws
      -> String
    {
      guard !required || kind != 2 || editedDefault != nil, comment.unicodeScalars.count <= 1024 else {
        throw PierError(
          L(required && kind == 2 ? "column.invalidDefault" : "options.badColumnComment"))
      }
      var result = required ? " NOT NULL" : (nullable.isEmpty ? "" : " NULL")
      if extra.uppercased().contains("AUTO_INCREMENT")
        && (kind != 0 || !required || FieldIcon.type(spec) != .integer)
      {
        throw PierError(L("design.autoHint"))
      }
      let update = onUpdate ?? extra.uppercased().contains("ON UPDATE")
      if (editedDefault == nil && kind == 3) || update {
        guard FieldIcon.type(spec) == .dateTime else { throw PierError(L("column.invalidDefault")) }
      }
      if let editedDefault {
        result += try editedDefault.clause(required: required, lite: false)
      } else if kind == 3 {
        let time = self.kind == 3 ? defaultRaw : FieldSpec.clock(spec) ?? ""
        try FieldSpec.checkClock(time, type: spec)
        result += " DEFAULT " + time
      } else if kind == self.kind && value.utf8.elementsEqual(self.value.utf8) && kind != 0 {
        result += " DEFAULT " + defaultRaw
      } else {
        switch kind {
        case 1: result += " DEFAULT " + (try ColumnDraft.literal(value, lite: false))
        case 2: result += " DEFAULT NULL"
        default: break
        }
      }
      if let onUpdate {
        guard !extra.uppercased().contains("AUTO_INCREMENT") else { throw PierError(L("inline.attributes")) }
        if onUpdate {
          guard let time = FieldSpec.clock(spec) else { throw PierError(L("column.invalidDefault")) }
          result += " ON UPDATE " + time
        }
      } else {
        if update, let time = extra.split(separator: " ").last {
          try FieldSpec.checkClock(String(time), type: spec)
        }
        result += extra
      }
      if !commentRaw.isEmpty && SQL.sameName(comment, self.comment) {
        result += " COMMENT " + commentRaw
      } else if !comment.isEmpty {
        result += " COMMENT " + (try ColumnDraft.literal(comment, lite: false))
      }
      return result
    }
  }

  /// Commas and semicolons inside quoted defaults, ENUM values or comments
  /// are data. Outside quotes a definition may never add another ALTER action.
  static func singleDefinition(_ source: String, lite: Bool = false) -> Bool {
    let bytes = Array(source.utf8)
    guard !bytes.isEmpty, !bytes.contains(0), !bytes.contains(10), !bytes.contains(13) else {
      return false
    }
    var i = 0
    var depth = 0
    var quote: UInt8?
    while i < bytes.count {
      let c = bytes[i]
      let next = i + 1 < bytes.count ? bytes[i + 1] : 0
      if let mark = quote {
        if !lite && c == 92 && mark != 96 {
          i += 1
        } else if c == mark {
          if next == mark { i += 1 } else { quote = nil }
        }
      } else if [34, 39, 96].contains(c) {
        quote = c
      } else if c == 40 {
        depth += 1
      } else if c == 41 {
        depth -= 1
        if depth < 0 { return false }
      } else if c == 59 || c == 35 || c == 44 && depth == 0 || c == 47 && next == 42
        || c == 45 && next == 45
      {
        return false
      }
      i += 1
    }
    return quote == nil && depth == 0
  }
}
