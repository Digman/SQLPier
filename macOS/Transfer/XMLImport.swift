import Foundation

/// Read XML into the import sheet. No server-side file load or external DTD.
final class XMLImport: NSObject, XMLParserDelegate {
  private let tag: String
  private var path = [String]()
  private var depth: Int?
  private var table = StructuredRows()
  private var headers = [String]()
  private var fields = [StructuredRows.Field]()
  private var value = ""
  private var column: String?
  private var isNull = false
  private var positional = false
  private var failure: Error?

  private init(_ tag: String) { self.tag = tag }

  static func read(_ data: Data, tag: String) throws -> StructuredRows {
    var row = tag.trimmingCharacters(in: .whitespacesAndNewlines)
    if row.hasPrefix("<"), row.hasSuffix(">") { row = String(row.dropFirst().dropLast()) }
    guard !row.isEmpty, !row.contains(where: { $0.isWhitespace || "<>/".contains($0) }) else {
      throw PierError(L("file.xmlTag"))
    }
    guard data.range(of: Data("<!DOCTYPE".utf8)) == nil,
      data.range(of: Data("<!ENTITY".utf8)) == nil else { throw PierError(L("file.xmlDTD")) }
    if data.starts(with: "<?xml".utf8), let end = data.range(of:Data("?>".utf8)) {
      let declaration = String(decoding:data[..<end.lowerBound],as:UTF8.self)
      if declaration.range(of:#"\bencoding\s*=\s*['"](?!UTF-?8['"])"#, options:[.regularExpression,.caseInsensitive]) != nil {
        throw PierError(L("file.structuredEncoding"))
      }
    }
    let reader = XMLImport(row)
    let parser = XMLParser(data:data)
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    parser.delegate = reader
    let finished = parser.parse()
    if let failure = reader.failure { throw failure }
    guard finished, parser.parserError == nil, reader.path.isEmpty else {
      throw PierError(L("file.badXML",["n":String(parser.lineNumber)]))
    }
    guard !reader.table.rows.isEmpty else { throw PierError(L("file.xmlNoRows")) }
    return reader.table
  }

  private func fail(_ parser: XMLParser, _ error: Error) {
    if failure == nil { failure = error }
    parser.abortParsing()
  }

  func parser(_ parser: XMLParser, didStartElement name:String, namespaceURI:String?,
              qualifiedName:String?, attributes attrs:[String:String] = [:]) {
    guard failure == nil else { return }
    do {
      guard column == nil, path.count < 64 else { throw PierError(L("file.flatRecord")) }
      path.append(name)
      if let depth {
        guard path.count == depth + 1 else { throw PierError(L("file.flatRecord")) }
        if positional {
          guard name == "value" else { throw PierError(L("file.flatRecord")) }
          column = name
        } else {
          column = name == "field" ? attrs["name"] ?? name : name
        }
        let flag = attrs["xsi:nil"] ?? attrs["null"] ?? "false"
        guard ["false","true","0","1"].contains(flag) else { throw PierError(L("file.flatRecord")) }
        isNull = flag == "true" || flag == "1"
        value = ""
      } else if path == ["result","columns","column"] && tag == "row" {
        column = name
        value = ""
      } else if name == tag {
        depth = path.count
        fields.removeAll(keepingCapacity:true)
        guard !positional || path == ["result","rows","row"] else { throw PierError(L("file.flatRecord")) }
        for key in attrs.keys.sorted() where key != "xmlns" && !key.hasPrefix("xmlns:") {
          guard !positional else { throw PierError(L("file.flatRecord")) }
          fields.append((key,attrs[key]))
        }
      }
    } catch { fail(parser,error) }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard failure == nil else { return }
    if column != nil {
      value += string
    } else if depth != nil, !string.allSatisfy(\.isWhitespace) {
      fail(parser,PierError(L("file.flatRecord")))
    }
  }

  func parser(_ parser: XMLParser, foundCDATA data: Data) {
    guard let value = String(data:data,encoding:.utf8) else {
      fail(parser,PierError(L("file.structuredEncoding")))
      return
    }
    self.parser(parser,foundCharacters:value)
  }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI:String?, qualifiedName:String?) {
    guard failure == nil else { return }
    defer { path.removeLast() }
    do {
      if let column {
        if depth == nil { headers.append(value) }
        else {
          guard !isNull || value.allSatisfy(\.isWhitespace) else { throw PierError(L("file.flatRecord")) }
          fields.append((column,isNull ? nil : value))
        }
        self.column = nil
        value = ""
      } else if depth == path.count {
        if positional { try table.exportedRow(fields.map(\.value)) }
        else { try table.append(fields) }
        depth = nil
      } else if path == ["result","columns"] && tag == "row" && !headers.isEmpty {
        try table.exportedColumns(headers)
        positional = true
      }
    } catch { fail(parser,error) }
  }
}
