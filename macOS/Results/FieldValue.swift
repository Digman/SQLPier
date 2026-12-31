import Foundation

extension String {
  /// 文件签名由文件入口消费。字段、分块和后续记录开头的 U+FEFF 属于数据。
  init?<Bytes: Collection>(exactBytes bytes: Bytes, encoding: Encoding = .utf8) where Bytes.Element == UInt8 {
    if encoding == .utf8 {
      self.init(decoding: bytes, as: UTF8.self)
      guard utf8.elementsEqual(bytes) else { return nil }
    } else {
      if encoding == .utf16LittleEndian || encoding == .utf16BigEndian {
        guard bytes.count.isMultiple(of: 2) else { return nil }
      }
      self.init(bytes: bytes, encoding: encoding)
    }
  }
}

/// Internal tag retained by sort and filter. A literal "base64:…" string is
/// ordinary text unless the helper marked the cell in this particular page.
struct BinaryCell: CustomStringConvertible {
  let description: String
  var textStorage = false
  var bytes: Data? {
    guard description.hasPrefix("base64:") else { return nil }
    return Data(base64Encoded: String(description.dropFirst(7)))
  }
}

/// 只处理 SHOW COLUMNS 的精确数值类型。不得把浮点显示值或任意编辑文本插入 SQL。
enum MySQLNumber: Equatable {
  case integer(unsigned: Bool)
  case decimal(whole: Int, scale: Int, unsigned: Bool)

  init?(_ type: String) {
    guard type.utf8.count <= 48 else { return nil }
    let parts = type.uppercased().split(separator: " ")
    guard let first = parts.first, parts.count == 1 || (parts.count == 2 && parts[1] == "UNSIGNED")
    else { return nil }
    let spec = FieldSpec(String(first))
    let unsigned = parts.count == 2
    if FieldSpec.integers.contains(spec.base), !spec.length.contains(",") {
      self = .integer(unsigned: unsigned)
    } else if spec.base == "DECIMAL" {
      let args = spec.length.split(separator: ",", omittingEmptySubsequences: false)
      guard args.count == 2, let precision = Int(args[0]), let scale = Int(args[1]),
        (1...65).contains(precision), (0...min(30, precision)).contains(scale) else { return nil }
      self = .decimal(whole: precision - scale, scale: scale, unsigned: unsigned)
    } else { return nil }
  }

  /// 只在判定编辑是否改变存储值时使用。不参与键匹配、并发原值比较或文本列比较。
  func sameDecimal(_ input: FieldValue, _ stored: FieldValue) -> Bool {
    guard case .decimal = self, case .text(let text) = input, text.utf8.count <= 67,
      let original = literal(stored) else { return false }
    // 只在第一个小数点之后去尾零，不允许额外的小数点、舍入或改写 SQL 原文。
    func normalized(_ value: String) -> Substring {
      var digits = value[...]
      if digits.last == "0", let dot = digits.firstIndex(of: ".") {
        while digits.last == "0" { digits.removeLast() }
        if digits.index(before: digits.endIndex) == dot { digits.removeLast() }
      }
      return digits == "-0" ? "0" : digits
    }
    return normalized(text).utf8.elementsEqual(normalized(original).utf8)
  }

  func literal(_ value: FieldValue) -> String? {
    guard case .text(let text) = value, text.utf8.count <= 67 else { return nil }
    switch self {
    case .integer(let unsigned):
      let digits = unsigned ? UInt64(text).map { String($0) } : Int64(text).map { String($0) }
      return digits?.utf8.elementsEqual(text.utf8) == true ? digits : nil
    case .decimal(let whole, let scale, let unsigned):
      // 只允许 ASCII 数字、一个可选的小数点和负号；不经浮点转换，保留满 65 位。
      let negative = text.utf8.first == 45
      let parts = text.utf8.dropFirst(negative ? 1 : 0).split(separator: 46, omittingEmptySubsequences: false)
      guard !(unsigned && negative), (1...2).contains(parts.count),
        parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { (48...57).contains($0) } }),
        parts[0].first == 48 ? parts[0].count == 1 : parts[0].count <= whole,
        parts.count == 1 || parts[1].count <= scale else { return nil }
      return text
    }
  }
}

enum FieldValue: Equatable, Codable {
  case null
  case text(String)
  case binary(Data)
  case encodedText(Data)
  case number(SQLiteNumber)

