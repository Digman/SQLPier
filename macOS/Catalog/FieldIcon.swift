import AppKit

/// One icon per type family. SQL parameters and enum values never influence the family.
enum FieldIcon: Int, CaseIterable {
  case primary, text, integer, decimal, boolean, bits, date, time, dateTime
  case binary, json, choice, set, spatial, uuid, network, vector, other

  static func type(_ sql: String, primary: Bool = false) -> Self {
    if primary { return .primary }
    let head = sql.prefix(while: { $0 != "(" }).uppercased().split(whereSeparator: \.isWhitespace)
    guard let word = head.first else { return .other }
    switch word {
    case "TINYINT", "SMALLINT", "MEDIUMINT", "INT", "INTEGER", "BIGINT", "INT1", "INT2",
      "INT3", "INT4", "INT8", "INT64", "SERIAL", "MIDDLEINT", "UNSIGNED", "SIGNED":
      return .integer
    case "DEC", "DECIMAL", "FIXED", "NUMERIC", "FLOAT", "DOUBLE", "REAL", "FLOAT4", "FLOAT8",
      "NUMBER", "MONEY":
      return .decimal
    case "BOOLEAN", "BOOL": return .boolean
    case "BIT", "VARBIT": return .bits
    case "YEAR", "DATE": return .date
    case "TIME": return .time
    case "DATETIME", "TIMESTAMP": return .dateTime
    case "BINARY", "VARBINARY", "BLOB", "MEDIUMBLOB", "TINYBLOB", "LONGBLOB": return .binary
    case "CHAR", "VARCHAR", "NCHAR", "NVARCHAR", "CHARACTER", "NATIVE", "NATIONAL", "VARYING",
      "VARCHAR2", "NVARCHAR2", "TINYTEXT", "TEXT", "MEDIUMTEXT", "LONGTEXT", "CLOB",
      "STRING":
      return .text
    case "LONG": return head.dropFirst().first == "VARBINARY" ? .binary : .text
    case "JSON", "JSONB": return .json
    case "ENUM": return .choice
    case "SET": return .set
    case "GEOMETRY", "POINT", "LINESTRING", "POLYGON", "MULTIPOINT", "MULTILINESTRING",
      "MULTIPOLYGON", "GEOMETRYCOLLECTION", "GEOMCOLLECTION":
      return .spatial
    case "UUID": return .uuid
    case "INET", "INET4", "INET6": return .network
    case "VECTOR": return .vector
    default: return .other
    }
  }

  // A common optical box avoids variations in SF Symbol side bearings and localized glyphs.
  static let side: CGFloat = 14
  static let weight: CGFloat = 1.15
  private static let images = allCases.map { $0.template(compact: false) }
  private static let browserImages = allCases.map { $0.template(compact: true) }

