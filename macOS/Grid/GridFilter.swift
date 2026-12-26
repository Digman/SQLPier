import Foundation

/// Local ordering only. The helper returns most MySQL values as text, so
/// never use this ordering to generate a server predicate or a row key.
private struct PageKey {
  let value: FieldValue
  let numeric: Double?
  let rank: Int
  private let folded: [UInt8]

  init(_ value: FieldValue) {
    self.value = value
    var scalar: Double?
    switch value {
    case .null: rank = 0
    case .number:
      rank = 1
      scalar = Double(value.raw)
    case .text(let s):
      scalar = Double(s)
      // Swift 额外接受 0x…p…，后台只接受十进制数字文本。
      rank = scalar?.isFinite == true && !s.utf8.contains(120) && !s.utf8.contains(88) ? 2 : 3
    case .encodedText: rank = 4
    case .binary: rank = 5
    }
    numeric = scalar
    folded = rank == 3 ? value.raw.uppercased().utf8.map { (65...90).contains($0) ? $0 + 32 : $0 } : []
  }

  func compare(_ other: Self) -> ComparisonResult {
    if rank != other.rank { return rank < other.rank ? .orderedAscending : .orderedDescending }
    if rank == 0 { return .orderedSame }
    if value.binary {
      if value.data == other.value.data { return .orderedSame }
      return value.data.lexicographicallyPrecedes(other.value.data)
        ? .orderedAscending : .orderedDescending
    }
    if rank <= 2, let lhs = numeric, let rhs = other.numeric, lhs != rhs {
      return lhs < rhs ? .orderedAscending : .orderedDescending
    }
    let a = value.raw
    let b = other.value.raw
    if a.utf8.elementsEqual(b.utf8) { return .orderedSame }
    if rank <= 2 {
      let order = Self.decimalOrder(a, b)
      if order != .orderedSame || rank == 1 { return order }
    }
    if rank == 3 {
      let order = Self.natural(folded[...], other.folded[...])
      if order != .orderedSame { return order }
    }
    return a.utf8.lexicographicallyPrecedes(b.utf8) ? .orderedAscending : .orderedDescending
  }

  /// 与后台 projection::sort::natural 一致。数字段按有效长度与字节比较，不转换为有限位数的整数。
  private static func natural(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> ComparisonResult {
    var left = a, right = b
    let digit = { (c: UInt8) in (48...57).contains(c) }
    while let x = left.first, let y = right.first {
      if digit(x) && digit(y) {
        let l = left.prefix(while: digit), r = right.prefix(while: digit)
        let lhs = l.drop(while: { $0 == 48 }), rhs = r.drop(while: { $0 == 48 })
        if lhs.count != rhs.count { return lhs.count < rhs.count ? .orderedAscending : .orderedDescending }
        if !lhs.elementsEqual(rhs) { return lhs.lexicographicallyPrecedes(rhs) ? .orderedAscending : .orderedDescending }
        left = left.dropFirst(l.count)
        right = right.dropFirst(r.count)
      } else {
        if x != y { return x < y ? .orderedAscending : .orderedDescending }
        left = left.dropFirst()
        right = right.dropFirst()
      }
    }
    if left.isEmpty && right.isEmpty { return .orderedSame }
    return left.isEmpty ? .orderedAscending : .orderedDescending
  }
  /// 仅在 Double 相等时按十进制原文消除舍入误差，与 projection::sort::exact 一致。
  private static func decimalOrder(_ a: String, _ b: String) -> ComparisonResult {
    func parts(_ text: String) -> (sign: Int, power: Int, digits: ArraySlice<UInt8>) {
      let body = text.drop { $0 == "-" || $0 == "+" }
      let mantissa = body.prefix { $0 != "e" && $0 != "E" }
      var digits = mantissa.utf8.filter { $0 != 46 }[...]
      while digits.first == 48 { digits.removeFirst() }
      guard !digits.isEmpty else { return (0, 0, []) }
      while digits.last == 48 { digits.removeLast() }
      let exponent = mantissa.endIndex == body.endIndex ? 0 : Int(body[mantissa.endIndex...].dropFirst()) ?? Int.min
      let places = mantissa.utf8.prefix { $0 != 46 }.count - digits.startIndex
      let (power, overflow) = exponent.addingReportingOverflow(places)
      return (text.first == "-" ? -1 : 1, overflow ? (places < 0 ? .min : .max) : power, digits)
    }
    let lhs = parts(a), rhs = parts(b)
    if lhs.sign != rhs.sign { return lhs.sign < rhs.sign ? .orderedAscending : .orderedDescending }
    if lhs.power == rhs.power && lhs.digits == rhs.digits { return .orderedSame }
    let smaller = lhs.power == rhs.power ? lhs.digits.lexicographicallyPrecedes(rhs.digits) : lhs.power < rhs.power
    return smaller == (lhs.sign > 0) ? .orderedAscending : .orderedDescending
  }
}

enum RowCondition: String, CaseIterable {
  case equal = "grid.eq"
  case different = "grid.ne"
  case less = "grid.lt"
  case greater = "grid.gt"
  case atMost = "grid.le"
  case atLeast = "grid.ge"
  case prefix = "grid.prefix"
  case suffix = "grid.suffix"
  case contains = "grid.contains"
  case isNull = "grid.isNull"
  case notNull = "grid.notNull"
  case empty = "grid.empty"
  case notEmpty = "grid.notEmpty"