  init(_ value: Any) {
    if value is NSNull {
      self = .null
    } else if let cell = value as? BinaryCell, let bytes = cell.bytes {
      self = cell.textStorage ? .encodedText(bytes) : .binary(bytes)
    } else if let number = value as? SQLiteNumber {
      self = .number(number)
    } else {
      self = .text(cellText(value))
    }
  }

  var gridValue: Any {
    switch self {
    case .null: return NSNull()
    case .number(let number): return number
    case .text(let text): return text
    case .binary(let bytes): return BinaryCell(description: "base64:" + bytes.base64EncodedString())
    case .encodedText(let bytes):
      return BinaryCell(description: "base64:" + bytes.base64EncodedString(), textStorage: true)
    }
  }

  var data: Data {
    switch self {
    case .null: return Data()
    case .text(let value): return Data(value.utf8)
    case .binary(let value), .encodedText(let value): return value
    case .number(let n): return Data(n.description.utf8)
    }
  }
  var binary: Bool {
    if case .binary = self { return true }
    if case .encodedText = self { return true }
    return false
  }
  var raw: String {
    switch self {
    case .null: return "NULL"
    case .text(let text): return text
    case .binary(let data), .encodedText(let data): return data.base64EncodedString()
    case .number(let n): return n.description
    }
  }
  var readable: String? {
    switch self {
    case .text(let value): return value
    case .binary(let data), .encodedText(let data): return String(exactBytes: data)
    case .number(let n): return n.description
    case .null: return nil
    }
  }

  func literal(lite: Bool) -> String {
    switch self {
    case .null: return "NULL"
    case .number(.real(let number)) where !number.isFinite:
      // 不将非有限值的显示文本当作 SQL 标识符或数字字面量。
      return Self.textLiteral(String(number), lite: lite)
    case .number(let n): return n.description
    case .encodedText(let bytes): return "CAST(X'" + FieldCodec.hex(bytes) + "' AS TEXT)"
    case .binary(let bytes): return "X'" + FieldCodec.hex(bytes) + "'"
    case .text(let value): return Self.textLiteral(value, lite: lite)
    }
  }

  private static func textLiteral(_ value: String, lite: Bool) -> String {
    if value.utf8.contains(0) || (!lite && value.utf8.contains(92)) {
      let hex = FieldCodec.hex(Data(value.utf8))
      return lite ? "CAST(X'\(hex)' AS TEXT)" : "CONVERT(X'\(hex)' USING utf8mb4)"
    }
    return quotedText(value)
  }

