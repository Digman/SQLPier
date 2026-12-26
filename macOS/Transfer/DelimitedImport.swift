import Foundation

enum FileEncoding: String, CaseIterable {
  case auto
  case utf8 = "UTF-8"
  case little = "UTF-16 LE"
  case big = "UTF-16 BE"
  case gb = "GB18030"
  case big5 = "Big5"
  case western = "ISO Latin 1"

  var title: String { self == .auto ? L("file.detect") : rawValue }
  var encoding: String.Encoding {
    switch self {
    case .utf8, .auto: return .utf8
    case .little: return .utf16LittleEndian
    case .big: return .utf16BigEndian
    case .western: return .isoLatin1
    case .gb, .big5:
      let cf: CFStringEncodings = self == .gb ? .GB_18030_2000 : .big5
      return String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cf.rawValue)))
    }
  }

  /// Consume a matching byte order mark only at the start of the file.
  func header<Bytes: Collection>(in data: Bytes) -> (format: Self, length: Int)
    where Bytes.Element == UInt8
  {
    for (bom, encoding): ([UInt8], FileEncoding) in [
      ([0xef, 0xbb, 0xbf], .utf8), ([0xff, 0xfe], .little), ([0xfe, 0xff], .big),
    ] where data.starts(with: bom) && (self == .auto || self == encoding) {
      return (encoding, bom.count)
    }
    return (self, 0)
  }

  func decode(_ data: Data) throws -> String {
    let (format, offset) = header(in: data)
    return try format.decodeContent(data.dropFirst(offset))
  }

  func decodeContent<Bytes: Collection>(_ bytes: Bytes) throws -> String where Bytes.Element == UInt8 {
    guard let text = String(exactBytes: bytes, encoding: encoding),
      !(self == .auto && text.utf8.contains(0))
    else { throw PierError(L("file.encodingError")) }
    return text
  }
}

struct RecordWidthError: LocalizedError, Equatable {
  let record: Int, found: Int, expected: Int

  var errorDescription: String? {
    L("file.width", ["n": String(record), "found": String(found), "expected": String(expected)])
  }
}

struct DelimitedImport {
  struct Options {
    var delimiter = FileDelimiter.comma
    var encoding = FileEncoding.auto
    var header = true
    var skip = 0
    var quote: UInt8? = 34
    var nullToken: String? = "\\N"
  }
  enum Policy: CaseIterable {
    case insert, ignore, replace
    func title(lite: Bool) -> String {
      switch self {
      case .insert: return "INSERT"
      case .ignore: return lite ? "INSERT OR IGNORE" : "INSERT IGNORE"
      case .replace: return "REPLACE"
      }
    }
  }
  struct Column {
    let name: String, type: String
    init?(_ row: [Any], lite: Bool) {
      guard row.count >= 5, let name = row[0] as? String, !name.isEmpty,
        let rule = FieldRule(row, primary: cellText(row[3]) == "PRI", lite: lite), !rule.generated
      else { return nil }
      self.name = name
      type = cellText(row[1])
    }
  }

  let names: [String]
  let rows: [[String?]]
  let hasHeader: Bool
  private let headers: [String?]

  init(data: Data, options: Options) throws {
    let text = try options.encoding.decode(data)
    let records = try SQL.csv(
      text, delimiter: UInt8(options.delimiter.rawValue),
      quote: options.quote, nullToken: options.nullToken, cellLimit: 1_000_000, stripBOM: false)
    try self.init(records: records, options: options)
  }

  init(records: [[String?]], options: Options) throws {
    guard options.skip >= 0, records.indices.contains(options.skip) else {
      throw PierError(L("file.noRows"))
    }
    let first = records[options.skip]
    let data = records.dropFirst(options.skip + (options.header ? 1 : 0))
    guard !first.isEmpty, !data.isEmpty else { throw PierError(L("file.noRows")) }
    if let index = data.firstIndex(where: { $0.count != first.count }) {
      throw RecordWidthError(record: index + 1, found: data[index].count, expected: first.count)
    }
    rows = Array(data)
    hasHeader = options.header
    headers = options.header ? first : []
    names = first.indices.map { i in
      if options.header, let name = first[i], !name.isEmpty { return name }
      return L("file.sourceColumn", ["n": String(i + 1)])
    }
  }

