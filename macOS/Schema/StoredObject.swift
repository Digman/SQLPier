import Foundation

/// Identifies a schema object in the selected database. Names retain the
/// server's bytes, including whitespace, escaped quotes and Unicode spelling.
struct StoredObject {
  enum Kind: String, CaseIterable {
    case view = "VIEW"
    case trigger = "TRIGGER"
    case procedure = "PROCEDURE"
    case function = "FUNCTION"
    case event = "EVENT"

    var key: String {
      switch self {
      case .view: return "menu.view"
      case .trigger: return "menu.trigger"
      case .procedure: return "menu.routine"
      case .function: return "menu.function"
      case .event: return "menu.event"
      }
    }
    var sqlite: Bool { self == .view || self == .trigger }
    var canRename: Bool { self == .view || self == .trigger || self == .event }
  }
  let kind: Kind
  let database: String
  let name: String
  let lite: Bool

  var target: String { SQL.qualified(database, name) }
  var title: String { L("object.definition", ["kind": L(kind.key)]) }
  var readSQL: String {
    if lite {
      return
        "SELECT name, sql FROM main.sqlite_schema WHERE type='\(kind.rawValue.lowercased())' AND name="
        + SQL.literal(name, lite: true)
    }
    return "SHOW CREATE \(kind.rawValue) \(target)"
  }

