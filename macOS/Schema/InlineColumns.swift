import Foundation

/// Column positions below are the original metadata positions. Display order
/// can change without mutating SHOW COLUMNS or losing the original name.
final class InlineColumns {
  enum Field: CaseIterable {
    case name, type, nullable, defaultValue, comment

    func index(lite: Bool) -> Int {
      switch self {
      case .name: return 0
      case .type: return 1
      case .nullable: return lite ? 2 : 3
      case .defaultValue: return lite ? 4 : 5
      case .comment: return 8
      }
    }

    static func forColumn(_ i: Int, lite: Bool) -> Field? {
      allCases.first { $0.index(lite: lite) == i }
    }
  }

  private let shape: TableShape
  private let metadata: Cells
  private let definitions: [Data: String]
  private let sqliteNullability: Bool
  private var parsed: [Int: MySQLColumn] = [:]
  private var edits: [Int: [Field: String]] = [:]
  let names: [String]
  var count: Int { edits.count }
  var hasChanges: Bool { !edits.isEmpty }
  private(set) var generation = 0

  init?(_ shape: TableShape, rows: Cells, ddl: String, sqliteVersion: String = "") {
    guard !shape.view, !ddl.isEmpty, !rows.isEmpty,
      rows.allSatisfy({ $0.count == (shape.lite ? 6 : 9) }),
      !shape.lite
        || ddl.range(
          of: #"(?i)^\s*CREATE\s+VIRTUAL\s+TABLE\b"#,
          options: .regularExpression) == nil
    else { return nil }
    names = rows.compactMap { $0.first as? String }
    guard names.count == rows.count, names.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }),
      Set(names.map { Data($0.utf8) }).count == names.count
    else { return nil }
    self.shape = shape
    metadata = rows
    definitions = shape.lite ? [:] : MySQLColumn.definitions(ddl)
    let version = sqliteVersion.split(separator: ".", omittingEmptySubsequences: false)
    if version.count == 3, let major = Int(version[0]), let minor = Int(version[1]),
      let patch = Int(version[2]), patch >= 0
    {
      sqliteNullability = major > 3 || (major == 3 && minor >= 53)
    } else {
      sqliteNullability = false
    }
  }

  func changed(_ row: Int, _ field: Field? = nil) -> Bool {
    guard let fields = edits[row] else { return false }
    return field.map { fields[$0] != nil } ?? true
  }

  private func mysql(_ row: Int) -> MySQLColumn? {
    if let column = parsed[row] { return column }
    guard let raw = definitions[Data(names[row].utf8)], let column = MySQLColumn(raw) else {
      return nil
    }
    parsed[row] = column
    return column
  }

  func supports(_ row: Int, _ field: Field) -> Bool {
    guard names.indices.contains(row) else { return false }
    if field == .name { return true }
    let record = metadata[row]
    if field == .nullable {
      guard cellText(record[shape.lite ? 3 : 4]).uppercased() != "PRI",
        ["YES", "NO"].contains(cellText(record[shape.lite ? 2 : 3]).uppercased())
      else { return false }
      if shape.lite { return sqliteNullability && cellText(record[5]).isEmpty }
    }
    guard !shape.lite, let attributes = mysql(row)?.attributes else { return false }
    if field == .nullable || field == .defaultValue {
      return !attributes.extra.uppercased().contains("AUTO_INCREMENT")
    }
    return true
  }

  private func initial(_ row: Int, _ field: Field) -> String {
    switch field {
    case .name: return names[row]
    case .type: return mysql(row)?.type ?? cellText(metadata[row][1])
    case .nullable: return cellText(metadata[row][shape.lite ? 2 : 3]).uppercased()
    case .defaultValue: return mysql(row)?.attributes?.defaultRaw ?? ""
    case .comment: return mysql(row)?.attributes?.comment ?? ""
    }
  }

  func value(_ row: Int, _ field: Field) -> String {
    edits[row]?[field] ?? initial(row, field)
  }

  func numericFlags(_ row: Int) -> String {
    mysql(row)?.numberFlags.trimmingCharacters(in: .whitespaces) ?? ""
  }

  func display(_ row: Int, _ field: Field) -> String {
    let current = value(row, field)
    switch field {
    case .type: return current + (mysql(row)?.numberFlags ?? "")
    case .defaultValue: return current.isEmpty ? "—" : current
    case .nullable: return L(current == "YES" ? "structure.yes" : "structure.no")
    default: return current
    }
  }

  /// Invalid input stays visible and can be corrected before preview.
  @discardableResult func set(_ row: Int, _ field: Field, _ value: String) -> Bool {
    guard supports(row, field) else { return false }
    if field == .nullable && value != "YES" && value != "NO" { return false }
    if SQL.sameName(self.value(row, field), value) { return true }
    generation += 1
    if SQL.sameName(initial(row, field), value) {
      edits[row]?[field] = nil
      if edits[row]?.isEmpty == true { edits[row] = nil }
    } else {
      edits[row, default: [:]][field] = value
    }
    return true
  }

  func copyValue(_ row: Int, index: Int, original: Any) -> Any {
    guard let field = Field.forColumn(index, lite: shape.lite), changed(row, field) else {
      return original
    }
    return display(row, field)
  }

  func revertCell(_ row: Int, _ field: Field) {
    guard changed(row, field) else { return }
    set(row, field, initial(row, field))
  }

  func revert(_ row: Int? = nil) {
    if let row { edits[row] = nil } else { edits.removeAll() }
    generation += 1
  }

  private func checkName(_ name: String, row: Int) throws {
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      name.rangeOfCharacter(from: .controlCharacters) == nil,
      shape.lite || (name.unicodeScalars.count <= 64 && !name.hasSuffix(" "))
    else { throw PierError(L("inline.badName")) }
    for (i, old) in names.enumerated() where i != row {
      // Reject swaps, including those where another edit first frees the name.
      if old.caseInsensitiveCompare(name) == .orderedSame
        || value(i, .name).caseInsensitiveCompare(name) == .orderedSame
      {
        throw PierError(L("inline.duplicate", ["name": name]))
      }
    }
  }

  private func defaultInput(_ row: Int, _ attributes: MySQLColumn.Attributes) throws -> (
    Int, String
  ) {
    guard changed(row, .defaultValue) else { return (attributes.kind, attributes.value) }
    let text = value(row, .defaultValue)
    switch text.uppercased() {
    case "": return (0, "")
    case "NULL": return (2, "")
    case let time where time == "CURRENT_TIMESTAMP" || time.hasPrefix("CURRENT_TIMESTAMP("):
      return (3, "")
    default:
      if text.utf8.first == 39 {
        guard MySQLColumn.capture(#"^'(?:[^'\\]|'')*'\z"#, text) != nil else {
          throw PierError(L("inline.badLiteral"))
        }
        return (1, MySQLColumn.Attributes.unquote(text))
      }
      return (1, text)
    }
  }

  private func newDefinition(_ row: Int) throws -> String {
    guard let column = mysql(row), let attrs = column.attributes else {
      throw PierError(L("inline.advanced"))
    }
    let type =
      changed(row, .type)
      ? value(row, .type).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
      : column.type
    if changed(row, .type) {
      guard ColumnDraft.validType(type) else {
        throw PierError(L("design.invalidType", ["name": names[row]]))
      }
      guard column.numberFlags.isEmpty || ColumnDraft.numericType(type),
        column.encodingClause.isEmpty || ColumnDraft.characterType(type)
      else { throw PierError(L("inline.attributes")) }
    }
    let (kind, literal) = try defaultInput(row, attrs)
    let required = changed(row, .nullable) ? value(row, .nullable) == "NO" : attrs.required
    let suffix = try attrs.render(
      required: required, kind: kind, value: literal,
      comment: value(row, .comment), spec: type,
      timestamp: kind == 3 && changed(row, .defaultValue) ? value(row, .defaultValue) : nil)
    let keepTail =
      !changed(row, .nullable) && !changed(row, .defaultValue) && !changed(row, .comment)
    let line = type + column.numberFlags + column.encodingClause + (keepTail ? column.tail : suffix)
    guard MySQLColumn.singleDefinition(line) else { throw PierError(L("column.invalid")) }
    return line
  }

  func sql() throws -> String {
    guard hasChanges else { throw PierError(L("inline.hint")) }
    var commands: [String] = []
    let alter = "ALTER TABLE " + shape.target
    for row in edits.keys.sorted() {
      let old = names[row]
      let next = value(row, .name)
      let rename = changed(row, .name)
      if rename { try checkName(next, row: row) }
      if shape.lite {
        if changed(row, .nullable) {
          let allow = value(row, .nullable)
          guard allow == "YES" || allow == "NO" else { throw PierError(L("column.invalid")) }
          commands.append(
            alter + " ALTER COLUMN " + SQL.ident(old)
              + (allow == "YES" ? " DROP NOT NULL;" : " SET NOT NULL;"))
        }
        if rename { commands.append(shape.rename(old, to: next)) }
        continue
      }
      if rename && edits[row]?.count == 1 {
        if let raw = definitions[Data(old.utf8)], mysql(row)?.attributes != nil {
          commands.append("CHANGE COLUMN \(SQL.ident(old)) \(SQL.ident(next)) \(raw)")
        } else {
          commands.append("RENAME COLUMN \(SQL.ident(old)) TO \(SQL.ident(next))")
        }
        continue
      }
      let definition = try newDefinition(row)
      let op = rename ? "CHANGE COLUMN \(SQL.ident(old)) " : "MODIFY COLUMN "
      commands.append(op + SQL.ident(next) + " " + definition)
    }
    if !shape.lite { return alter + "\n  " + commands.joined(separator: ",\n  ") + ";" }
    if commands.count == 1 { return commands[0] }
    guard commands.count <= 126 else { throw PierError(L("inline.tooMany")) }
    // The draft opens in a new, independent tab. A failed batch stops before
    // COMMIT and remains pending for ROLLBACK or connection close.
    let hint = L("inline.transaction").components(separatedBy: .newlines).joined(separator: " ")
    return "-- " + hint + "\nBEGIN IMMEDIATE;\n" + commands.joined(separator: "\n") + "\nCOMMIT;"
  }
}