  var usesValue: Bool {
    switch self {
    case .isNull, .notNull, .empty, .notEmpty: return false
    default: return true
    }
  }
  func available(_ value: FieldValue) -> Bool {
    switch self {
    case .prefix, .suffix, .contains:
      if case .text(let text) = value { return !text.isEmpty }
      return false
    default: return !usesValue || value != .null
    }
  }
}

struct ColumnFilter {
  let column: Int
  let name: String
  let condition: RowCondition
  private let reference: PageKey
  var operand: FieldValue { reference.value }

  init(column: Int, name: String, condition: RowCondition, value: FieldValue) {
    self.column = column
    self.name = name
    self.condition = condition
    self.reference = PageKey(condition.usesValue ? value : .null)
  }
  static func sample(_ value: FieldValue) -> String {
    if value.binary {
      return "0x" + FieldCodec.hex(value.data.prefix(12)) + (value.byteCount > 12 ? "…" : "")
    }
    let s = value.raw
    if s.isEmpty { return "''" }
    let clipped = String(s.prefix(32))
    return clipped.components(separatedBy: .controlCharacters).joined(separator: " ")
      + (s.utf8.count > clipped.utf8.count ? "…" : "")
  }
  var label: String {
    let base = name + " " + L(condition.rawValue)
    return condition.usesValue ? base + " " + Self.sample(reference.value) : base
  }
  func matches(_ row: [Any]) -> Bool {
    guard row.indices.contains(column), !(row[column] is DeferredCell) else { return false }
    let value = FieldValue(row[column])
    switch condition {
    case .isNull: return value == .null
    case .notNull: return value != .null
    case .empty: return value != .null && value.byteCount == 0
    case .notEmpty: return value.byteCount != 0
    case .prefix, .suffix, .contains:
      guard case .text(let string) = value, case .text(let needle) = reference.value else {
        return false
      }
      switch condition {
      case .prefix: return string.range(of: needle, options: [.anchored, .literal]) != nil
      case .suffix:
        return string.range(of: needle, options: [.anchored, .backwards, .literal]) != nil
      default: return string.range(of: needle, options: .literal) != nil
      }
    default:
      guard value != .null, reference.value != .null else { return false }
      let order = PageKey(value).compare(reference)
      switch condition {
      case .equal: return order == .orderedSame
      case .different: return order != .orderedSame
      case .less: return order == .orderedAscending
      case .greater: return order == .orderedDescending
      case .atMost: return order != .orderedDescending
      case .atLeast: return order != .orderedAscending
      default: return false
      }
    }
  }

  static func loaded(_ column: Int, rows: Cells) -> Bool {
    rows.allSatisfy { $0.indices.contains(column) && !($0[column] is DeferredCell) }
  }

  /// Keep the same locale-independent Unicode expansion as the result cache.
  static func includes(_ row: [Any], uppercaseSearch: String, condition: ColumnFilter?) -> Bool {
    guard condition?.matches(row) != false else { return false }
    return uppercaseSearch.isEmpty
      || row.contains {
        !($0 is DeferredCell)
          && cellText($0).uppercased().range(of: uppercaseSearch, options: .literal) != nil
      }
  }

  static func page(
    _ rows: Cells, search: String, condition: ColumnFilter?, order: Int?, ascending: Bool
  ) -> Cells {
    var filtered = rows
    if condition != nil || !search.isEmpty {
      let uppercaseSearch = search.uppercased()
      filtered = rows.filter { includes($0, uppercaseSearch: uppercaseSearch, condition: condition) }
    }
    guard let order, loaded(order, rows: rows) else { return filtered }
    let keys = filtered.map { PageKey(FieldValue($0[order])) }
    let expected: ComparisonResult = ascending ? .orderedAscending : .orderedDescending
    return filtered.indices.sorted { keys[$0].compare(keys[$1]) == expected }.map { filtered[$0] }
  }
}
