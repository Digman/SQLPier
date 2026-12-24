import Foundation

/// Data formats retain column order, including repeated column titles in a
/// query. SQL targets require unique identifiers and reliable cell types.
enum ResultFormat: String, CaseIterable {
  case csv = "CSV"
  case tsv = "TSV"
  case json = "JSON"
  case sql = "SQL"
  case markdown = "Markdown"
  case html = "HTML"
  case xml = "XML"
  case spreadsheet = "Excel XML"

  var suffix: String {
    switch self {
    case .markdown: return "md"
    case .spreadsheet: return "xml"
    default: return rawValue.lowercased()
    }
  }
  var delimited: Bool { self == .csv || self == .tsv }
}

enum FileDelimiter: Int, CaseIterable {
  case comma = 44
  case tab = 9
  case semicolon = 59
  case pipe = 124

  var title: String {
    switch self {
    case .comma: return L("file.comma")
    case .tab: return L("file.tab")
    case .semicolon: return L("file.semicolon")
    case .pipe: return L("file.pipe")
    }
  }
  var string: String { String(UnicodeScalar(rawValue)!) }
}

struct ResultFile {
  let format: ResultFormat
  let columns: [String]
  let target: String
  let lite: Bool
  var header = true
  var delimiter = FileDelimiter.comma
  var crlf = true
  var bom = false
  private(set) var count = 0

  init(_ format: ResultFormat, columns: [String], target: String, lite: Bool) {
    self.format = format
    self.columns = columns
    self.target = target
    self.lite = lite
    if format == .tsv { delimiter = .tab }
  }

  private var newline: String { crlf ? "\r\n" : "\n" }
  private func json(_ value: Any) throws -> String {
    String(
      decoding: try JSONSerialization.data(
        withJSONObject: value, options: [.withoutEscapingSlashes]), as: UTF8.self)
  }