  private func template(compact: Bool) -> NSImage {
    let side = Self.side
    let mark = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
      NSColor.black.setStroke()
      self.outline(compact: compact).stroke()
      return true
    }
    mark.isTemplate = true
    return mark
  }
  var image: NSImage { Self.images[rawValue] }

  var browserImage: NSImage { Self.browserImages[rawValue] }

  func outline(compact: Bool = false) -> NSBezierPath {
    let path = NSBezierPath()
    path.lineWidth = Self.weight
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    func move(_ x: CGFloat, _ y: CGFloat) { path.move(to: .init(x: x, y: y)) }
    func to(_ x: CGFloat, _ y: CGFloat) { path.line(to: .init(x: x, y: y)) }
    func line(_ x: CGFloat, _ y: CGFloat, _ u: CGFloat, _ v: CGFloat) {
      move(x, y)
      to(u, v)
    }
    func curve(_ x: CGFloat, _ y: CGFloat, _ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) {
      path.curve(
        to: .init(x: x, y: y), controlPoint1: .init(x: a, y: b), controlPoint2: .init(x: c, y: d))
    }
    func ring(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
      path.appendOval(in: .init(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
    }
    func box(_ y: CGFloat, _ height: CGFloat) {
      path.appendRoundedRect(
        .init(x: 2.5, y: y, width: 9, height: height), xRadius: 1.5, yRadius: 1.5)
    }
    // With a 1× backing store the list dots and the ends of the plus/minus
    // otherwise straddle pixels and can disappear at this size.
    if compact && self == .choice {
      path.lineWidth = 1
      for y: CGFloat in [3.5, 6.5, 10.5] {
        line(3.5, y, 4, y)
        line(6, y, 10.5, y)
      }
      return path
    }
    if compact && self == .decimal {
      path.lineWidth = 1
      line(3.5, 5.5, 10.5, 5.5)
      line(7, 3.5, 7, 7.5)
      line(3.5, 10.5, 10.5, 10.5)
      return path
    }
    switch self {
    case .primary:
      ring(8.9, 5.1, 2.65)
      line(7, 7, 2.5, 11.5)
      line(2.5, 11.5, 4, 11.5)
      line(4.7, 9.3, 5.8, 10.4)
    case .text:
      line(2.5, 2.5, 11.5, 2.5)
      line(7, 2.5, 7, 11.5)
    case .integer:
      line(6.1, 2.5, 4.2, 11.5)
      line(9.8, 2.5, 7.9, 11.5)
      line(3, 5.2, 11.5, 5.2)
      line(2.5, 8.8, 11, 8.8)
    case .decimal:
      line(3, 5.5, 11, 5.5)
      line(7, 2.5, 7, 8.5)
      line(3, 11.5, 11, 11.5)
    case .boolean:
      box(2.5, 9)
      line(4.6, 7, 6.4, 8.7)
      to(9.5, 5.3)
    case .bits:
      box(2.5, 3.5)
      box(8, 3.5)
      line(4.5, 4.25, 4.7, 4.25)
      line(9.3, 9.75, 9.5, 9.75)
    case .date:
      box(3.5, 8)
      line(4.8, 2, 4.8, 4.4)
      line(9.2, 2, 9.2, 4.4)
      line(2.5, 6.5, 11.5, 6.5)
      line(5, 9, 5.25, 9)
    case .time:
      ring(7, 7, 4.65)
      line(7, 4.3, 7, 7)
      to(9.2, 8.2)
    case .dateTime:
      line(5, 10.5, 3.7, 10.5)
      curve(2.5, 9.3, 3, 10.5, 2.5, 10)
      to(2.5, 4.5)
      curve(3.7, 3.3, 2.5, 3.8, 3, 3.3)
      to(9.6, 3.3)
      curve(10.8, 4.5, 10.3, 3.3, 10.8, 3.8)
      line(4.7, 2.35, 4.7, 4.45)
      line(8.5, 2.35, 8.5, 4.45)
      ring(8.85, 8.8, 2.8)
      line(8.85, 7.4, 8.85, 8.85)
      to(9.95, 9.45)
    case .binary:
      move(11.4, 6.8)
      to(7.3, 10.9)
      curve(3.1, 6.7, 4.5, 13.7, 0.3, 9.5)
      to(7, 2.8)
      curve(10, 5.8, 9, 0.8, 12, 3.8)
      to(6, 9.8)
      curve(4.5, 8.3, 5, 10.8, 3.5, 9.3)
      to(8, 4.8)
    case .json:
      for edge: CGFloat in [2.5, 11.5] {
        let dx: CGFloat = edge < 7 ? 1 : -1
        let x = edge + 1.4 * dx
        move(edge + 2.8 * dx, 2.5)
        curve(x, 4.2, x, 2.5, x, 3.1)
        curve(edge, 7, x, 6, x, 6.5)
        curve(x, 9.8, x, 7.5, x, 8)
        curve(edge + 2.8 * dx, 11.5, x, 10.9, x, 11.5)
      }
    case .choice:
      for y: CGFloat in [3, 7, 11] {
        line(2.5, y, 2.9, y)
        line(5.5, y, 11.5, y)
      }
    case .set:
      for y: CGFloat in [4, 10] {
        line(2.5, y, 3.5, y + 1.2)
        to(5.4, y - 1.2)
        line(7.5, y, 11.5, y)
      }
    case .spatial:
      move(7, 12)
      curve(3, 6, 5.8, 10.9, 3, 8.5)
      curve(11, 6, 3, 0.7, 11, 0.7)
      curve(7, 12, 11, 8.5, 8.2, 10.9)
      path.close()
      ring(7, 5.9, 1.3)
    case .uuid:
      for x: CGFloat in [2.5, 5.1, 7, 9, 11.5] {
        line(x, 2.7, x, x == 5.1 || x == 9 ? 9.4 : 11.3)
      }
    case .network:
      ring(7, 7, 4.65)
      path.appendOval(in: .init(x: 5, y: 2.35, width: 4, height: 9.3))
      line(2.5, 7, 11.5, 7)
    case .vector:
      line(2.5, 11.5, 11.5, 11.5)
      line(3.5, 6.5, 3.5, 9.5)
      line(7, 2.5, 7, 9.5)
      line(10.5, 4.5, 10.5, 9.5)
    case .other:
      for x: CGFloat in [2.5, 11.5] {
        for y: CGFloat in [2.5, 11.5] {
          line(x < 7 ? 5.5 : 8.5, y, x, y)
          to(x, y < 7 ? 5.5 : 8.5)
        }
      }
    }
    if compact {
      // A 7 pt span and a 1 pt stroke fit the 8 pt field mark, keeping its center at (7, 7).
      var transform = AffineTransform()
      let center = Self.side / 2
      transform.translate(x: center, y: center)
      transform.scale(7.0 / 9.0)
      transform.translate(x: -center, y: -center)
      path.transform(using: transform)
      path.lineWidth = 1
    }
    return path
  }
}