  init(structured: StructuredRows) {
    names = structured.names
    rows = structured.rows
    hasHeader = true
    headers = structured.names.map(Optional.some)
  }

  func replacingRows(_ records: [[String?]]) throws -> Self {
    guard !records.isEmpty, records.allSatisfy({ $0.count == names.count }) else {
      throw PierError(L("file.stale"))
    }
    return Self(copying: self, records: records)
  }
  private init(copying source: Self, records: [[String?]]) {
    names = source.names
    rows = records
    hasHeader = source.hasHeader
    headers = source.headers
  }

  /// Preserve physical positions even where a generated column cannot be assigned.
  static func schema(_ fields: Cells, lite: Bool) throws -> (columns: [Column], slots: [Int?]) {
    var columns = [Column]()
    var slots = [Int?]()
    for row in fields {
      if let column = Column(row, lite: lite) {
        slots.append(columns.count)
        columns.append(column)
      } else if let rule = FieldRule(row, primary: false, lite: lite), rule.generated {
        slots.append(nil)
      } else {
        throw PierError(L("ui.invalid_result"))
      }
    }
    return (columns, slots)
  }

  /// Do not silently fall back to positional mapping for an unmatched header.
  /// Generated columns are excluded when the table metadata is decoded.
  func mapping(to columns: [Column], byName: Bool, slots: [Int?] = []) -> [Int?] {
    guard byName && hasHeader else {
      if names.count == slots.count { return slots }
      if byName && (!slots.isEmpty && slots.count != columns.count || names.count != columns.count)
      {
        return Array(repeating: nil, count: names.count)
      }
      return names.indices.map { columns.indices.contains($0) ? $0 : nil }
    }
    // 保留不区分大小写的匹配，但不能合并数据库允许同时存在的不同 UTF-8 拼写。
    let lookup = Dictionary(grouping: columns.indices) { Data(columns[$0].name.lowercased().utf8) }
    return headers.map { input in
      guard let name = input, !name.isEmpty else { return nil }
      let candidates = lookup[Data(name.lowercased().utf8)] ?? []
      return candidates.count == 1 ? candidates[0] : nil
    }
  }

  func matched(_ mapping: [Int?], columns: [Column]) throws -> [Int] {
    guard mapping.count == names.count else { throw PierError(L("ui.invalid_result")) }
    let used = mapping.compactMap { $0 }
    guard !used.isEmpty, used.allSatisfy(columns.indices.contains) else {
      throw PierError(L("file.noMapping"))
    }
    guard Set(used).count == used.count else { throw PierError(L("file.duplicateMapping")) }
    return mapping.indices.filter { mapping[$0] != nil }
  }

  /// Return an editable draft only. The target table and every mapped name
  /// come from the selected database. Values are always literals.
  func sql(
    table: String, database: String, lite: Bool, columns: [Column], mapping: [Int?],
    policy: Policy, progress: Progress? = nil
  ) throws -> String {
    guard !table.isEmpty, !table.utf8.contains(0) else { throw PierError(L("file.noTable")) }
    let indexes = try matched(mapping, columns: columns)
    let fields = indexes.compactMap { mapping[$0] }.map { SQL.ident(columns[$0].name) }
    var sql =
      policy.title(lite: lite) + " INTO " + SQL.qualified(database, table)
      + " (" + fields.joined(separator: ", ") + ") VALUES\n"
    for (i, row) in rows.enumerated() {
      if progress?.isCancelled == true { throw CancellationError() }
      if i > 0 { sql += ",\n" }
      sql += "("
      for (n, index) in indexes.enumerated() {
        if n > 0 { sql += ", " }
        let field = row[index].map(FieldValue.text) ?? .null
        guard sql.utf8.count + field.literalSize(lite: lite) + 2 <= 8 << 20 else {
          throw PierError(L("file.tooMuchSQL"))
        }
        sql += field.literal(lite: lite)
      }
      sql += ")"
    }
    return sql + ";"
  }
}
