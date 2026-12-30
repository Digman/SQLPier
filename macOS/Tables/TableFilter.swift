import Foundation

/// A filter belongs to one table preview and never mutates a query result.
/// Only column names returned by that preview may become identifiers.
struct TableFilter: Equatable {
  struct Rule: Equatable {
    let column: String
    let condition: RowCondition
    let operand: FieldValue
    var value: String { operand.raw }

    init(_ column: String, _ condition: RowCondition, _ value: String = "") {
      self.init(column, condition, operand: .text(value))
    }

    init(_ column: String, _ condition: RowCondition, operand: FieldValue) {
      self.column = column
      self.condition = condition
      self.operand = condition.usesValue ? operand : .text("")
    }

    var label: String {
      let title = column + " " + L(condition.rawValue)
      return condition.usesValue ? title + " " + ColumnFilter.sample(operand) : title
    }
  }

  let text: String
  let rules: [Rule]
  let matchAny: Bool
  let clause: String
  var isEmpty: Bool { clause.isEmpty }
  static let none = TableFilter("", [], false, "")

  private init(_ text: String, _ rules: [Rule], _ any: Bool, _ clause: String) {
    self.text = text
    self.rules = rules
    matchAny = rules.count > 1 && any
    self.clause = clause
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    // String equality alone folds different database spellings.
    lhs.matchAny == rhs.matchAny && lhs.rules == rhs.rules && lhs.text == rhs.text
      && lhs.clause.utf8.elementsEqual(rhs.clause.utf8)
  }

  static func make(
    text: String, rules: [Rule], matchAny: Bool, columns: [String], lite: Bool
  ) throws -> Self {
    guard !text.isEmpty || !rules.isEmpty else { return .none }
    guard !columns.isEmpty else { throw PierError(L("tableFilter.columnsChanged")) }

    // Bound the expanded query too. A single pasted term can be used for every column.
    var remaining = 8 << 20
    func checked(_ expression: String) throws -> String {
      remaining -= expression.utf8.count + 8
      guard remaining >= 0 else { throw PierError(L("server.sizeSQL")) }
      return expression
    }

    var groups = [String]()
    if !text.isEmpty {
      let pattern = try like(text, .contains, lite: lite)
      let terms = try columns.map { try checked(stringColumn($0, lite: lite) + pattern) }
      groups.append(join(terms[...], using: " OR "))
    }
    if !rules.isEmpty {
      let terms = try rules.map { rule in
        guard columns.contains(where: { SQL.sameName($0, rule.column) }) else {
          throw PierError(L("tableFilter.columnsChanged"))
        }
        return try checked(predicate(rule, lite: lite))
      }
      groups.append(join(terms[...], using: matchAny ? " OR " : " AND "))
    }
    return TableFilter(text, rules, matchAny, " WHERE " + groups.joined(separator: " AND "))
  }

  // Keep SQLite expression depth small even when a table has over 1,000 columns.
  private static func join(_ terms: ArraySlice<String>, using op: String) -> String {
    if terms.count <= 32 { return "(" + terms.joined(separator: op) + ")" }
    let middle = terms.startIndex + terms.count / 2
    return "(" + join(terms[..<middle], using: op) + op + join(terms[middle...], using: op) + ")"
  }

  private static func stringColumn(_ column: String, lite: Bool) -> String {
    "CAST(" + SQL.ident(column) + (lite ? " AS TEXT)" : " AS CHAR)")
  }

  private static func literal(_ value: String, lite: Bool) -> String {
    // The read-only channel doesn't permit backslash escapes. A hex literal with
    // an explicit text cast works under either MySQL backslash mode and SQLite.
    if value.utf8.contains(92) || value.utf8.contains(0) {
      return "CAST(X'" + FieldCodec.hex(Data(value.utf8)) + (lite ? "' AS TEXT)" : "' AS CHAR)")
    }
    return SQL.literal(value, lite: lite)
  }

  private static func like(_ value: String, _ test: RowCondition, lite: Bool) throws -> String {
    guard !value.isEmpty, !value.utf8.contains(0) else { throw PierError(L("tableFilter.pattern")) }
    let escaped = value.replacingOccurrences(of: "!", with: "!!", options: .literal)
      .replacingOccurrences(of: "%", with: "!%", options: .literal)
      .replacingOccurrences(of: "_", with: "!_", options: .literal)
    let pattern = (test == .prefix ? "" : "%") + escaped + (test == .suffix ? "" : "%")
    return " LIKE " + literal(pattern, lite: lite) + " ESCAPE '!'"
  }

  private static func predicate(_ rule: Rule, lite: Bool) throws -> String {
    let name = SQL.ident(rule.column)
    let op: String
    switch rule.condition {
    case .isNull: return name + " IS NULL"
    case .notNull: return name + " IS NOT NULL"
    case .empty, .notEmpty:
      let bytes = lite ? "CAST(" + name + " AS BLOB)" : name
      return "LENGTH(" + bytes + (rule.condition == .empty ? ") = 0" : ") > 0")
    case .contains, .prefix, .suffix:
      return stringColumn(rule.column, lite: lite)
        + (try like(rule.value, rule.condition, lite: lite))
    case .equal: op = " = "
    case .different: op = " <> "
    case .less: op = " < "
    case .greater: op = " > "
    case .atMost: op = " <= "
    case .atLeast: op = " >= "
    }
    if lite, case .number = rule.operand {
      return name + op + rule.operand.literal(lite: true)
    }
    return name + op + literal(rule.value, lite: lite)
  }
}