  static func escape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;", options: .literal)
      .replacingOccurrences(of: "<", with: "&lt;", options: .literal)
      .replacingOccurrences(of: ">", with: "&gt;", options: .literal)
      .replacingOccurrences(of: "\r", with: "&#13;", options: .literal)
  }

  /// Quoting preserves delimiters but spreadsheet applications can still
  /// evaluate a quoted field as a formula. Escape formula-like text explicitly.
  private static func csv(_ value: Any) -> String {
    if value is NSNull { return "\\N" }
    let raw = cellText(value)
    let significant = raw.unicodeScalars.drop(while: {
      CharacterSet.whitespacesAndNewlines.contains($0) || $0.value == 0xFEFF
    }).first
    var prefix = ""
    if let first = significant, "=+-@＝＋－＠".unicodeScalars.contains(first),
      Double(raw)?.isFinite != true
    {
      prefix = "'"
    } else if let first = raw.utf8.first, [9, 10, 13].contains(first) {
      prefix = "'"
    }
    return "\"" + prefix + raw.replacingOccurrences(of: "\"", with: "\"\"", options: .literal)
      + "\""
  }

  private func delimitedRow(_ row: [Any]) -> String {
    row.map(Self.csv).joined(separator: delimiter.string)
  }
  private func markdownRow(_ row: [Any]) -> String {
    let cells = row.map { value in
      var result = ""
      for scalar in Self.escape(cellText(value)).unicodeScalars {
        if scalar == "\n" {
          result += "<br>"
        } else {
          // Keep database values literal, including remote image and link syntax.
          if "\\|[]`*_~!".unicodeScalars.contains(scalar) { result += "\\" }
          result.unicodeScalars.append(scalar)
        }
      }
      return result
    }
    return "| " + cells.joined(separator: " | ") + " |"
  }

  private func xmlText(_ text: String) throws -> String {
    guard
      !text.unicodeScalars.contains(where: {
        ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.value == 0xFFFE
          || $0.value == 0xFFFF
      })
    else { throw PierError(L("file.xmlControl")) }
    return Self.escape(text)
  }

  private func spreadsheetRow(_ row: [Any]) throws -> String {
    let fields = try row.map { value in
      if value is NSNull { return "<Cell/>" }
      let raw = cellText(value)
      guard raw.utf16.count <= 32767 else { throw PierError(L("file.sheetLimit")) }
      return "<Cell><Data ss:Type=\"String\">" + (try xmlText(raw)) + "</Data></Cell>"
    }
    return "<Row>" + fields.joined() + "</Row>"
  }

  func start() throws -> String {
    guard !columns.isEmpty else { throw PierError(L("row.noWrite")) }
    switch format {
    case .csv, .tsv:
      return (bom ? "\u{FEFF}" : "") + (header ? delimitedRow(columns) : "")
    case .json:
      return "{\"columns\":" + (try json(columns)) + ",\"rows\":["
    case .sql:
      guard !target.isEmpty, !columns.contains(where: { $0.isEmpty || $0.utf8.contains(0) }),
        Set(columns.map { $0.lowercased() }).count == columns.count
      else { throw PierError(L("file.sqlNames")) }
      return ""
    case .markdown:
      return markdownRow(columns) + "\n" + markdownRow(columns.map { _ in "---" })
    case .html:
      return """
        <!doctype html><html><head><meta charset="utf-8"><title>SQLPier</title>
        <style>body{font:14px system-ui;color:#183153;margin:28px}table{border-collapse:collapse}
        th,td{padding:7px 14px;border:1px solid #d7deea;text-align:left;white-space:pre-wrap}
        th{color:#fff;background:#164db9}tr:nth-child(even){background:#f2f6fa}i{color:#65728a}</style>
        </head><body><table><thead><tr>
        """ + columns.map { "<th>" + Self.escape($0) + "</th>" }.joined() + "</tr></thead><tbody>"
    case .xml:
      return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<result><columns>"
        + (try columns.map { "<column>" + (try xmlText($0)) + "</column>" }.joined())
        + "</columns><rows>"
    case .spreadsheet:
      guard columns.count <= 256 else { throw PierError(L("file.sheetLimit")) }
      return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        + "<Workbook xmlns=\"urn:schemas-microsoft-com:office:spreadsheet\" xmlns:ss=\"urn:schemas-microsoft-com:office:spreadsheet\">"
        + "<Worksheet ss:Name=\"SQLPier\"><Table>" + (try spreadsheetRow(columns))
    }
  }

  /// Return one complete chunk including its separator. No destination file
  /// is committed until all pages, row counts and the final footer validate.
  mutating func append(_ rows: Cells, typed: Bool) throws -> String {
    guard !rows.containsDeferred else { throw PierError(L("large.requiresRead")) }
    guard rows.allSatisfy({ $0.count == columns.count }) else {
      throw PierError(L("ui.invalid_result"))
    }
    guard !rows.isEmpty else { return "" }
    var result = ""
    switch format {
    case .csv, .tsv:
      if count > 0 || header { result += newline }
      result += rows.map(delimitedRow).joined(separator: newline)
    case .json:
      let records = rows.map { row in
        row.map { $0 is NSNull ? NSNull() as Any : cellText($0) as Any }
      }
      if count > 0 { result += "," }
      result += try json(records).dropFirst().dropLast()
    case .sql:
      guard typed else { throw PierError(L("field.legacy")) }
      if count > 0 { result += "\n" }
      result += SQL.insert(target, columns, rows, lite: lite)
    case .markdown:
      result += "\n" + rows.map(markdownRow).joined(separator: "\n")
    case .html:
      for row in rows {
        let fields = row.map { cell in
          "<td>" + (cell is NSNull ? "<i>NULL</i>" : Self.escape(cellText(cell))) + "</td>"
        }
        result += "\n<tr>" + fields.joined() + "</tr>"
      }
    case .xml:
      for row in rows {
        let fields = try row.map { cell in
          cell is NSNull
            ? "<value null=\"true\"/>" : "<value>" + (try xmlText(cellText(cell))) + "</value>"
        }
        result += "\n<row>" + fields.joined() + "</row>"
      }
    case .spreadsheet:
      guard count + rows.count < 65536 else { throw PierError(L("file.sheetLimit")) }
      for row in rows { result += try spreadsheetRow(row) }
    }
    count += rows.count
    return result
  }
  func finish() throws -> String {
    switch format {
    case .json: return "]}"
    case .sql where count == 0: throw PierError(L("ui.a_destination_table_and_rows_are"))
    case .html: return "\n</tbody></table></body></html>"
    case .xml: return "\n</rows></result>"
    case .spreadsheet: return "\n</Table></Worksheet></Workbook>"
    default: return ""
    }
  }
}
