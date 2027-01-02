import Foundation

/// Existing IDs address immutable metadata. Draft IDs are never reused,
/// even when the user removes a new column and adds another one.
final class InlineColumns {
  enum Field: CaseIterable {
    case name, type, nullable, defaultValue, comment, length, unsigned, zerofill, onUpdate, charset, collation, binary

    var toggle: Bool { [.nullable, .unsigned, .zerofill, .onUpdate, .binary].contains(self) }

    // The editor labels this column "Required". SQL metadata reports the inverse, "Null".
    func checked(_ value: String) -> Bool { value == (self == .nullable ? "NO" : "YES") }
    func flag(_ checked: Bool) -> String { checked != (self == .nullable) ? "YES" : "NO" }

    func index(lite: Bool) -> Int {
      switch self {
      case .name: return 0
      case .type: return 1
      case .nullable: return lite ? 2 : 3
      case .defaultValue: return lite ? 4 : 5
      case .comment: return 8
      case .length: return lite ? 6 : 9
      case .unsigned: return 10
      case .zerofill: return 11
      case .onUpdate: return 12
      case .charset: return 13
      case .collation: return 14
      case .binary: return 15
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
  let baseline: String
  private(set) var order: [Int]
  private var added = Set<Int>()
  private var nextID: Int
  private var moved = Set<Int>()
  var catalog: MySQLCatalog?
  var count: Int { moved.isEmpty ? edits.count : moved.union(edits.keys).count }
  var fieldCount: Int { names.count + added.lazy.filter { self.edits[$0] != nil }.count }
  var hasChanges: Bool { !edits.isEmpty || !moved.isEmpty }
  var commentsOnly: Bool {
    added.isEmpty && moved.isEmpty && edits.values.allSatisfy { $0.keys.allSatisfy { $0 == .comment } }
  }
  private(set) var invalidRow: Int?
  private(set) var invalidProperty = Field.name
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
    baseline = ddl
    order = Array(rows.indices)
    nextID = rows.count
    metadata = rows
    // 原列定义的转义模式未知，移动和 CHANGE COLUMN 不能沿用其中的转义。
    // 单独改名仍可走不重写列定义的 RENAME COLUMN。
    definitions = shape.lite ? [:] : MySQLColumn.definitions(ddl).filter { !$0.value.utf8.contains(92) }
    let version = sqliteVersion.split(separator: ".", omittingEmptySubsequences: false)
    if version.count == 3, let major = Int(version[0]), let minor = Int(version[1]),
      let patch = Int(version[2]), patch >= 0
    {
      sqliteNullability = major > 3 || (major == 3 && minor >= 53)
    } else {
      sqliteNullability = false
    }
  }

  func isNew(_ row: Int) -> Bool { added.contains(row) }

  /// A retained cell addresses an immutable source ID. SHOW alone cannot tell
  /// whether its editor changed position, lost a draft or gained a new definition.
  func canReuseCell(at line: Int, from previous: InlineColumns) -> Bool {
    guard previous.order.indices.contains(line), previous.order[line] == line,
      !previous.changed(line), !previous.isNew(line), sqliteNullability == previous.sqliteNullability
    else { return false }
    let key = Data(names[line].utf8)
    return (definitions[key] ?? "").utf8.elementsEqual((previous.definitions[key] ?? "").utf8)
  }

  /// A pristine insertion row is just a place to type, never a pending ALTER.
  func appendColumn() -> Int {
    if let empty = order.last(where: { isNew($0) && edits[$0] == nil }) { return empty }
    let id = nextID
    nextID += 1
    added.insert(id)
    order.append(id)
    generation += 1
    return id
  }

  func changed(_ row: Int, _ field: Field? = nil) -> Bool {
    guard names.indices.contains(row) || isNew(row) else { return false }
    if field == .length { return value(row, .length) != initial(row, .length) }
    if field == nil && moved.contains(row) { return true }
    guard let fields = edits[row] else { return false }
    return field.map { fields[$0] != nil } ?? true
  }

  private func mysql(_ row: Int) -> MySQLColumn? {
    if let column = parsed[row] { return column }
    guard names.indices.contains(row), let raw = definitions[Data(names[row].utf8)],
      let column = MySQLColumn(raw) else {
      return nil
    }
    parsed[row] = column
    return column
  }

  func supports(_ row: Int, _ field: Field) -> Bool {
    if isNew(row) {
      if [.name, .type, .nullable, .defaultValue].contains(field) { return true }
      if shape.lite {
        return field == .length && FieldSpec.lengths.contains(FieldSpec(value(row, .type)).base.uppercased())
      }
    } else {
      guard names.indices.contains(row) else { return false }
      if field == .name { return true }
      if field == .nullable {
        let record = metadata[row]
        guard cellText(record[shape.lite ? 3 : 4]).uppercased() != "PRI",
          ["YES", "NO"].contains(cellText(record[shape.lite ? 2 : 3]).uppercased())
        else { return false }
        if shape.lite { return sqliteNullability && cellText(record[5]).isEmpty }
      }
      guard !shape.lite, let attributes = mysql(row)?.attributes else { return false }
      if field == .nullable || field == .defaultValue {
        return !attributes.extra.uppercased().contains("AUTO_INCREMENT")
      }
    }
    let type = value(row, .type)
    let base = FieldSpec(type).base.uppercased()
    if field == .length { return FieldSpec.lengths.contains(base) || FieldSpec.integers.contains(base) }
    if field == .unsigned || field == .zerofill {
      return (ColumnDraft.numericType(type) || value(row, field) == "YES")
        && (field != .unsigned || value(row, .zerofill) != "YES")
    }
    if field == .charset || field == .collation || field == .binary {
      guard ColumnDraft.characterType(type) || !value(row, .charset).isEmpty || value(row, .binary) == "YES",
        let catalog,
        mysql(row)?.text != true || mysql(row)?.characterOptions(catalog) != nil else { return false }
      if field == .binary { return value(row, .collation).isEmpty }
      return field != .collation || (!value(row, .charset).isEmpty && value(row, .binary) != "YES")
    }
    if field == .onUpdate { return FieldSpec.clock(type) != nil || value(row, .onUpdate) == "YES" }
    return true
  }

  private func initial(_ row: Int, _ field: Field) -> String {
    if isNew(row) {
      switch field {
      case .type: return shape.lite ? "TEXT" : "VARCHAR(255)"
      case .length: return FieldSpec(initial(row, .type)).length
      case .nullable: return "YES"
      default: return field.toggle ? "NO" : ""
      }
    }
    switch field {
    case .name: return names[row]
    case .type: return mysql(row)?.type ?? cellText(metadata[row][1])
    case .nullable: return cellText(metadata[row][shape.lite ? 2 : 3]).uppercased()
    case .defaultValue: return mysql(row)?.attributes?.defaultRaw ?? ""
    case .comment: return mysql(row)?.attributes?.comment ?? ""
    case .length: return FieldSpec(initial(row, .type)).length
    case .unsigned: return mysql(row)?.numberFlags.uppercased().contains("UNSIGNED") == true ? "YES" : "NO"
    case .zerofill: return mysql(row)?.numberFlags.uppercased().contains("ZEROFILL") == true ? "YES" : "NO"
    case .onUpdate: return mysql(row)?.attributes?.extra.uppercased().contains("ON UPDATE") == true ? "YES" : "NO"
    case .charset, .collation:
      guard let column = mysql(row) else { return "" }
      if let catalog, let pair = column.characterOptions(catalog) {
        return field == .charset ? pair.charset : pair.collation
      }
      return field == .charset ? column.charset : column.collation
    case .binary: return "NO"
    }
  }

  func value(_ row: Int, _ field: Field) -> String {
    if field == .unsigned && value(row, .zerofill) == "YES" { return "YES" }
    if field == .length { return FieldSpec(value(row, .type)).length }
    return edits[row]?[field] ?? initial(row, field)
  }

  // 未编辑标志时保留 SHOW CREATE 的原始拼写和空格。
  func numericFlags(_ row: Int) -> String {
    guard changed(row, .unsigned) || changed(row, .zerofill) else {
      return mysql(row)?.numberFlags ?? ""
    }
    if value(row, .zerofill) == "YES" { return " UNSIGNED ZEROFILL" }
    return value(row, .unsigned) == "YES" ? " UNSIGNED" : ""
  }

  func display(_ row: Int, _ field: Field) -> String {
    let current = value(row, field)
    switch field {
    case .type: return current + numericFlags(row)
    case .defaultValue: return current.isEmpty ? "—" : current
    case .nullable: return L(field.checked(current) ? "structure.yes" : "structure.no")
    default: return current
    }
  }

  // 类型格可直接输入 CHAR(1)。只有在长度格单独编辑过的参数，才可跨类型还原。
  typealias TypeDraft = (type: String, separateLength: String?)

  func typeDraft(_ row: Int) -> TypeDraft {
    (value(row, .type), edits[row]?[.length])
  }

  func editLength(_ row: Int, _ length: String, from original: TypeDraft) {
    let spec = FieldSpec(original.type)
    let input = length.trimmingCharacters(in: .whitespacesAndNewlines)
    if spec.length == input {
      editType(row, original.type, separateLength: original.separateLength)
    } else {
      editType(row, FieldSpec.compose(spec.base, length: input), separateLength: input)
    }
  }

  func editType(_ row: Int, _ type: String, separateLength: String?) {
    record(row, .type, type)
    if edits[row]?[.type] != nil, let separateLength, FieldSpec(type).length == separateLength {
      edits[row]?[.length] = separateLength
    } else {
      edits[row]?[.length] = nil
      if edits[row]?.isEmpty == true { edits[row] = nil }
    }
  }

  /// Invalid input stays visible and can be corrected before preview.
  @discardableResult func set(_ row: Int, _ field: Field, _ value: String) -> Bool {
    guard supports(row, field) else { return false }
    if field.toggle && value != "YES" && value != "NO" { return false }
    if field == .type {
      editType(row, value, separateLength: edits[row]?[.length])
      return true
    }
    if field == .length {
      editLength(row, value, from: typeDraft(row))
      return true
    }
    if field == .charset && value != self.value(row, .charset) { record(row, .collation, "") }
    record(row, field, value)
    return true
  }

  private func record(_ row: Int, _ field: Field, _ value: String) {
    if SQL.sameName(self.value(row, field), value) { return }
    generation += 1
    if SQL.sameName(initial(row, field), value) {
      edits[row]?[field] = nil
      if edits[row]?.isEmpty == true { edits[row] = nil }
    } else {
      edits[row, default: [:]][field] = value
    }
  }

  func copyValue(_ row: Int, index: Int, original: Any) -> Any {
    guard order.indices.contains(row) else { return original }
    let row = order[row]
    guard let field = Field.forColumn(index, lite: shape.lite) else { return original }
    let flagsChanged = field == .type && (changed(row, .unsigned) || changed(row, .zerofill))
    guard isNew(row) || flagsChanged || changed(row, field) || field == .nullable || field == .length || index >= 9
    else { return original }
    return display(row, field)
  }

  func revertCell(_ row: Int, _ field: Field) {
    guard changed(row, field) else { return }
    if field == .length || field == .type {
      let old = initial(row, .type)
      let original = FieldSpec(old)
      let current = FieldSpec(value(row, .type))
      var restored = old
      if current.base.uppercased() != original.base.uppercased() {
        if field == .length {
          restored = FieldSpec.compose(current.base, length: original.length)
        } else if let length = edits[row]?[.length], length != original.length {
          let candidate = FieldSpec.compose(original.base, length: length)
          if FieldSpec.valid(candidate) { restored = candidate }
        }
      }
      editType(row, restored, separateLength: field == .type ? edits[row]?[.length] : nil)
      return
    }
    record(row, field, initial(row, field))
    if field == .charset { record(row, .collation, initial(row, .collation)) }
  }

  func revert(_ row: Int? = nil) {
    if let row {
      edits[row] = nil
      if added.remove(row) != nil {
        order.removeAll { $0 == row }
      } else if moved.remove(row) != nil {
        order.removeAll { $0 == row }
        let next = order.firstIndex { !isNew($0) && !moved.contains($0) && $0 > row }
          ?? order.lastIndex(where: { !isNew($0) }).map { $0 + 1 } ?? 0
        order.insert(row, at: next)
      }
    } else {
      edits.removeAll()
      order = Array(names.indices)
      added.removeAll()
      moved.removeAll()
    }
    normalizeMoves()
    generation += 1
  }

  private func normalizeMoves() {
    if !moved.isEmpty && order.filter({ !isNew($0) }).elementsEqual(names.indices) { moved.removeAll() }
  }

  func move(from: Int, to: Int) throws {
    guard order.indices.contains(from), order.indices.contains(to), from != to else {
      throw PierError(L("structure.changed"))
    }
    let id = order[from]
    guard !shape.lite, !shape.view, shape.matchesColumns(names, ddl: baseline) else {
      throw PierError(L("structure.noDefinition"))
    }
    guard isNew(id) || mysql(id)?.attributes != nil else { throw PierError(L("inline.advanced")) }
    order.remove(at: from)
    order.insert(id, at: to)
    if !isNew(id) { moved.insert(id) }
    normalizeMoves()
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
    if added.contains(where: { $0 != row && value($0, .name).caseInsensitiveCompare(name) == .orderedSame }) {
      throw PierError(L("inline.duplicate", ["name": name]))
    }
  }

  private func addition(_ row: Int) throws -> String {
    let name = value(row, .name)
    try checkName(name, row: row)
    let type = value(row, .type).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    let draft = ColumnDraft(
      name: name, type: type, required: value(row, .nullable) == "NO", value: value(row, .defaultValue),
      encoding: CharacterOptions(charset: value(row, .charset), collation: value(row, .collation)),
      comment: value(row, .comment), unsigned: value(row, .unsigned) == "YES",
      zerofill: value(row, .zerofill) == "YES", binary: value(row, .binary) == "YES",
      onUpdate: value(row, .onUpdate) == "YES")
    invalidProperty = .defaultValue
    if shape.lite {
      // SQLite ADD COLUMN needs a constant, non-NULL default for a required field.
      if draft.required && draft.value.isEmpty { throw PierError(L("column.invalidDefault")) }
      if case .clock = try FieldDefault(draft.value, type: type, lite: true) {
        throw PierError(L("column.invalidDefault"))
      }
    }
    invalidProperty = changed(row, .length) && supports(row, .length) ? .length : .type
    do {
      return "ADD COLUMN " + (try draft.definition(primaryIDs: [], lite: shape.lite, server: catalog, keys: TableKeys()))
    } catch {
      if ColumnDraft.validType(type) {
        if (try? FieldDefault(draft.value, type: type, lite: shape.lite).clause(required: draft.required, lite: shape.lite)) == nil {
          invalidProperty = .defaultValue
        } else if draft.comment.unicodeScalars.count > 1024 || (try? ColumnDraft.literal(draft.comment, lite: false)) == nil {
          invalidProperty = .comment
        }
      }
      throw error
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
    invalidProperty = changed(row, .length) && supports(row, .length) ? .length : .type
    if changed(row, .type) {
      guard ColumnDraft.validType(type) else {
        throw PierError(L("design.invalidType", ["name": names[row]]))
      }
    }
    let flags = numericFlags(row)
    var encoding = column.encodingClause
    if changed(row, .charset) || changed(row, .collation) {
      let pair = CharacterOptions(charset: value(row, .charset), collation: value(row, .collation))
      encoding = pair.inherit ? "" : " " + (try pair.sql(using: catalog))
    }
    if value(row, .binary) == "YES" {
      guard value(row, .collation).isEmpty else { throw PierError(L("inline.attributes")) }
      encoding = " BINARY" + encoding
    }
    guard flags.isEmpty || ColumnDraft.numericType(type),
      encoding.isEmpty || ColumnDraft.characterType(type) else { throw PierError(L("inline.attributes")) }
    if changed(row, .defaultValue) || changed(row, .nullable) { invalidProperty = .defaultValue }
    let input = changed(row, .defaultValue)
      ? try FieldDefault(value(row, .defaultValue), type: type, lite: false) : nil
    let required = changed(row, .nullable) ? value(row, .nullable) == "NO" : attrs.required
    if changed(row, .comment) { invalidProperty = .comment }
    let update = value(row, .onUpdate) == "YES"
    let rebuildUpdate = changed(row, .onUpdate) || (update && changed(row, .length))
    let suffix = try attrs.render(
      required: required, kind: attrs.kind, value: attrs.value,
      comment: value(row, .comment), spec: type, editedDefault: input,
      onUpdate: rebuildUpdate ? update : nil)
    let keepTail = !changed(row, .nullable) && !changed(row, .defaultValue)
      && !changed(row, .comment) && !rebuildUpdate
    let line = type + flags + encoding + (keepTail ? column.tail : suffix)
    guard MySQLColumn.singleDefinition(line) else { throw PierError(L("column.invalid")) }
    return line
  }

  func sql(tableComment: String? = nil) throws -> String {
    invalidRow = nil
    guard hasChanges || (tableComment != nil && !shape.lite) else { throw PierError(L("inline.hint")) }
    var commands: [String] = []
    let alter = "ALTER TABLE " + shape.target
    let pending = moved.isEmpty && added.isEmpty ? edits.keys.sorted() : order.filter { !isNew($0) || changed($0) }
    let lastExisting = pending.lastIndex(where: { !isNew($0) }) ?? -1
    for (i, row) in pending.enumerated() where changed(row) {
      invalidRow = row
      invalidProperty = .name
      var position = ""
      if moved.contains(row) || (isNew(row) && i < lastExisting) {
        position = i == 0 ? " FIRST" : " AFTER " + SQL.ident(value(pending[i - 1], .name))
      }
      if isNew(row) {
        let clause = try addition(row)
        commands.append(shape.lite ? alter + " " + clause + ";" : clause + position)
        continue
      }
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
      if moved.contains(row), edits[row] == nil, let raw = definitions[Data(old.utf8)] {
        commands.append("MODIFY COLUMN " + SQL.ident(old) + " " + raw + position)
        continue
      }
      if rename && edits[row]?.count == 1 {
        if let raw = definitions[Data(old.utf8)], mysql(row)?.attributes != nil {
          commands.append("CHANGE COLUMN \(SQL.ident(old)) \(SQL.ident(next)) \(raw)" + position)
        } else {
          commands.append("RENAME COLUMN \(SQL.ident(old)) TO \(SQL.ident(next))")
        }
        continue
      }
      let definition = try newDefinition(row)
      let op = rename ? "CHANGE COLUMN \(SQL.ident(old)) " : "MODIFY COLUMN "
      commands.append(op + SQL.ident(next) + " " + definition + position)
    }
    invalidRow = nil
    if let tableComment {
      guard !shape.lite, tableComment.unicodeScalars.count <= 2048 else { throw PierError(L("options.badComment")) }
      commands.append("COMMENT=" + (try ColumnDraft.literal(tableComment, lite: false)))
    }
    if !shape.lite { return alter + "\n  " + commands.joined(separator: ",\n  ") + ";" }
    if commands.count == 1 { return commands[0] }
    guard commands.count <= 126 else { throw PierError(L("inline.tooMany")) }
    return "BEGIN IMMEDIATE;\n" + commands.joined(separator: "\n") + "\nCOMMIT;"
  }
}
