import Foundation

/// A multi-row change is a single statement. Each disjunct identifies one
/// unique key and checks every original value the assignment could replace.
/// Readback reports any rows that went stale during the confirmation panel.
struct RowStatements {
  typealias Issue = RowMutation.Issue
  let target: String
  let names: [String]
  let keys: [Int]
  let lite: Bool
  static let limit = 8 << 20

  private func condition(_ row: [FieldValue], checking columns: [Int], budget: Int) throws -> String
  {
    guard !keys.isEmpty, !target.isEmpty, row.count == names.count,
      keys.allSatisfy({ row.indices.contains($0) && row[$0] != .null }),
      columns.allSatisfy(row.indices.contains)
    else { throw Issue("row.needKey") }
    var remaining = budget - 2 - uniqueRow(target, key: "", lite: lite).utf8.count
    var checks = [String]()
    let selected = keys + columns.filter { !keys.contains($0) }
    for (position, index) in selected.enumerated() {
      let old = row[index]
      let name = names[index]
      let indexed = position < keys.count
      let bytes = old.predicateSize(name, lite: lite, indexed: indexed)
      remaining -= bytes + 5
      if indexed { remaining -= bytes + (position == 0 ? 0 : 5) }
      guard remaining >= 0 else { throw Issue("field.sqlLimit", index) }
      checks.append(old.predicate(name, lite: lite, indexed: indexed))
    }
    let key = checks.prefix(keys.count).joined(separator: " AND ")
    checks.append(uniqueRow(target, key: key, lite: lite))
    return "(" + checks.joined(separator: " AND ") + ")"
  }

  private func guarded(
    _ start: String, checking columns: [Int], records: [[FieldValue]], budget: Int
  ) throws -> String {
    guard (1...100).contains(records.count) else { throw Issue("row.batchLimit") }
    var sql = start + "\nWHERE "
    for (i, row) in records.enumerated() {
      if i > 0 { sql += "\n   OR " }
      let clause = try condition(row, checking: columns, budget: budget - sql.utf8.count - 1)
      sql += clause
    }
    sql += ";"
    guard sql.utf8.count <= budget else { throw Issue("field.sqlLimit") }
    return sql
  }

  func delete(_ records: [[FieldValue]]) throws -> String {
    try guarded(
      "DELETE FROM \(target)", checking: Array(names.indices), records: records,
      budget: Self.limit)
  }

  func update(
    _ changes: [(Int, RowMutation.Assignment)], records: [[FieldValue]], budget: Int = Self.limit
  ) throws -> String {
    guard !changes.isEmpty else { throw Issue("row.noChange") }
    var sql = "UPDATE \(target)\nSET "
    for (offset, change) in changes.enumerated() {
      let (column, value) = change
      guard names.indices.contains(column), !keys.contains(column) else {
        throw Issue("row.lockedKey", column)
      }
      if lite && value.literalValue == nil { throw Issue("field.invalid", column) }
      if offset > 0 { sql += ",\n    " }
      sql += SQL.ident(names[column]) + " = "
      guard sql.utf8.count + value.size(lite: lite) < budget else {
        throw Issue("field.sqlLimit", column)
      }
      sql += value.sql(lite: lite)
    }
    return try guarded(sql, checking: changes.map(\.0), records: records, budget: budget)
  }

  /// Clipboard templates retain each original value. They are never run as
  /// a batch by the row editor, which uses one guarded statement instead.
  func copyUpdates(_ records: [[FieldValue]], columns: IndexSet) throws -> String {
    let indexes = columns.filter { !keys.contains($0) }
    guard !indexes.isEmpty, indexes.allSatisfy(names.indices.contains) else {
      throw Issue("row.noWrite")
    }
    guard (1...100).contains(records.count), records.allSatisfy({ $0.count == names.count }) else {
      throw Issue("row.batchLimit")
    }
    var sql = ""
    for row in records {
      if !sql.isEmpty { sql += "\n" }
      let changes = indexes.map { ($0, RowMutation.Assignment.literal(row[$0])) }
      sql += try update(changes, records: [row], budget: Self.limit - sql.utf8.count)
    }
    return sql
  }
}

extension RowMutation {
  func batchPlan() throws -> (sql: String, expected: Int) {
    let assignments = try columns.indices.compactMap { i -> (Int, Assignment)? in
      guard let value = try assignment(at: i) else { return nil }
      return (i, value)
    }
    let changes = Dictionary(uniqueKeysWithValues: assignments)
    var pending = [[FieldValue]]()
    for record in records where assignments.contains(where: { record[$0.0] != $0.1.literalValue }) {
      var bytes = 0
      for i in record.indices {
        bytes += (changes[i]?.literalValue ?? record[i]).pageBytes(
          lite: lite, inlineLimit: inlineLimit)
        guard bytes <= FieldCodec.rowLimit else { throw Issue("row.pageLimit", i) }
      }
      pending.append(record)
    }
    guard !pending.isEmpty else { throw Issue("row.noChange") }
    let plan = RowStatements(target: target, names: columns.map(\.name), keys: keys, lite: lite)
    return (try plan.update(assignments, records: pending), pending.count)
  }
}
