import Foundation

/// A row is captured once from a typed base table. The display text never
/// becomes an SQL expression, even when the column's default is an expression.
struct RowMutation {
  enum Action { case insert, duplicate, update }
  enum Mode { case omit, source, text, null, hex, emptyBytes, databaseDefault }
  /// DEFAULT is a fixed MySQL token. Never turn a default reported by the server
  /// into SQL, and never confuse a reset with the text "DEFAULT".
  enum Assignment {
    case literal(FieldValue)
    case databaseDefault

    var literalValue: FieldValue? {
      if case .literal(let v) = self { return v }
      return nil
    }
    func sql(lite: Bool) -> String { literalValue?.literal(lite: lite) ?? "DEFAULT" }
    func size(lite: Bool) -> Int { literalValue?.literalSize(lite: lite) ?? 7 }
  }
  struct Input: Equatable {
    var mode: Mode
    var text = ""
  }
  struct Column {
    let name: String
    let type: String
    let primary: Bool
    let rule: FieldRule
    let defaultText: String?
    let automatic: Bool
    var original: FieldValue?
  }
  struct Issue: Error {
    let key: String
    let column: Int?
    init(_ key: String, _ column: Int? = nil) {
      self.key = key
      self.column = column
    }
  }

  let action: Action, target: String, lite: Bool
  private(set) var columns: [Column]
  let keys: [Int]
  let inlineLimit: Int
  /// Empty for a single record. For bulk edits this is the complete immutable
  /// selection, including the first record used by the common column editor.
  // nil 是未读字段，.null 才是 SQL NULL。更新不能写入或匹配未读值。
  let records: [[FieldValue?]]
  let mixed: IndexSet
  var batch: Bool { !records.isEmpty }

  let initial: [Input]
  var inputs: [Input]
  var dirty: Bool { inputs != initial }
  var count: Int { inputs.filter { $0.mode != .omit }.count }

  init(
    action: Action, target: String, lite: Bool, fields: Cells, keys: [Int], row: [Any]?,
    inlineLimit: Int = .max, additionalRows: Cells = []
  ) throws {
    guard !fields.isEmpty, !target.isEmpty, keys.allSatisfy(fields.indices.contains),
      action == .insert ? row == nil : row?.count == fields.count
    else { throw Issue("row.stale") }
    func original(_ raw: Any) throws -> FieldValue? {
      if let ref = raw as? DeferredCell {
        guard action == .update, ref.bytes >= inlineLimit else { throw Issue("large.requiresRead") }
        return nil
      }
      return FieldValue(raw)
    }
    if action == .update, let row, keys.contains(where: { row[$0] is DeferredCell }) {
      throw Issue("large.requiresRead")
    }
    if action == .update,
      keys.isEmpty || keys.contains(where: { row?[$0] is NSNull })
    {
      throw Issue("row.needKey")
    }
    var snapshots = [[FieldValue?]]()
    var differing = IndexSet()
    if !additionalRows.isEmpty {
      guard action == .update, let row, RowBudget.changes.contains(additionalRows.count + 1),
        additionalRows.allSatisfy({ $0.count == fields.count })
      else { throw Issue("row.batchLimit") }
      var seen = Set<[ComparedValue]>()
      for source in [row] + additionalRows {
        let key = try keys.map { try ComparedValue(source[$0]) }
        guard !key.contains(.null), seen.insert(key).inserted else { throw Issue("row.nonUnique") }
        let typed = try source.map(original)
        if let first = snapshots.first {
          for i in typed.indices where typed[i] != first[i] { differing.insert(i) }
        }
        snapshots.append(typed)
      }
    }
    records = snapshots
    mixed = differing
    let data: [Column] = try fields.enumerated().map { i, field in
      let primary = keys.contains(i)
      guard let rule = FieldRule(field, primary: primary, lite: lite) else {
        throw Issue("row.stale")
      }
      let auto = !lite && cellText(field[5]).lowercased().contains("auto_increment")
      let type = cellText(field[1])
      return Column(
        name: cellText(field[0]), type: type, primary: primary, rule: rule,
        defaultText: field[4] is NSNull ? nil : cellText(field[4]),
        automatic: auto, original: differing.contains(i) ? nil : try row.flatMap { try original($0[i]) })
    }
    self.inlineLimit = inlineLimit
    self.action = action
    self.target = target
    self.lite = lite
    self.keys = keys
    self.columns = data
    initial = data.map { column in
      let copy =
        action == .duplicate && !column.rule.generated && !column.primary && !column.automatic
      return Input(mode: copy ? .source : .omit)
    }
    inputs = initial
  }