  static func quotedText(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "''", options: .literal) + "'"
  }

  var byteCount: Int {
    switch self {
    case .null: return 0
    case .number(let n): return n.description.utf8.count
    case .text(let s): return s.utf8.count
    case .binary(let bytes), .encodedText(let bytes): return bytes.count
    }
  }

  /// Mirrors Batch.cell in the helper. SQLite BLOBs, text with embedded NUL
  /// and invalid UTF-8 need the base64: prefix as well as the encoded payload.
  /// Defaults, triggers and server conversions are unknown until readback.
  func pageBytes(lite: Bool, inlineLimit: Int = .max) -> Int {
    let count = byteCount
    switch self {
    case .number(.real(let number)) where lite:
      // Rust's Display uses plain decimal notation even for 1e100 or 1e-100.
      let parts = String(abs(number)).split(separator: "e")
      guard parts.count == 2, let exponent = Int(parts[1]) else { return count }
      let digits = parts[0].utf8.filter { $0 != 46 }.count
      let length =
        exponent < 0 ? 1 - exponent + digits : exponent + 1 >= digits ? exponent + 1 : digits + 1
      return (number.sign == .minus ? 1 : 0) + length
    case .null, .number: return count
    case .text(let value):
      if count >= inlineLimit { return 0 }
      if !value.utf8.contains(0) { return count }
    case .binary(let bytes), .encodedText(let bytes):
      if count >= inlineLimit { return 0 }
      if !(lite && self.isBlob), !bytes.contains(0), String(data: bytes, encoding: .utf8) != nil {
        return count
      }
    }
    return 7 + 4 * ((count + 2) / 3)
  }

  private var isBlob: Bool {
    if case .binary = self { return true }
    return false
  }

  func literalSize(lite: Bool) -> Int {
    switch self {
    case .null: return 4
    case .number(.real(let number)) where !number.isFinite: return byteCount + 2
    case .number: return byteCount
    case .binary: return 3 + 2 * byteCount
    case .encodedText: return "CAST(X'' AS TEXT)".utf8.count + 2 * byteCount
    case .text(let s):
      if s.utf8.contains(0) || (!lite && s.utf8.contains(92)) {
        let wrapper = lite ? "CAST(X'' AS TEXT)" : "CONVERT(X'' USING utf8mb4)"
        return wrapper.utf8.count + 2 * byteCount
      }
      return 2 + byteCount + s.utf8.reduce(0) { $0 + ($1 == 39 ? 1 : 0) }
    }
  }

  /// Keep a numeric editor change numeric without interpolating user input into SQL.
  func replacing(_ input: FieldValue) -> FieldValue {
    switch (self, input) {
    case (.number(.integer), .text(let text)):
      if let n = Int64(text) { return .number(.integer(n)) }
    case (.number(.real), .text(let text)):
      if let n = Double(text), n.isFinite { return .number(.real(n)) }
    case (.encodedText, .binary(let bytes)): return .encodedText(bytes)
    default: break
    }
    return input
  }

  func predicateSize(_ name: String, lite: Bool, indexed: Bool) -> Int {
    let fixed = predicate(name, lite: lite, indexed: indexed, placeholder: true).utf8.count
    return fixed + (self == .null ? 0 : literalSize(lite: lite) * (!lite && indexed ? 2 : 1))
  }

  /// Equality on a case-insensitive column is insufficient for an optimistic update.
  func predicate(_ name: String, lite: Bool, indexed: Bool, placeholder: Bool = false) -> String {
    let key = SQL.ident(name)
    if self == .null { return key + " IS NULL" }
    let value = placeholder ? "" : literal(lite: lite)
    if lite {
      let storage: String
      switch self {
      case .number(let n): storage = n.storage
      case .binary: storage = "blob"
      default: storage = "text"
      }
      return "\(key) = \(value) COLLATE BINARY AND typeof(\(key)) = '\(storage)'"
    }
    let exact = binary ? key : "CONVERT(\(key) USING utf8mb4)"
    let lookup = indexed ? "\(key) = \(value) AND " : ""
    return lookup + "CAST(\(exact) AS BINARY) = CAST(\(value) AS BINARY)"
  }

  static func == (a: FieldValue, b: FieldValue) -> Bool {
    switch (a, b) {
    case (.null, .null): return true
    case (.binary(let x), .binary(let y)), (.encodedText(let x), .encodedText(let y)): return x == y
    case (.number(let x), .number(let y)): return x == y
    case (.text(let x), .text(let y)): return x.utf8.elementsEqual(y.utf8)
    default: return false
    }
  }
}

/// All row writes use the same indexed lookup, byte-exact originals and an in-statement
/// uniqueness check. A metadata read cannot protect against later index changes.
struct RowMatch {
  let target: String
  let lite: Bool
  let keyCount: Int
  struct Term {
    let name: String
    let value: FieldValue
    let digits: String?

    init(_ name: String, _ value: FieldValue, number: MySQLNumber? = nil) {
      self.name = name
      self.value = value
      digits = number?.literal(value)
    }

    func numericPredicate(indexed: Bool, lookupOnly: Bool) -> String? {
      guard let digits else { return nil }
      let key = SQL.ident(name)
      let lookup = "\(key) = \(digits)"
      if lookupOnly { return lookup }
      // 草稿或写前核验之后列可能变成文本。只对实际写入的行核对一次原始字节，
      // 防止数值比较把 '02'、'2x' 当成 2。查重子查询用索引覆盖更宽的候选集。
      let exact = "CAST(\(key) AS BINARY) = '\(digits)'"
      return indexed ? lookup + " AND " + exact : exact
    }
  }
  let terms: [Term]

  private func unique(_ key: String) -> String {
    if lite { return "(SELECT COUNT(*) FROM \(target) WHERE \(key)) = 1" }
    // The aggregate prevents MySQL from merging the derived table into the UPDATE.
    return "(SELECT n FROM (SELECT COUNT(*) AS n FROM \(target) WHERE \(key)) AS sqlpier_key) = 1"
  }

  // Group wide SQLite predicates to keep both WHERE and its COUNT subquery below
  // SQLite's expression depth of 1000, even at 2000 columns and 100 OR branches.
  private static let group = 64
  private func separators(_ count: Int) -> Int {
    let groups = lite && count > Self.group ? (count + Self.group - 1) / Self.group : 0
    return max(0, count - 1) * 5 + 2 * groups
  }

