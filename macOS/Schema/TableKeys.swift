import Foundation
import SQLite3

struct ForeignKeyDraft: Equatable {
  enum Action: String, CaseIterable {
    case implicit = "", restrict = "RESTRICT", cascade = "CASCADE", null = "SET NULL", noAction = "NO ACTION"
  }
  struct Pair: Equatable { var local: String, remote: String }
  var name: String, parent: String
  var pairs: [Pair]
  var delete = Action.implicit, update = Action.implicit

  func declaration(_ shape: TableShape, columns: [String]) throws -> String {
    let names = [name, parent] + pairs.flatMap { [$0.local, $0.remote] }
    guard !shape.view, !pairs.isEmpty,
      names.allSatisfy({ StoredObject.valid($0) && (shape.lite || $0.unicodeScalars.count <= 64) }),
      pairs.allSatisfy({ pair in columns.contains(where: { SQL.sameName($0, pair.local) }) }),
      Set(pairs.map { Data($0.local.utf8) }).count == pairs.count,
      Set(pairs.map { Data($0.remote.utf8) }).count == pairs.count
    else { throw PierError(L("structure.invalid")) }
    let target = shape.lite ? SQL.ident(parent) : SQL.qualified(shape.database, parent)
    let lhs = pairs.map { SQL.ident($0.local) }.joined(separator: ", ")
    let rhs = pairs.map { SQL.ident($0.remote) }.joined(separator: ", ")
    var result = "CONSTRAINT " + SQL.ident(name) + " FOREIGN KEY (" + lhs + ")"
      + " REFERENCES " + target + " (" + rhs + ")"
    if delete != .implicit { result += " ON DELETE " + delete.rawValue }
    if update != .implicit { result += " ON UPDATE " + update.rawValue }
    return result
  }
}

/// Bind by column identity while the table is being designed. Renaming or
/// reordering a field must not redirect a key to a different field.
struct TableKeys: Equatable {
  // SQLite 只折叠标识符中的 ASCII 大小写，不能用 Swift 的 Unicode 等价比较。
  static func sameIdentifier(_ lhs: String, _ rhs: String, lite: Bool) -> Bool {
    lite ? sqlite3_stricmp(lhs, rhs) == 0 : SQL.sameName(lhs, rhs)
  }

  struct Index: Equatable {
    struct Part: Equatable {
      let id: UUID, prefix: String, order: String
    }
    let name: String, kind: IndexDraft.Kind
    let parts: [Part]
    init(_ draft: IndexDraft, fields: [ColumnDraft]) throws {
      guard draft.original == nil else { throw PierError(L("index.invalid")) }
      _ = try draft.sql()
      kind = draft.kind
      let label = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
      name = kind == .primary ? "PRIMARY" : label.isEmpty ? draft.suggestion : label
      parts = try draft.columns.map { column in
        guard let field = fields.first(where: { SQL.sameName($0.name, column.name) })
        else { throw PierError(L("design.keyMissing")) }
        return Part(id: field.id, prefix: column.prefix, order: column.order)
      }
    }
    func columns(_ fields: [ColumnDraft]) throws -> [IndexColumn] {
      try parts.map { part in
        guard let value = fields.first(where: { $0.id == part.id }) else {
          throw PierError(L("design.keyMissing"))
        }
        return IndexColumn(name: value.name, type: value.type, prefix: part.prefix, order: part.order)
      }
    }
  }

  struct Relation: Equatable {
    let foreign: ForeignKeyDraft
    let ids: [UUID]
    private let parentIDs: [UUID]?
    private let lite: Bool
    init(_ draft: ForeignKeyDraft, fields: [ColumnDraft], shape: TableShape) throws {
      lite = shape.lite
      if TableKeys.sameIdentifier(draft.parent, shape.table, lite: shape.lite) {
        parentIDs = try draft.pairs.map { pair in
          guard let field = fields.first(where: { TableKeys.sameIdentifier($0.name, pair.remote, lite: shape.lite) })
          else { throw PierError(L("design.keyMissing")) }
          return field.id
        }
      } else { parentIDs = nil }
      foreign = draft
      ids = try draft.pairs.map { pair in
        guard let field = fields.first(where: { SQL.sameName($0.name, pair.local) })
        else { throw PierError(L("design.keyMissing")) }
        return field.id
      }
    }
    func references(_ id: UUID) -> Bool { ids.contains(id) || parentIDs?.contains(id) == true }

