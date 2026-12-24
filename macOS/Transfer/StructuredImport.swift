import Foundation

enum ImportFormat {
  case delimited, xml, json

  init(file: URL) {
    switch file.pathExtension.lowercased() {
    case "xml": self = .xml
    case "json": self = .json
    default: self = .delimited
    }
  }
  var title: String {
    switch self {
    case .delimited: return L("file.import")
    case .xml: return L("file.xmlTitle")
    case .json: return L("file.jsonTitle")
    }
  }
}

/// Named records can omit fields or change their order. Keep the order of
/// first appearance, and bound the final rectangle before allocating it.
struct StructuredRows {
  typealias Field = (name: String, value: String?)
  private(set) var names = [String]()
  private(set) var rows = [[String?]]()
  private var positions = [Data: Int]()
  private static let limit = 1_000_000

  static func read(_ data: Data, format: ImportFormat, rowTag: String) throws -> Self {
    guard data.count <= 4 << 20 else { throw PierError(L("ui.csv_file_limit_is_4_mib")) }
    let utf8 = data.starts(with: [0xEF,0xBB,0xBF]) ? Data(data.dropFirst(3)) : data
    guard !utf8.contains(0), String(data: utf8, encoding: .utf8) != nil else {
      throw PierError(L("file.structuredEncoding"))
    }
    var table: Self
    switch format {
    case .xml: table = try XMLImport.read(utf8, tag: rowTag)
    case .json: table = try JSONImport.read(utf8)
    case .delimited: throw PierError(L("ui.invalid_result"))
    }
    guard !table.rows.isEmpty, !table.names.isEmpty else { throw PierError(L("file.noRows")) }
    for i in table.rows.indices where table.rows[i].count < table.names.count {
      let missing = table.names.count - table.rows[i].count
      table.rows[i].append(contentsOf: repeatElement(nil, count: missing))
    }
    return table
  }

  mutating func append(_ fields: [Field]) throws {
    guard !fields.isEmpty else { throw PierError(L("file.flatRecord")) }
    let maxWidth = Self.limit / (rows.count + 1)
    guard names.count <= maxWidth, fields.count <= maxWidth else {
      throw PierError(L("file.cellLimit"))
    }
    var used = Set<Int>()
    var row = [String?](repeating:nil, count:names.count)
    for (name, value) in fields {
      guard !name.isEmpty, !name.utf8.contains(0) else { throw PierError(L("file.flatRecord")) }
      let key = Data(name.utf8)
      let slot: Int
      if let i = positions[key] {
        slot = i
      } else {
        guard names.count < maxWidth else { throw PierError(L("file.cellLimit")) }
        slot = names.count
        positions[key] = slot
        names.append(name)
        row.append(nil)
      }
      guard used.insert(slot).inserted else { throw PierError(L("file.duplicateField")) }
      row[slot] = value
    }
    rows.append(row)
  }

  /// SQLPier's result exports use positions, so duplicate column captions
  /// can be mapped by hand without losing either value.
  mutating func exportedColumns(_ columns: [String]) throws {
    guard !columns.isEmpty, names.isEmpty, columns.allSatisfy({ !$0.utf8.contains(0) }) else {
      throw PierError(L("file.flatRecord"))
    }
    guard columns.count <= Self.limit else { throw PierError(L("file.cellLimit")) }
    names = columns
  }

  mutating func exportedRow(_ values: [String?]) throws {
    guard !names.isEmpty && values.count == names.count else {
      throw PierError(L("file.width",["n":String(rows.count+1),"found":String(values.count),"expected":String(names.count)]))
    }
    guard values.count <= Self.limit / (rows.count + 1) else { throw PierError(L("file.cellLimit")) }
    rows.append(values)
  }
}