  private func size(_ term: Term, indexed: Bool, lookupOnly: Bool = false) -> Int {
    if !lite, let sql = term.numericPredicate(indexed: indexed, lookupOnly: lookupOnly) { return sql.utf8.count }
    return term.value.predicateSize(term.name, lite: lite, indexed: indexed)
  }

  var keySize: Int {
    terms.prefix(keyCount).reduce(separators(keyCount)) { $0 + size($1, indexed: true) }
  }

  func fits(bytes: Int) -> Bool {
    guard keyCount > 0, keyCount <= terms.count else { return false }
    var remaining = bytes - separators(keyCount) * 2 - 5 - unique("").utf8.count
    if keyCount < terms.count { remaining -= 5 + separators(terms.count - keyCount) }
    for (i, term) in terms.enumerated() {
      let length = size(term, indexed: i < keyCount)
      remaining -= length
      if i < keyCount {
        remaining -= term.digits == nil ? length : size(term, indexed: true, lookupOnly: true)
      }
      if remaining < 0 { return false }
    }
    return remaining >= 0
  }

  static func conjunction(_ parts: [String], lite: Bool) -> String {
    guard lite, parts.count > group else { return parts.joined(separator: " AND ") }
    return stride(from: 0, to: parts.count, by: group).map {
      "(" + parts[$0...].prefix(group).joined(separator: " AND ") + ")"
    }.joined(separator: " AND ")
  }

  private func predicates(_ range: Range<Int>, indexed: Bool, lookupOnly: Bool = false) -> String {
    Self.conjunction(terms[range].map { term in
      if !lite, let sql = term.numericPredicate(indexed: indexed, lookupOnly: lookupOnly) { return sql }
      return term.value.predicate(term.name, lite: lite, indexed: indexed)
    }, lite: lite)
  }

  var key: String { predicates(0..<keyCount, indexed: true) }

  var sql: String {
    let lookup = key
    var predicate = lookup
    if keyCount < terms.count {
      predicate += " AND " + predicates(keyCount..<terms.count, indexed: false)
    }
    let numeric = !lite && terms.prefix(keyCount).contains { $0.digits != nil }
    let candidates = numeric ? predicates(0..<keyCount, indexed: true, lookupOnly: true) : lookup
    return predicate + " AND " + unique(candidates)
  }
}

/// Captured only for results generated by opening an editable base table.
/// All key components and the old value must still match at execution.
struct FieldEdit {
  let target: String
  let column: String
  let lite: Bool
  let original: FieldValue
  let keys: [(String, FieldValue)]
  let nullable: Bool
  let type: FieldIcon
  var otherBytes = 0
  var inlineLimit = Int.max
  var number: MySQLNumber?
  var keyNumbers: [MySQLNumber?] = []

  private var match: RowMatch {
    var terms = keys.enumerated().map { i, key in
      RowMatch.Term(key.0, key.1, number: keyNumbers.indices.contains(i) ? keyNumbers[i] : nil)
    }
    if !keys.contains(where: { SQL.sameName($0.0, column) }) {
      terms.append(.init(column, original, number: number))
    }
    return RowMatch(target: target, lite: lite, keyCount: keys.count, terms: terms)
  }
  private var start: String { "UPDATE \(target)\nSET \(SQL.ident(column)) = " }
  private var clause: String { "\nWHERE " }

  func fitsPage(_ value: FieldValue) -> Bool {
    otherBytes + value.pageBytes(lite: lite, inlineLimit: inlineLimit) <= FieldCodec.rowLimit
  }

  func fits(_ value: FieldValue) -> Bool {
    guard value.byteCount <= FieldCodec.fileLimit, fitsPage(value) else { return false }
    // 网格草稿只暂存输入，最终由整行计划核算键和 SQL 长度。
    if keys.isEmpty { return value.literalSize(lite: lite) <= RowBudget.bytes }
    return plan(value) != nil
  }

  private func plan(_ value: FieldValue) -> (match: RowMatch, digits: String?)? {
    let digits = number?.literal(value)
    let literalBytes = digits?.utf8.count ?? value.literalSize(lite: lite)
    let overhead = start.utf8.count + literalBytes + clause.utf8.count + 1
    let check = match
    return check.fits(bytes: RowBudget.bytes - overhead) ? (check, digits) : nil
  }