  /// 同一草稿切换到另一列时，只补齐该列原值，不重建或覆盖已编辑的列。
  mutating func loadOriginal(_ value: FieldValue, at i: Int) {
    guard action == .update, !batch, columns[i].original == nil else { return }
    columns[i].original = value
  }

  func modes(at i: Int) -> [Mode] {
    let c = columns[i]
    if c.rule.generated || (batch && c.primary) || (action == .update && !batch && c.original == nil) {
      return [.omit]
    }
    var modes = [Mode.omit]
    if initial[i].mode == .source { modes.append(.source) }
    modes.append(.text)
    if c.rule.nullable { modes.append(.null) }
    if c.rule.type == .binary { modes.append(.emptyBytes) }
    if action == .update, !lite, !c.primary, !c.automatic, c.rule.nullable || c.defaultText != nil {
      modes.append(.databaseDefault)
    }
    if lite || [.binary, .bits, .spatial, .vector].contains(c.rule.type) {
      modes.append(.hex)
    }
    return modes
  }

  static func quickModes(_ field: [Any], primary: Bool, lite: Bool) -> [Mode] {
    guard !primary, let rule = FieldRule(field, primary: primary, lite: lite), !rule.generated,
      lite || !cellText(field[5]).lowercased().contains("auto_increment")
    else { return [] }
    var modes = [Mode]()
    if rule.nullable { modes.append(.null) }
    if rule.type == .text { modes.append(.text) }
    if rule.type == .binary { modes.append(.emptyBytes) }
    if !lite, rule.nullable || !(field[4] is NSNull) { modes.append(.databaseDefault) }
    return modes
  }

  static func decodeHex(_ text: String) -> Data? {
    var result = Data()
    var high: UInt8?
    for c in text.utf8 {
      let digit: UInt8
      switch c {
      case 9, 10, 13, 32: continue
      case 48...57: digit = c - 48
      case 65...70: digit = c - 55
      case 97...102: digit = c - 87
      default: return nil
      }
      if let first = high {
        result.append(first << 4 | digit)
        high = nil
      } else {
        high = digit
      }
    }
    return high == nil ? result : nil
  }

  /// Different displayed values may still share one SQLite storage class.
  /// Preserve the same conversion a single edit would use for every row.
  private func replacement(_ input: FieldValue, column i: Int) throws -> FieldValue {
    if let original = columns[i].original { return original.replacing(input) }
    guard batch && lite else { return input }
    var common: FieldValue?
    for row in records where row[i] != .null {
      guard let old = row[i] else { throw Issue("large.requiresRead", i) }
      let next = old.replacing(input)
      if let common, common != next { throw Issue("row.mixedStorage", i) }
      common = next
    }
    return common ?? input
  }

  func assignment(at i: Int) throws -> Assignment? {
    let input = inputs[i]
    let c = columns[i]
    guard input.mode == .omit || modes(at: i).contains(input.mode) else {
      throw Issue(input.mode == .null ? "field.nullNo" : "field.invalid", i)
    }
    let candidate: FieldValue
    switch input.mode {
    case .omit: return nil
    case .databaseDefault: return .databaseDefault
    case .emptyBytes: candidate = .binary(Data())
    case .source:
      guard let old = c.original else { throw Issue("row.stale", i) }
      candidate = old
    case .null: candidate = .null
    case .text:
      let raw = FieldValue.text(input.text)
      candidate = try replacement(raw, column: i)
    case .hex:
      guard input.text.utf8.count <= FieldCodec.fileLimit * 4 else {
        throw Issue("field.sqlLimit", i)
      }
      guard let bytes = Self.decodeHex(input.text) else { throw Issue("row.badHex", i) }
      candidate = try replacement(.binary(bytes), column: i)
    }
    return try checkedAssignment(candidate, at: i, original: c.original)
  }

