import Foundation

struct CharacterOptions: Equatable {
  var charset = ""
  var collation = ""
  var inherit: Bool { charset.isEmpty && collation.isEmpty }
  func sql(using server: MySQLCatalog?, defaultForTable: Bool = false) throws -> String {
    if inherit { return "" }
    guard let server, server.supports(self) else { throw PierError(L("options.invalidEncoding")) }
    let prefix = defaultForTable ? "DEFAULT " : ""
    return prefix + "CHARACTER SET " + charset + (collation.isEmpty ? "" : " COLLATE " + collation)
  }
}

/// Loaded on demand only for the database displayed by the DDL editor.
/// Server-supplied identifiers are restricted to safe metadata tokens even
/// though they are presented in non-editable popup buttons.
struct MySQLCatalog {
  private(set) var engines = [String]()
  private(set) var engine = ""
  private(set) var database = CharacterOptions()
  private(set) var defaults = [String: String]()
  private(set) var collations = [String: [String]]()
  var charsets: [String] { collations.keys.sorted() }

  static func query(_ database: String) -> String {
    let db = SQL.literal(database, lite: false)
    return """
      SELECT 'encoding',CHARACTER_SET_NAME,COLLATION_NAME,IS_DEFAULT
        FROM information_schema.COLLATIONS WHERE CHARACTER_SET_NAME IS NOT NULL
      UNION ALL SELECT 'engine',ENGINE,SUPPORT,NULL
        FROM information_schema.ENGINES WHERE SUPPORT IN ('DEFAULT','YES')
      UNION ALL SELECT 'database',DEFAULT_CHARACTER_SET_NAME,DEFAULT_COLLATION_NAME,NULL
        FROM information_schema.SCHEMATA WHERE SCHEMA_NAME=\(db)
      """
  }
  static func token(_ name: String) -> Bool {
    !name.isEmpty && name.utf8.count <= 64
      && name.utf8.allSatisfy {
        65...90 ~= $0 || 97...122 ~= $0 || 48...57 ~= $0 || $0 == 95
      }
  }
  init(rows: Cells) throws {
    var grouped = [String: Set<String>]()
    for row in rows {
      guard row.count == 4, let kind = row[0] as? String, let a = row[1] as? String,
        let b = row[2] as? String, Self.token(a), Self.token(b)
      else { continue }
      switch kind {
      case "engine":
        guard ["YES", "DEFAULT"].contains(b.uppercased()) else { continue }
        engines.append(a)
        if b.uppercased() == "DEFAULT" { engine = a }
      case "encoding":
        let cs = a.lowercased()
        let coll = b.lowercased()
        if cs == "binary" { continue }
        grouped[cs, default: []].insert(coll)
        if cellText(row[3]).uppercased() == "YES" { defaults[cs] = coll }
      case "database":
        database = CharacterOptions(charset: a.lowercased(), collation: b.lowercased())
      default: break
      }
    }
    engines.sort { $0.lowercased() < $1.lowercased() }
    collations = grouped.mapValues { $0.sorted() }
    guard !collations.isEmpty && !engines.isEmpty else { throw PierError(L("options.missing")) }
  }
  func supports(_ pair: CharacterOptions) -> Bool {
    guard let list = collations[pair.charset] else { return false }
    return pair.collation.isEmpty || list.contains(pair.collation)
  }
  func charset(for collation: String) -> String? {
    collations.first { $0.value.contains(collation.lowercased()) }?.key
  }
}

struct TableOptions: Equatable {
  var engine = ""
  var encoding = CharacterOptions()
  var comment = ""
  var format = ""
  var nextID = ""
  var minimum = "", maximum = "", average = ""
  var checksum = "", delayed = ""