  func statement(_ input: FieldValue) -> String? {
    let value = original.replacing(input)
    guard value != original, !keys.isEmpty, nullable || value != .null,
      !keys.contains(where: { $0.1 == .null }), value.byteCount <= FieldCodec.fileLimit, fitsPage(value),
      number?.sameDecimal(value, original) != true, let plan = plan(value) else { return nil }
    if type == .json && value != .null && !FieldCodec.validJSON(value.data) { return nil }
    return start + (plan.digits ?? value.literal(lite: lite)) + clause + plan.match.sql + ";"
  }
}

enum FieldCodec {
  static let hexPage = 16 * 1024
  static let pageThreshold = 4 << 20
  static let fileLimit = RowBudget.bytes
  static let rowLimit = 4 << 20
  private static let digits = Array("0123456789ABCDEF".utf8)

  static func hex(_ bytes: Data) -> String {
    var text = [UInt8]()
    text.reserveCapacity(bytes.count * 2)
    for b in bytes {
      text.append(digits[Int(b >> 4)])
      text.append(digits[Int(b & 15)])
    }
    return String(decoding: text, as: UTF8.self)
  }

  static func dump(_ data: Data, page: Int, base: Int = 0) -> String {
    guard page >= 0, page <= data.count / hexPage else { return "" }
    let start = page * hexPage
    let end = min(data.count, start + hexPage)
    var text = [UInt8]()
    text.reserveCapacity((end - start) * 5)
    for offset in stride(from: start, to: end, by: 16) {
      if offset != start { text.append(10) }
      for bits in stride(from: 28, through: 0, by: -4) {
        text.append(digits[((base + offset) >> bits) & 15])
      }
      text += [32, 32]
      for i in 0..<16 {
        if i == 8 { text.append(32) }
        if offset + i < end {
          let b = data[data.startIndex + offset + i]
          text.append(digits[Int(b >> 4)])
          text.append(digits[Int(b & 15)])
          text.append(32)
        } else {
          text += [32, 32, 32]
        }
      }
      text.append(32)
      for i in offset..<min(offset + 16, end) {
        let b = data[data.startIndex + i]
        text.append((32...126).contains(b) ? b : 46)
      }
    }
    return String(decoding: text, as: UTF8.self)
  }