  /// 粘贴已持有类型化值，无须先编码成编辑器的十六进制文本再解码。
  func paste(_ value: FieldValue, at i: Int, over original: FieldValue, typed: Bool) throws -> Assignment? {
    let candidate: FieldValue
    if lite && typed {
      candidate = value
    } else {
      switch value {
      case .null: candidate = .null
      case .encodedText:
        guard lite, case .encodedText = original else { throw Issue("row.encoded", i) }
        candidate = value
      case .binary:
        guard modes(at: i).contains(.hex) else { throw Issue("field.invalid", i) }
        candidate = original.replacing(value)
      case .text, .number: candidate = original.replacing(.text(value.raw))
      }
    }
    return try checkedAssignment(candidate, at: i, original: original)
  }

  private func checkedAssignment(_ candidate: FieldValue, at i: Int, original: FieldValue?) throws -> Assignment? {
    let c = columns[i]
    guard !c.rule.generated else { throw Issue("row.noWrite", i) }
    guard candidate.byteCount <= FieldCodec.fileLimit else { throw Issue("field.sqlLimit", i) }
    if candidate == .null && !c.rule.nullable { throw Issue("field.nullNo", i) }
    if c.rule.type == .json && candidate != .null && !FieldCodec.validJSON(candidate.data) {
      throw Issue("ui.invalid_json", i)
    }
    if action == .update, let original, unchanged(candidate, from: original, at: i) { return nil }
    return .literal(candidate)
  }

  func unchanged(_ value: FieldValue, from original: FieldValue, at i: Int) -> Bool {
    if value == original { return true }
    guard !lite, columns[i].rule.type == .decimal else { return false }
    return MySQLNumber(columns[i].type)?.sameDecimal(value, original) == true
  }

  func statement() throws -> String { try plan().sql }

  func plan() throws -> (sql: String, expected: Int) {
    if batch { return try batchPlan() }
    let updating = action == .update
    var values = [(Int, Assignment)]()
    var size = target.utf8.count
    var pageBytes = 0
    for i in columns.indices {
      let candidate = try assignment(at: i)
      if let next = candidate?.literalValue ?? (updating ? columns[i].original : nil) {
        pageBytes += next.pageBytes(lite: lite, inlineLimit: inlineLimit)
        guard pageBytes <= FieldCodec.rowLimit else { throw Issue("row.pageLimit", i) }
      }
      guard let value = candidate else { continue }
      if !updating {
        size += value.size(lite: lite) + SQL.ident(columns[i].name).utf8.count
        guard size <= RowBudget.bytes else { throw Issue("field.sqlLimit", i) }
      }
      values.append((i, value))
    }
    let sql: String
    if updating {
      guard !values.isEmpty else { throw Issue("row.noChange") }
      let row = columns.map(\.original)
      let plan = RowStatements(target: target, names: columns.map(\.name), keys: keys, lite: lite,
        types: columns.map(\.type))
      sql = try plan.update(values, records: [row], allowKeyChange: true)
    } else if values.isEmpty {
      sql = "INSERT INTO \(target)" + (lite ? " DEFAULT VALUES;" : " () VALUES ();")
    } else {
      let names = values.map { SQL.ident(columns[$0.0].name) }.joined(separator: ", ")
      let row = values.map { $0.1.sql(lite: lite) }.joined(separator: ", ")
      sql = "INSERT INTO \(target) (\(names))\nVALUES (\(row));"
    }
    guard sql.utf8.count <= RowBudget.bytes else { throw Issue("field.sqlLimit") }
    return (sql, 1)
  }
}
