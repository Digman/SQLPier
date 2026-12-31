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
  private let numbers: [MySQLNumber?]

  init(target: String, names: [String], keys: [Int], lite: Bool, types: [String] = []) {
    self.target = target
    self.names = names
    self.keys = keys
    self.lite = lite
    numbers = !lite && types.count == names.count ? types.map(MySQLNumber.init) : []
  }

  func number(_ column: Int) -> MySQLNumber? {
    numbers.isEmpty ? nil : numbers[column]
  }

  func match(_ row: [FieldValue?], checking columns: [Int]) throws -> RowMatch {
    guard !keys.isEmpty, !target.isEmpty, row.count == names.count,
      keys.allSatisfy({ row.indices.contains($0) && row[$0] != .null }),
      columns.allSatisfy(row.indices.contains)
    else { throw Issue("row.needKey") }
    let selected = keys + columns.filter { !keys.contains($0) }
    return RowMatch(target: target, lite: lite, keyCount: keys.count, terms: try selected.map {
      guard let value = row[$0] else { throw Issue("large.requiresRead", $0) }
      return .init(names[$0], value, number: number($0))
    })
  }

  private func guarded(
    _ start: String, checking columns: [Int], records: [[FieldValue?]], budget: Int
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

  func delete(_ records: [[FieldValue?]]) throws -> String {
    try guarded(
      "DELETE FROM \(target)", checking: Array(names.indices), records: records,
      budget: RowBudget.bytes)
  }

  func update(
    _ changes: [(Int, RowMutation.Assignment)], records: [[FieldValue?]], budget: Int = RowBudget.bytes,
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
      let numeric = value.literalValue.flatMap { number(column)?.literal($0) }
      guard sql.utf8.count + (numeric?.utf8.count ?? value.size(lite: lite)) < budget else {
        throw Issue("field.sqlLimit", column)
      }
      sql += numeric ?? value.sql(lite: lite)
    }
    return try guarded(sql, checking: changes.map(\.0), records: records, budget: budget)
  }

  /// Clipboard templates retain each original value. They are never run as
  /// a batch by the row editor, which uses one guarded statement instead.
  func copyUpdates(_ records: [[FieldValue?]], columns: IndexSet) throws -> String {
    let indexes = columns.filter { !keys.contains($0) }
    guard !indexes.isEmpty, indexes.allSatisfy(names.indices.contains) else {
      throw Issue("row.noWrite")
    }
    guard !records.isEmpty else { throw Issue("row.noWrite") }
    var sql = ""
    for row in records {
      guard row.count == names.count else { throw Issue("row.stale") }
      if !sql.isEmpty { sql += "\n" }
      let changes = try indexes.map { i in
        guard let value = row[i] else { throw Issue("large.requiresRead", i) }
        return (i, RowMutation.Assignment.literal(value))
      }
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
    var pending = [[FieldValue?]]()
    for record in records {
      guard assignments.allSatisfy({ record[$0.0] != nil }) else { throw Issue("large.requiresRead") }
      guard assignments.contains(where: { i, assignment in
        guard let next = assignment.literalValue, let old = record[i] else { return true }
        return !unchanged(next, from: old, at: i)
      }) else { continue }
      var bytes = 0
      for i in record.indices {
        guard let value = changes[i]?.literalValue ?? record[i] else { continue }
        bytes += value.pageBytes(lite: lite, inlineLimit: inlineLimit)
        guard bytes <= FieldCodec.rowLimit else { throw Issue("row.pageLimit", i) }
      }
      pending.append(record)
    }
    guard !pending.isEmpty else { throw Issue("row.noChange") }
    let plan = RowStatements(target: target, names: columns.map(\.name), keys: keys, lite: lite,
      types: columns.map(\.type))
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
    var original: [[FieldValue?]] = []
    var changes = [[(Int, RowMutation.Assignment)]]()
    for (r, pasted) in block.rows.enumerated() {
      let row = baseline.batch ? baseline.records[r] : baseline.columns.map(\.original)
      var values = [RowMutation.Assignment?](repeating: nil, count: names.count)
      for (column, value) in zip(positions, pasted) {
        guard let old = row[column] else { throw Issue("large.requiresRead", column) }
        values[column] = try baseline.paste(value, at: column, over: old, typed: !block.names.isEmpty)
      }
      guard values.contains(where: { $0 != nil }) else { continue }
      var bytes = 0
      for i in row.indices {
        guard let value = values[i]?.literalValue ?? row[i] else { continue }
        bytes += value.pageBytes(lite: lite, inlineLimit: inlineLimit)
        guard bytes <= FieldCodec.rowLimit else { throw Issue("row.pageLimit", i) }
      }
      original.append(row)
      changes.append(positions.compactMap { i in values[i].map { (i, $0) } })
    }
    guard let first = changes.first else { throw Issue("row.noChange") }
    // 单行或各行改动相同的粘贴，无须逐格重复行键和 CASE。
    if changes.dropFirst().allSatisfy({ row in
      row.elementsEqual(first) { $0.0 == $1.0 && $0.1.literalValue == $1.1.literalValue }
    }) {
      return (try update(first, records: original), original.count)
    }
    var clauses = [Int: String]()
    var remaining = RowBudget.bytes
    for (row, edits) in zip(original, changes) {
      let key = try match(row, checking: [])
      guard key.keySize <= remaining else { throw Issue("field.sqlLimit") }
      let predicate = key.key
      for (column, assignment) in edits {
        // CASE 的分支类型由整列推导，沿用原字面量以免混合有符号、无符号或文本时改变精度。
        remaining -= predicate.utf8.count + assignment.size(lite: lite) + 16
        guard remaining > 0 else { throw Issue("field.sqlLimit", column) }
        clauses[column, default: ""] += "\n    WHEN \(predicate) THEN \(assignment.sql(lite: lite))"
      }
    }
    let written = positions.filter { clauses[$0] != nil }
    let assignments = written.map { i in
      let name = SQL.ident(names[i])
      return "\(name) = CASE\(clauses[i]!)\n    ELSE \(name) END"
    }
    let sql = "UPDATE \(target)\nSET " + assignments.joined(separator: ",\n    ")
    return (try guarded(sql, checking: written, records: original, budget: RowBudget.bytes), original.count)
  }
}