  static func validJSON(_ data: Data) -> Bool {
    (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil
  }

  /// Validate once, then copy tokens verbatim. Serializing a Foundation
  /// dictionary would reorder keys, discard duplicates and round numbers.
  static func json(_ data: Data, pretty: Bool = true) -> String? {
    guard validJSON(data), String(data: data, encoding: .utf8) != nil else { return nil }
    var output = [UInt8]()
    var quoted = false
    var escaped = false
    var depth = 0
    var previous: UInt8 = 0
    func newline() {
      if pretty {
        output.append(10)
        output += repeatElement(32, count: depth * 2)
      }
    }
    for b in data {
      if output.count > 8 << 20 { return nil }
      if quoted {
        output.append(b)
        if escaped {
          escaped = false
        } else if b == 92 {
          escaped = true
        } else if b == 34 {
          quoted = false
          previous = b
        }
        continue
      }
      if b == 32 || b == 10 || b == 13 || b == 9 { continue }
      if b == 125 || b == 93 {
        guard depth > 0, previous != 44 else { return nil }
        depth -= 1
        if previous != 123 && previous != 91 { newline() }
      } else if previous == 123 || previous == 91 || previous == 44 {
        newline()
      }
      output.append(b)
      if b == 34 {
        quoted = true
      } else if b == 123 || b == 91 {
        depth += 1
      } else if b == 58 && pretty {
        output.append(32)
      }
      previous = b
    }
    guard depth == 0, !quoted else { return nil }
    return String(decoding: output, as: UTF8.self)
  }

  /// 只解码一层可显示的 Unicode 转义，保留 JSON 引号、反斜杠和不可见控制符的原文。
  static func decodeUnicode(_ text: String) -> String {
    guard text.utf8.contains(92) else { return text }
    let bytes = Array(text.utf8)
    func unit(at start: Int) -> UInt16? {
      guard start + 6 <= bytes.count, bytes[start] == 92, bytes[start + 1] == 117 else { return nil }
      var value: UInt16 = 0
      for byte in bytes[(start + 2)..<(start + 6)] {
        let digit: UInt8
        switch byte {
        case 48...57: digit = byte - 48
        case 65...70: digit = byte - 55
        case 97...102: digit = byte - 87
        default: return nil
        }
        value = (value << 4) | UInt16(digit)
      }
      return value
    }

    var output = [UInt8]()
    var start = 0, i = 0
    while i < bytes.count {
      guard bytes[i] == 92 else { i += 1; continue }
      // 连续两个反斜杠表示字面量，第二个不能再次作为转义起点。
      guard let first = unit(at: i) else { i += 2; continue }
      let offset = i
      i += 6
      var code = UInt32(first)
      if UTF16.isLeadSurrogate(first), let last = unit(at: i), UTF16.isTrailSurrogate(last) {
        code = CFStringGetLongCharacterForSurrogatePair(first, last)
        i += 6
      }
      guard let scalar = Unicode.Scalar(code), scalar != "\"", scalar != "\\",
        !scalar.properties.isBidiControl, scalar.properties.generalCategory != .control,
        code != 0x2028, code != 0x2029, code != 0xFEFF else { continue }
      output += bytes[start..<offset]
      output += scalar.utf8
      start = i
    }
    guard start > 0 else { return text }
    output += bytes[start...]
    return String(decoding: output, as: UTF8.self)
  }

  static func timestamp(_ text: String) -> String? {
    guard var number = Double(text), number.isFinite, abs(number) < 1e15 else { return nil }
    if abs(number) > 1e11 { number /= 1000 }
    let format = ISO8601DateFormatter()
    format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return format.string(from: Date(timeIntervalSince1970: number))
  }

  static func load(_ url: URL, asBinary: Bool) throws -> FieldValue {
    let data = try TransferFile(url).smallData(maxBytes: fileLimit, sizeError: "field.limit")
    if asBinary { return .binary(data) }
    guard let value = String(exactBytes: data) else { throw PierError(L("field.utf8")) }
    return .text(value)
  }
}
/// Unix values are ambiguous with IDs. Infer them only for time-like column names.
/// The field editor's explicit conversion remains available for all other names.
struct CellTimestamp {
  let milliseconds: Bool
  let local: String
  let utc: String?

  init?(_ raw: String, column: String, zone: TimeZone, now: Date = Date()) {
    guard raw.utf8.count <= 14 else { return nil }
    let digits = raw.first == "-" ? raw.dropFirst() : raw[...]
    let count = digits.utf8.count
    guard count == 10 || count == 13, digits.first != "0",
      digits.utf8.allSatisfy({ (48...57).contains($0) }),
      let value = Int64(raw), Self.matches(column)
    else { return nil }
    milliseconds = count == 13
    let date = Date(timeIntervalSince1970: Double(value) / (milliseconds ? 1000 : 1))
    guard abs(date.timeIntervalSince(now)) < 100 * 365.25 * 86400 else { return nil }

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = milliseconds ? "yyyy-MM-dd HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss"
    formatter.timeZone = zone
    let offset = zone.secondsFromGMT(for: date)
    local = formatter.string(from: date) + "  " + Self.offset(offset)
    if offset == 0 {
      utc = nil
    } else {
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      utc = formatter.string(from: date) + "  UTC"
    }
  }

  static func offset(_ seconds: Int) -> String {
    guard seconds != 0 else { return "UTC" }
    return (seconds < 0 ? "UTC-" : "UTC+")
      + String(format: "%02d:%02d", abs(seconds) / 3600, abs(seconds) / 60 % 60)
  }

  private static func matches(_ column: String) -> Bool {
    var name = column.trimmingCharacters(in: .whitespacesAndNewlines)
    if let suffix = ["_milliseconds", "_seconds", "_ms", "_sec", "_s", "Millis", "Ms"]
      .first(where: { name.hasSuffix($0) }) {
      name.removeLast(suffix.count)
    }
    if ["Time", "Timestamp", "At", "Epoch", "时间", "时间戳"].contains(where: name.hasSuffix) {
      return true
    }
    let token = name.lowercased().split { !$0.isLetter && !$0.isNumber }.last
    switch token {
    case "time", "timestamp", "epoch", "ts", "at", "ctime", "mtime", "atime", "utime",
      "createtime", "updatetime", "createdat", "updatedat", "deletedat", "unixtime":
      return true
    default: return false
    }
  }
}