  static func query(_ shape: TableShape) -> String {
    let db = SQL.literal(shape.database, lite: false)
    let table = SQL.literal(shape.table, lite: false)
    return """
      SELECT t.ENGINE, c.CHARACTER_SET_NAME, t.TABLE_COLLATION, t.ROW_FORMAT,
             t.AUTO_INCREMENT, t.TABLE_COMMENT, t.CREATE_OPTIONS
      FROM information_schema.TABLES t
      LEFT JOIN information_schema.COLLATIONS c ON c.COLLATION_NAME=t.TABLE_COLLATION
      WHERE t.TABLE_SCHEMA=\(db) AND t.TABLE_NAME=\(table) AND t.TABLE_TYPE='BASE TABLE'
      """
  }
  static func existing(_ data: Cells, server: MySQLCatalog) throws -> Self {
    guard data.count == 1, let row = data.first, row.count == 7, let engine = row[0] as? String,
      let rule = row[2] as? String, let format = row[3] as? String, let comment = row[5] as? String
    else { throw PierError(L("options.missingTable")) }
    let name = ((row[1] as? String) ?? server.charset(for: rule) ?? "").lowercased()
    let pair = CharacterOptions(charset: name, collation: rule.lowercased())
    guard server.supports(pair), server.engines.contains(engine), MySQLCatalog.token(format)
    else { throw PierError(L("options.missingTable")) }
    var state = Self(
      engine: engine, encoding: pair, comment: comment, format: format.uppercased(),
      nextID: row[4] is NSNull ? "" : cellText(row[4]))
    for item in (row[6] as? String ?? "").split(whereSeparator: \.isWhitespace) {
      let kv = item.split(separator: "=", maxSplits: 1)
      guard kv.count == 2 else { continue }
      let value = String(kv[1])
      switch kv[0].lowercased() {
      case "avg_row_length": state.average = value
      case "min_rows": state.minimum = value
      case "max_rows": state.maximum = value
      case "checksum": state.checksum = value
      case "delay_key_write": state.delayed = value
      default: break
      }
    }
    return state
  }
  static func formats(for engine: String) -> [String] {
    switch engine.uppercased() {
    case "INNODB": return ["DYNAMIC", "COMPACT", "REDUNDANT", "COMPRESSED"]
    case "MYISAM": return ["DYNAMIC", "FIXED"]
    case "ARIA": return ["PAGE", "DYNAMIC", "FIXED"]
    default: return []
    }
  }
  /// Only changed options are emitted for ALTER. Keeping the table default
  /// and converting existing character columns are separate operations.
  func clauses(server: MySQLCatalog?, original: Self? = nil, convert: Bool = false) throws
    -> [String]
  {
    let old = original ?? Self()
    var sql = [String]()
    if engine != old.engine {
      guard server?.engines.contains(engine) == true else {
        throw PierError(L("options.badEngine"))
      }
      sql.append("ENGINE=" + engine)
    }
    if convert {
      guard original != nil, !encoding.inherit else {
        throw PierError(L("options.invalidEncoding"))
      }
      sql.append("CONVERT TO " + (try encoding.sql(using: server)))
    } else if encoding != old.encoding {
      guard !encoding.inherit else { throw PierError(L("options.invalidEncoding")) }
      sql.append(try encoding.sql(using: server, defaultForTable: true))
    }
    if format != old.format {
      let effective = engine.isEmpty ? server?.engine ?? "" : engine
      guard format.isEmpty || Self.formats(for: effective).contains(format) else {
        throw PierError(L("options.badFormat"))
      }
      sql.append("ROW_FORMAT=" + (format.isEmpty ? "DEFAULT" : format))
    }
    if comment.utf8.elementsEqual(old.comment.utf8) == false {
      guard comment.unicodeScalars.count <= 2048 else { throw PierError(L("options.badComment")) }
      sql.append("COMMENT=" + (try ColumnDraft.literal(comment, lite: false)))
    }
    let numbers: [(String, String, String)] = [
      ("AUTO_INCREMENT", nextID, old.nextID), ("AVG_ROW_LENGTH", average, old.average),
      ("MIN_ROWS", minimum, old.minimum), ("MAX_ROWS", maximum, old.maximum),
    ]
    for (name, value, previous) in numbers where previous != value {
      guard value.utf8.allSatisfy({ 48...57 ~= $0 }), let n = UInt64(value),
        name != "AUTO_INCREMENT" || n > 0, name != "AVG_ROW_LENGTH" || n <= UInt32.max
      else { throw PierError(L("options.badNumber", ["name": name])) }
      sql.append(name + "=" + String(n))
    }
    if let min = UInt64(minimum), let max = UInt64(maximum), max > 0 && min > max {
      throw PierError(L("options.order"))
    }
    for (key, v, prev) in [
      ("CHECKSUM", checksum, old.checksum), ("DELAY_KEY_WRITE", delayed, old.delayed),
    ]
    where v != prev {
      guard ["0", "1"].contains(v) else { throw PierError(L("options.badNumber", ["name": key])) }
      sql.append(key + "=" + v)
    }
    return sql
  }
  func alter(_ shape: TableShape, server: MySQLCatalog, original: Self, convert: Bool) throws
    -> String
  {
    guard !shape.view, !shape.lite else { throw PierError(L("options.missingTable")) }
    let statements = try clauses(server: server, original: original, convert: convert)
    guard !statements.isEmpty else { throw PierError(L("options.unchanged")) }
    return "ALTER TABLE \(shape.target)\n    " + statements.joined(separator: ",\n    ") + ";"
  }
}
