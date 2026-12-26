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
extension RowStatements {
  /// One UPDATE even for a heterogeneous paste. CASE selects by immutable keys.
  /// Every affected row is compared against its original values in the WHERE.
  func rectangle(_ block: GridTransfer, positions: [Int], records: Cells, fields: Cells,
    inlineLimit: Int = .max) throws -> (sql: String, expected: Int)
  {
    guard !positions.isEmpty, Set(positions).count == positions.count,
      positions.allSatisfy(fields.indices.contains), fields.count == names.count,
      (1...100).contains(records.count), block.rows.count == records.count,
      block.rows.allSatisfy({ $0.count == positions.count })
    else { throw Issue("row.rect") }
    guard positions.allSatisfy({ !keys.contains($0) }) else { throw Issue("row.lockedKey") }
    let baseline = try RowMutation(action: .update, target: target, lite: lite, fields: fields,
      keys: keys, row: records.first, inlineLimit: inlineLimit, additionalRows: Array(records.dropFirst()))
    guard positions.allSatisfy({ !baseline.columns[$0].rule.generated }) else {
      throw Issue("row.generatedSelection")
    }
    var original: [[FieldValue]] = []
    var assignments = Array(repeating: "", count: positions.count)
    var remaining = Self.limit
    for (r, record) in records.enumerated() {
      var edit = try RowMutation(action: .update, target: target, lite: lite, fields: fields,
        keys: keys, row: record, inlineLimit: inlineLimit)
      var values = [RowMutation.Assignment?](repeating: nil, count: names.count)
      for (index, value) in block.rows[r].enumerated() {
        let column = positions[index]
        if lite && !block.names.isEmpty {
          // A typed copy carries its own SQLite storage class, including when
          // the target value is NULL or has a different storage class.
          values[column] = try edit.checkedAssignment(value, at: column)
          continue
        }
        switch value {
        case .null: edit.stage(.init(mode: .null), at: column)
        case .encodedText:
          guard lite, case .encodedText? = edit.columns[column].original else {
            throw Issue("row.encoded", column)
          }
          fallthrough
        case .binary: edit.stage(.init(mode: .hex, text: FieldCodec.hex(value.data)), at: column)
        case .text, .number: edit.stage(.init(mode: .text, text: value.raw), at: column)
        }
        values[column] = try edit.assignment(at: column)
      }
      guard values.contains(where: { $0 != nil }) else { continue }
      let row = record.map(FieldValue.init)
      var bytes = 0
      var predicate = ""
      for key in keys {
        guard row[key].predicateSize(names[key], lite: lite, indexed: true) + predicate.utf8.count <= remaining
        else { throw Issue("field.sqlLimit", key) }
        if !predicate.isEmpty { predicate += " AND " }
        predicate += row[key].predicate(names[key], lite: lite, indexed: true)
      }
      for i in row.indices {
        bytes += (values[i]?.literalValue ?? row[i]).pageBytes(lite: lite, inlineLimit: inlineLimit)
        guard bytes <= FieldCodec.rowLimit else { throw Issue("row.pageLimit", i) }
      }
      for (index, column) in positions.enumerated() {
        guard let assignment = values[column] else { continue }
        remaining -= predicate.utf8.count + assignment.size(lite: lite) + 16
        guard remaining > 0 else { throw Issue("field.sqlLimit", column) }
        assignments[index] += "\n    WHEN \(predicate) THEN \(assignment.sql(lite: lite))"
      }
      original.append(row)
    }
    let changes = assignments.enumerated().compactMap { index, clauses -> String? in
      guard !clauses.isEmpty else { return nil }
      let name = SQL.ident(names[positions[index]])
      return "\(name) = CASE\(clauses)\n    ELSE \(name) END"
    }
    guard !changes.isEmpty else { throw Issue("row.noChange") }
    let sql = "UPDATE \(target)\nSET " + changes.joined(separator: ",\n    ")
    return (try guarded(sql, checking: positions, records: original, budget: Self.limit), original.count)
  }
}
