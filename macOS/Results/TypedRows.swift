import Foundation

/// Only numbers parsed from the SQLite storage metadata may generate unquoted SQL.
enum SQLiteNumber: Equatable, CustomStringConvertible, Codable {
  case integer(Int64)
  case real(Double)

  var description: String {
    switch self {
    case .integer(let number): return String(number)
    case .real(let number): return String(number)
    }
  }
  var storage: String {
    switch self {
    case .integer: return "integer"
    case .real: return "real"
    }
  }
}

struct TypedRows {
  let rows: Cells
  let reliable: Bool
  let validWidth: Bool

  init(_ page: Object, lite: Bool) {
    let width = page.columns.count
    guard page.rows.allSatisfy({ $0.count == width }) else {
      validWidth = false
      rows = []
      reliable = false
      return
    }
    if let values = Self.decode(page, lite: lite) {
      rows = values
      reliable = !page.flag("nonFinite")
      validWidth = true
    } else if page["deferredCells"] != nil || page.flag("nonFinite") {
      // An empty placeholder must never be exposed as an actual empty value.
      rows = []
      reliable = false
      validWidth = false
    } else {
      validWidth = true
      // Untagged and malformed legacy results can still be viewed. Never guess a key.
      rows = page.rows
      reliable = false
    }
  }

  /// 合并多个物理块时先绑定原始页；显示顺序、前后翻页都不改变该坐标。
  func rows(fromPage page: Int) -> Cells {
    var bound = rows
    for r in bound.indices {
      for c in bound[r].indices {
        if var ref = bound[r][c] as? DeferredCell {
          ref.sourcePage = page
          bound[r][c] = ref
        }
      }
    }
    return bound
  }

  private static func decode(_ page: Object, lite: Bool) -> Cells? {
    guard let positions = page["binaryCells"] as? [[Int]] else { return nil }
    var values = page.rows
    let width = page.columns.count
    for pair in positions {
      guard pair.count == 2, values.indices.contains(pair[0]),
        values[pair[0]].indices.contains(pair[1]),
        let text = values[pair[0]][pair[1]] as? String
      else { return nil }
      let cell = BinaryCell(description: text)
      guard cell.bytes != nil else { return nil }
      values[pair[0]][pair[1]] = cell
    }
    if let raw = page["deferredCells"] {
      guard let list = raw as? [Object], !list.isEmpty,
        list.count <= width * values.count, JSONSerialization.isValidJSONObject(list),
        let data = try? JSONSerialization.data(withJSONObject: list),
        let refs = try? JSONDecoder().decode([DeferredCell].self, from: data)
      else { return nil }
      for ref in refs {
        guard values.indices.contains(ref.row), values[ref.row].indices.contains(ref.column),
          (1...(512 << 20)).contains(ref.bytes),
          let placeholder = values[ref.row][ref.column] as? String, placeholder.isEmpty
        else { return nil }
        if let preview = ref.preview {
          guard ref.kind == .text, preview.utf8.count <= min(128, ref.bytes), !preview.utf8.contains(0)
          else { return nil }
        }
        // Preserve SQLite TEXT storage only for SQLite. MySQL text with NUL
        // or undecodable bytes follows the same hex literal path as inline bytes.
        values[ref.row][ref.column] =
          !lite && ref.kind == .encodedText
          ? DeferredCell(row: ref.row, column: ref.column, bytes: ref.bytes, kind: .binary) : ref
      }
    }
    guard lite && !values.isEmpty else { return values }
    guard let types = page["sqliteTypes"] as? [String], types.count == values.count else {
      return nil
    }
    for (row, flags) in types.enumerated() {
      guard flags.utf8.count == width else { return nil }
      for (col, flag) in flags.utf8.enumerated() {
        let raw = values[row][col]
        if let ref = raw as? DeferredCell {
          guard UnicodeScalar(flag) == (ref.kind == .binary ? "b" : "t") else { return nil }
          continue
        }
        switch UnicodeScalar(flag) {
        case "n": guard raw is NSNull else { return nil }
        case "i":
          guard let text = raw as? String, let number = Int64(text) else { return nil }
          values[row][col] = SQLiteNumber.integer(number)
        case "r":
          guard let text = raw as? String, let number = Double(text),
            number.isFinite || (page.flag("nonFinite") && (text == "inf" || text == "-inf"))
          else { return nil }
          values[row][col] = SQLiteNumber.real(number)
        case "b": guard raw is BinaryCell else { return nil }
        case "t":
          if let cell = raw as? BinaryCell {
            values[row][col] = BinaryCell(description: cell.description, textStorage: true)
          } else if !(raw is String) {
            return nil
          }
        default: return nil
        }
      }
    }
    return values
  }
}