  static func valid(_ text: String) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && text.rangeOfCharacter(from: .controlCharacters) == nil
  }

  struct Source {
    let text: String
    let attributes: [(String, String)]
  }

  func source(_ result: Object) throws -> Source {
    let failure = PierError(L("object.unavailable"))
    let labels = result.columns.map { $0.lowercased() }
    guard !result.flag("truncated"), result.str("error").isEmpty, result.rows.count == 1,
      let row = result.rows.first, row.count == labels.count, Set(labels).count == labels.count,
      !lite || kind.sqlite
    else { throw failure }
    func text(_ label: String) -> String? {
      guard let i = labels.firstIndex(of: label) else { return nil }
      return row[i] as? String
    }
    let actual = text(lite ? "name" : kind.rawValue.lowercased())
    let label = lite ? "sql" : "create " + kind.rawValue.lowercased()
    let header = kind == .trigger && !lite ? text("sql original statement") : nil
    guard SQL.sameName(actual, name), let raw = header ?? text(label),
      !raw.utf8.contains(0),
      raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .range(of: #"(?i)\ACREATE\s+"#, options: .regularExpression) != nil
    else { throw failure }
    var attributes = [(String, String)]()
    for (column, key) in [
      ("sql_mode", "object.mode"), ("time_zone", "object.zone"),
      ("character_set_client", "object.charset"), ("collation_connection", "structure.collation"),
    ] {
      if let value = text(column), !value.isEmpty { attributes.append((L(key), value)) }
    }
    return Source(text: raw, attributes: attributes)
  }

  /// Only the header returned by the server is transformed. Never replace a
  /// name inside a string, a definer, an ON clause, or a stored program body.
  private func header(_ source: String) throws -> (prefix: String, body: String) {
    let invalid = PierError(L("object.cannotEdit"))
    let id = #"(?:`(?:``|[^`])+`|"(?:""|[^"])+"|[\p{L}\p{M}0-9_$]+)"#
    let account = "(?:" + id + #"|'(?:''|[^'\\])*')"#
    let definer = #"(?:DEFINER\s*=\s*"# + account + #"\s*@\s*"# + account + #"\s+)"#
    let prefix: String
    if lite {
      guard kind.sqlite else { throw invalid }
      prefix = ""
    } else if kind == .view {
      prefix =
        #"(?:ALGORITHM\s*=\s*(?:UNDEFINED|MERGE|TEMPTABLE)\s+)?"# + definer
        + #"?(?:SQL\s+SECURITY\s+(?:DEFINER|INVOKER)\s+)?"#
    } else {
      prefix = definer + "?"
    }
    let identifier = lite ? "(?:" + id + #"|\[[^\]]+\]|'(?:''|[^'])+')"# : id
    let pattern =
      #"(?i)\ACREATE\s+("# + prefix + kind.rawValue
      + #"\s+)(?:IF\s+NOT\s+EXISTS\s+)?(?:("# + identifier + #")\s*\.\s*)?("# + identifier
      + #")(?=\s|\()"#
    let regex = try NSRegularExpression(pattern: pattern)
    let raw = source.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
    guard
      let match = regex.firstMatch(
        in: raw as String, range: NSRange(location: 0, length: raw.length))
    else { throw invalid }
    func decoded(_ i: Int) -> String {
      let value = raw.substring(with: match.range(at: i))
      guard let quote = value.first, "`\"'[".contains(quote) else { return value }
      let content = String(value.dropFirst().dropLast())
      if quote == "[" { return content }
      return content.replacingOccurrences(
        of: String(repeating: String(quote), count: 2), with: String(quote), options: .literal)
    }
    guard Self.valid(database), Self.valid(name), SQL.sameName(decoded(3), name),
      match.range(at: 2).location == NSNotFound || SQL.sameName(decoded(2), database)
    else { throw invalid }
    var body = raw.substring(from: NSMaxRange(match.range))
    if body.hasSuffix(";") { body.removeLast() }
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid }
    return (raw.substring(with: match.range(at: 1)), body)
  }

  /// Every result is an editor draft. Rebuilding an object may remove grants,
  /// affect dependent objects, or lose the old definition on failure. Keep
  /// DROP commented so running an unmodified draft cannot remove that object.
  func draft(from definition: String, rename: String? = nil) throws -> String {
    if let rename {
      guard kind.canRename, Self.valid(rename), !SQL.sameName(rename, name)
      else { throw PierError(L("object.invalidName")) }
    }
    let header = try header(definition)
    let destination = SQL.qualified(database, rename ?? name)
    var notes = [String]()
    var statement: String
    if !lite && kind == .view {
      if rename != nil { return "RENAME TABLE \(target) TO \(destination);" }
      notes = [L("object.checkDefiner")]
      statement = "ALTER " + header.prefix + target + header.body
    } else if !lite && kind == .event {
      notes = [L("object.eventRisk")]
      statement =
        "ALTER " + header.prefix + target
        + (rename == nil ? header.body : " RENAME TO " + destination)
    } else {
      notes = [L("object.rebuild")]
      if kind == .trigger && rename != nil { notes.append(L("object.dualTrigger")) }
      notes.append("DROP " + kind.rawValue + " " + target + ";")
      statement = "CREATE " + header.prefix + destination + header.body
    }
    let comments = notes.flatMap { $0.components(separatedBy: .newlines) }
      .map { "-- " + $0 + "\n" }.joined()
    if lite || kind == .view {
      guard SQLScript(statement + ";", lite: lite).statements.count == 1 else {
        throw PierError(L("object.cannotEdit"))
      }
      return comments + statement + ";"
    }
    return try wrapped(comments + statement)
  }

  func editorSource(_ source: String) throws -> String {
    let raw = source.trimmingCharacters(in: .whitespacesAndNewlines)
    if lite || kind == .view { return raw.hasSuffix(";") ? raw : raw + ";" }
    return try wrapped(raw.hasSuffix(";") ? String(raw.dropLast()) : raw)
  }

  private func wrapped(_ statement: String) throws -> String {
    guard
      let delimiter = ["$$", "//", ";;", "$_END_$", "__SQLPIER_END__"].first(where: {
        !statement.contains($0)
      })
    else {
      throw PierError(L("object.cannotEdit"))
    }
    let script = "DELIMITER \(delimiter)\n" + statement + "\n\(delimiter)\nDELIMITER ;"
    let parser = SQLScript(script, lite: false)
    guard parser.statements.count == 1, parser.spans.filter({ $0.kind == .directive }).count == 2,
      parser.spans.filter({ $0.kind == .delimiter }).count == 1
    else { throw PierError(L("object.cannotEdit")) }
    return script
  }
}
