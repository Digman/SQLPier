import Foundation

/// Compare UTF-8 bytes, not Swift's canonically equivalent strings. MySQL
/// numbers arrive as text. Only tagged SQLite storage classes become numbers.
enum ComparedValue: Hashable {
  case null
  case text(Data)
  case blob(Data)
  case integer(Int64)
  case real(Double)

  init(_ raw: Any) throws {
    if raw is DeferredCell { throw PierError(L("large.requiresRead")) }
    if raw is NSNull {
      self = .null
    } else if let value = raw as? String {
      self = .text(Data(value.utf8))
    } else if let cell = raw as? BinaryCell, let bytes = cell.bytes {
      self = cell.textStorage ? .text(bytes) : .blob(bytes)
    } else if let n = raw as? SQLiteNumber {
      switch n {
      case .integer(let v): self = .integer(v)
      case .real(let v) where v.isFinite: self = .real(v)
      default: throw PierError(L("ui.invalid_result"))
      }
    } else {
      throw PierError(L("ui.invalid_result"))
    }
  }

  func render(limit: Int? = nil) -> String {
    switch self {
    case .null: return "NULL"
    case .integer(let value): return String(value)
    case .real(let value): return String(value)
    case .text(let bytes), .blob(let bytes):
      let length = min(limit ?? bytes.count, bytes.count)
      let more = length < bytes.count ? "…" : ""
      if case .text = self {
        // A shortened preview may stop inside a UTF-8 sequence.
        if let value = String(data: bytes.prefix(length), encoding: .utf8) {
          return String(reflecting: value) + more
        }
        if length > 0 && length < bytes.count {
          for offset in 1...min(length, 3) {
            if let value = String(data: bytes.prefix(length - offset), encoding: .utf8) {
              return String(reflecting: value) + more
            }
          }
        }
        return "TEXT X'" + FieldCodec.hex(bytes.prefix(length)) + more + "'"
      }
      return "X'" + FieldCodec.hex(bytes.prefix(length)) + more + "'"
    }
  }
}

struct ResultSlice {
  let name: String
  let columns: [String]
  let rows: [[ComparedValue]]
  let primary: [Int]
  init(name: String, columns: [String], rows: Cells, primary: [Int] = []) throws {
    guard !columns.isEmpty, rows.allSatisfy({ $0.count == columns.count }) else {
      throw PierError(L("ui.invalid_result"))
    }
    self.name = name
    self.columns = columns
    self.primary = primary
    self.rows = try rows.map { try $0.map(ComparedValue.init) }
  }
}

struct ResultDifference {
  enum Status: Int, CaseIterable {
    case changed, left, right, same
    var title: String {
      switch self {
      case .left: return L("compare.leftOnly")
      case .right: return L("compare.rightOnly")
      case .same: return L("diff.same")
      case .changed: return L("diff.changed")
      }
    }
  }
  struct Pair {
    let left: Int?, right: Int?
    let changed: [Int]
    var status: Status {
      guard left != nil else { return .right }
      guard right != nil else { return .left }
      return changed.isEmpty ? .same : .changed
    }
    func position(_ index: Int?) -> String { index.map { String($0 + 1) } ?? "—" }
  }

  let a: ResultSlice, b: ResultSlice
  var width: Int { max(a.columns.count, b.columns.count) }
  func common(_ i: Int) -> Bool {
    a.columns.indices.contains(i) && b.columns.indices.contains(i)
      && a.columns[i].utf8.elementsEqual(b.columns[i].utf8)
  }
  var keys: [[Int]] {
    var options = [[Int]()]
    if a.primary.count > 1, a.primary == b.primary, a.primary.allSatisfy(common) {
      options.append(a.primary)
    }
    for i in 0..<width where common(i) { options.append([i]) }
    return options
  }
  var names: [String] {
    (0..<width).map { i in
      if common(i) { return a.columns[i] }
      let l = a.columns.indices.contains(i) ? a.columns[i] : "—"
      let r = b.columns.indices.contains(i) ? b.columns[i] : "—"
      return "\(l) ↔ \(r)"
    }
  }

  /// Match each left occurrence at most once. Duplicate whole rows are
  /// legitimate. An explicit key must identify a row uniquely on both sides.
  func pairs(key: [Int]) throws -> [Pair] {
    guard key.allSatisfy(common) else { throw PierError(L("compare.badKey")) }
    func ids(_ rows: [[ComparedValue]]) throws -> [[ComparedValue]] {
      if key.isEmpty { return rows }
      var found = Set<[ComparedValue]>()
      return try rows.map { row in
        let value = key.map { row[$0] }
        guard !value.contains(.null), found.insert(value).inserted else {
          throw PierError(L("compare.badKey"))
        }
        return value
      }
    }
    let left = try ids(a.rows)
    let right = try ids(b.rows)
    var available = Dictionary(grouping: right.indices.reversed(), by: { right[$0] })
    var matched = Set<Int>()
    var result = [Pair]()
    for (i, id) in left.enumerated() {
      let j = available[id]?.popLast()
      if let j { matched.insert(j) }
      var differences = [Int]()
      if let j, !key.isEmpty {
        differences = (0..<width).filter { k in
          !a.columns.indices.contains(k) || !b.columns.indices.contains(k)
            || a.rows[i][k] != b.rows[j][k]
        }
      }
      result.append(Pair(left: i, right: j, changed: differences))
    }
    for j in right.indices where !matched.contains(j) {
      result.append(Pair(left: nil, right: j, changed: []))
    }
    return result
  }
  func values(_ pair: Pair, column: Int) -> (ComparedValue?, ComparedValue?) {
    let l = a.columns.indices.contains(column) ? pair.left.map { a.rows[$0][column] } : nil
    let r = b.columns.indices.contains(column) ? pair.right.map { b.rows[$0][column] } : nil
    return (l, r)
  }
}
