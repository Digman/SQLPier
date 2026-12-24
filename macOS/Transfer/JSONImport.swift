import Foundation

/// Keep the original number tokens and column order in an array of flat records.
/// The export format already contains explicit column positions, including duplicates.
enum JSONImport {
  private struct Export: Decodable {
    let columns: [String]
    let rows: [[String?]]
  }

  static func read(_ data: Data) throws -> StructuredRows {
    let invalid = PierError(L("file.flatRecord"))
    guard let json = FieldCodec.json(data, pretty: false) else { throw invalid }
    var table = StructuredRows()
    if json.hasPrefix("{") {
      guard let result = try? JSONDecoder().decode(Export.self, from: data) else { throw invalid }
      try table.exportedColumns(result.columns)
      for row in result.rows { try table.exportedRow(row) }
      return table
    }

    // FieldCodec has checked JSON syntax and removed whitespace outside strings.
    // Walk the original keys instead of going through a dictionary, which loses duplicates.
    var input = json.utf8[...]
    func consume(_ char: UInt8) -> Bool {
      guard input.first == char else { return false }
      input.removeFirst()
      return true
    }
    let decoder = JSONDecoder()
    func string() throws -> String {
      let start = input.startIndex
      guard consume(34) else { throw invalid }
      while let byte = input.popFirst() {
        if byte == 34 {
          let raw = Data(json.utf8[start..<input.startIndex])
          guard let s = try? decoder.decode(String.self, from: raw) else { throw invalid }
          return s
        }
        if byte == 92 { _ = input.popFirst() }
      }
      throw invalid
    }
    guard consume(91) else { throw invalid }
    while !consume(93) {
      guard consume(123) else { throw invalid }
      var fields = [StructuredRows.Field]()
      repeat {
        let name = try string()
        guard consume(58) else { throw invalid }
        let value: String?
        switch input.first {
        case 34: value = try string()
        case 123, 91: throw invalid
        default:
          let token = input.prefix { $0 != 44 && $0 != 125 }
          let text = String(decoding: token, as: UTF8.self)
          value = text == "null" ? nil : text
          input = input[token.endIndex...]
        }
        fields.append((name, value))
      } while consume(44)
      guard consume(125) else { throw invalid }
      try table.append(fields)
      if !consume(44) {
        guard consume(93) else { throw invalid }
        break
      }
    }
    guard input.isEmpty else { throw invalid }
    return table
  }
}
