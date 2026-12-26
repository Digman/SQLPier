import Foundation

/// Column indices refer to ordered metadata from the base table, then each
/// additional source in join order. SQL never parses a displayed field name.
struct QueryPlan {
  enum Join: String, CaseIterable {
    case inner = "INNER JOIN", left = "LEFT JOIN"
  }
  struct Link {
    let table: String, columns: [String]
    let kind: Join
    let source: Int, destination: Int
  }
  struct Predicate {
    let column: Int, operation: String, value: String
    static let operations = ["=", "!=", "<", "<=", ">", ">=", "LIKE", "IS NULL", "IS NOT NULL"]
  }
  enum Function: String, CaseIterable {
    case key = "GROUP BY", count = "COUNT", sum = "SUM", average = "AVG", min = "MIN", max = "MAX"
  }
  struct Projection {
    let function: Function, column: Int?, alias: String
    var having: String?
    var threshold = ""
    var descending: Bool?
  }
  struct Order {
    let column: Int, descending: Bool
  }
  let shape: TableShape, columns: [String]
  var links = [Link]()
  var selected = [Int]()
  var predicates = [Predicate]()
  var matchAny = false
  var groups = [Projection]()
  var orders = [Order]()
  var limit = 500

  private var sources: [[String]] { [columns] + links.map(\.columns) }
  var choices: [String] {
    if links.isEmpty { return columns }
    return sources.enumerated().flatMap { index, names in
      names.map { "t\(index + 1)." + $0 }
    }
  }

  func statement() throws -> String {
    let invalid = PierError(L("builder.invalid"))
    guard (1...100000).contains(limit) else { throw PierError(L("design.limitError")) }
    guard StoredObject.valid(shape.table), !columns.isEmpty else { throw invalid }
    var references = [String]()
    func append(_ columns: [String], source: Int) throws {
      guard columns.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }) else { throw invalid }
      let alias = links.isEmpty ? "" : "t\(source)."
      references += columns.map { alias + SQL.ident($0) }
    }
    try append(columns, source: 1)
    var from = "\nFROM " + shape.target + (links.isEmpty ? "" : " AS t1")
    for (index, link) in links.enumerated() {
      guard StoredObject.valid(link.table), references.indices.contains(link.source),
        link.columns.indices.contains(link.destination) else { throw invalid }
      let number = index + 2
      let target = SQL.qualified(shape.database, link.table)
      let rhs = "t\(number)." + SQL.ident(link.columns[link.destination])
      from += "\n" + link.kind.rawValue + " " + target + " AS t\(number) ON "
        + references[link.source] + " = " + rhs
      try append(link.columns, source: number)
    }
    var output = [String](), keys = [String](), having = [String](), sort = [String]()
    var aliases = Set<String>()
    func field(_ index: Int) throws -> String {
      guard references.indices.contains(index) else { throw invalid }
      return references[index]
    }
    if groups.isEmpty {
      output = try selected.map(field)
    } else {
      for group in groups {
        let expression: String
        if group.function == .key {
          guard let index = group.column, group.having == nil else { throw invalid }
          expression = try field(index)
          keys.append(expression)
        } else {
          guard group.column != nil || group.function == .count else { throw invalid }
          let value = try group.column.map(field) ?? "*"
          expression = group.function.rawValue + "(" + value + ")"
          if let op = group.having {
            let number = group.threshold.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Predicate.operations.prefix(6).contains(op), number.utf8.count <= 70,
              number.range(of: #"\A-?[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil
            else { throw PierError(L("builder.havingError")) }
            having.append(expression + " " + op + " " + number)
          }
        }
        let alias = group.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if !alias.isEmpty {
          guard StoredObject.valid(alias), aliases.insert(alias.lowercased()).inserted else {
            throw PierError(L("builder.aliasError"))
          }
        }
        output.append(expression + (alias.isEmpty ? "" : " AS " + SQL.ident(alias)))
        if let descending = group.descending { sort.append(expression + (descending ? " DESC" : " ASC")) }
      }
    }
    var sql = "SELECT " + (output.isEmpty ? "*" : output.joined(separator: ", ")) + from
    let filters = try predicates.map { predicate -> String in
      let op = predicate.operation
      guard Predicate.operations.contains(op) else { throw invalid }
      let lhs = try field(predicate.column) + " " + op
      return op.hasSuffix("NULL") ? lhs : lhs + " " + SQL.literal(predicate.value, lite: shape.lite)
    }
    if !filters.isEmpty { sql += "\nWHERE " + filters.joined(separator: matchAny ? " OR " : " AND ") }
    if !keys.isEmpty { sql += "\nGROUP BY " + keys.joined(separator: ", ") }
    if !having.isEmpty { sql += "\nHAVING " + having.joined(separator: " AND ") }
    if groups.isEmpty {
      for order in orders {
        sort.append(try field(order.column) + (order.descending ? " DESC" : " ASC"))
      }
    }
    if !sort.isEmpty { sql += "\nORDER BY " + sort.joined(separator: ", ") }
    return sql + "\nLIMIT \(limit);"
  }
}