    // 编辑器必须先按身份回填最新名称，即使 SET NULL 暂时与字段约束冲突。
    func binding(_ fields: [ColumnDraft], table: String) throws -> ForeignKeyDraft {
      var result = foreign
      if let parentIDs {
        result.parent = table
        for (index, id) in parentIDs.enumerated() {
          guard let field = fields.first(where: { $0.id == id }) else { throw PierError(L("design.keyMissing")) }
          result.pairs[index].remote = field.name
        }
      } else if TableKeys.sameIdentifier(table, foreign.parent, lite: lite) {
        // 外部父表不能在重命名后悄悄变成自引用。
        throw PierError(L("design.keyMissing"))
      }
      for (index, id) in ids.enumerated() {
        guard let field = fields.first(where: { $0.id == id }) else {
          throw PierError(L("design.keyMissing"))
        }
        result.pairs[index].local = field.name
      }
      return result
    }

    func resolved(_ fields: [ColumnDraft], table: String, primary: Set<UUID>) throws -> ForeignKeyDraft {
      let result = try binding(fields, table: table)
      if foreign.delete == .null || foreign.update == .null {
        let required = primary.union(fields.lazy.filter(\.required).map(\.id))
        guard required.isDisjoint(with: ids) else { throw PierError(L("design.keyNotNull")) }
      }
      return result
    }
  }

  var indexes = [Index]()
  var relations = [Relation]()
  var isEmpty: Bool { indexes.isEmpty && relations.isEmpty }

  var indexedPrimary: Set<UUID> {
    Set(indexes.first(where: { $0.kind == .primary })?.parts.map(\.id) ?? [])
  }
  func primaryIDs(_ fields: [ColumnDraft]) -> Set<UUID> {
    indexedPrimary.union(fields.lazy.filter(\.primary).map(\.id))
  }
  func isUnique(_ id: UUID) -> Bool {
    indexes.contains { $0.kind == .unique && $0.parts.count == 1 && $0.parts[0].id == id && $0.parts[0].prefix.isEmpty }
  }

  func references(_ id: UUID) -> Bool {
    indexes.contains { index in index.parts.contains { $0.id == id } }
      || relations.contains { $0.references(id) }
  }

  func resolvedIndexes(_ target: TableShape, columns: [ColumnDraft]) throws -> [IndexDraft] {
    var primary = columns.contains(where: \.primary)
    var names = Set<String>()
    return try indexes.map { index in
      let draft = IndexDraft(shape: target, columns: try index.columns(columns),
                             name: index.name, kind: index.kind, existing: names, hasPrimary: primary)
      _ = try draft.sql()
      if index.kind == .primary { primary = true }
      names.insert(index.name.lowercased())
      return draft
    }
  }

  func inlineDeclarations(_ shape: TableShape, columns: [ColumnDraft]) throws -> [String] {
    var lines = [String]()
    if !shape.lite {
      let indexes = try resolvedIndexes(shape, columns: columns)
      lines = try indexes.map { try $0.declaration() }
    }
    var seen = Set<String>()
    let primary = primaryIDs(columns)
    for key in relations {
      let foreign = try key.resolved(columns, table: shape.table, primary: primary)
      guard seen.insert(foreign.name.lowercased()).inserted else {
        throw PierError(L("design.duplicateRelation"))
      }
      lines.append(try foreign.declaration(shape, columns: columns.map(\.name)))
    }
    return lines
  }
}
