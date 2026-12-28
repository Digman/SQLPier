import Foundation

/// A paste uses VALUES. UPDATE and DELETE also build per-row OR and CASE expressions.
/// Never split a reviewed operation into separately committed statements.
enum RowBudget {
  static let changes = 1...100
  static let inserts = 1...1000
  static let bytes = 8 << 20
}

/// A multi-row change is a single statement. Each disjunct identifies one
/// unique key and checks every original value the assignment could replace.
/// Readback reports any rows that went stale during the confirmation panel.
struct RowStatements {
  typealias Issue = RowMutation.Issue
  let target: String
  let names: [String]
  let keys: [Int]
  let lite: Bool

  private func match(_ row: [FieldValue], checking columns: [Int]) throws -> RowMatch {
    guard !keys.isEmpty, !target.isEmpty, row.count == names.count,
      keys.allSatisfy({ row.indices.contains($0) && row[$0] != .null }),
      columns.allSatisfy(row.indices.contains)
    else { throw Issue("row.needKey") }
    let selected = keys + columns.filter { !keys.contains($0) }
    return RowMatch(target: target, lite: lite, keyCount: keys.count, terms: selected.map { (names[$0], row[$0]) })
  }

  private func guarded(
    _ start: String, checking columns: [Int], records: [[FieldValue]], budget: Int
  ) throws -> String {
    guard RowBudget.changes.contains(records.count) else { throw Issue("row.batchLimit") }
    var sql = start + "\nWHERE "
    for (i, row) in records.enumerated() {
      if i > 0 { sql += "\n   OR " }
      let check = try match(row, checking: columns)
      guard check.fits(bytes: budget - sql.utf8.count - 3) else { throw Issue("field.sqlLimit") }
      sql += "(" + check.sql + ")"
    }
    sql += ";"
    guard sql.utf8.count <= budget else { throw Issue("field.sqlLimit") }
    return sql
  }

  func delete(_ records: [[FieldValue]]) throws -> String {
    try guarded(
      "DELETE FROM \(target)", checking: Array(names.indices), records: records,
      budget: RowBudget.bytes)
  }

  func update(
    _ changes: [(Int, RowMutation.Assignment)], records: [[FieldValue]], budget: Int = RowBudget.bytes,
    allowKeyChange: Bool = false
  ) throws -> String {
    guard !changes.isEmpty else { throw Issue("row.noChange") }
    var sql = "UPDATE \(target)\nSET "
    for (offset, change) in changes.enumerated() {
      let (column, value) = change
      guard names.indices.contains(column), !keys.contains(column) || (allowKeyChange && records.count == 1)
      else {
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
    guard !records.isEmpty else { throw Issue("row.noWrite") }
    var sql = ""
    for row in records {
      guard row.count == names.count else { throw Issue("row.stale") }
      if !sql.isEmpty { sql += "\n" }
      let changes = indexes.map { ($0, RowMutation.Assignment.literal(row[$0])) }
      sql += try update(changes, records: [row], budget: RowBudget.bytes - sql.utf8.count)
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
      RowBudget.changes.contains(records.count), block.rows.count == records.count,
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
    var remaining = RowBudget.bytes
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
      let key = try match(row, checking: [])
      guard key.keySize <= remaining else { throw Issue("field.sqlLimit") }
      let predicate = key.key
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
    return (try guarded(sql, checking: positions, records: original, budget: RowBudget.bytes), original.count)
  }
}
