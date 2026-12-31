import Foundation
import libxml2

/// Read XML into the import sheet. No server-side file load or external DTD.
struct XMLImport {
  private let tag: String
  private var path = [String]()
  private var depth: Int?
  private var table = StructuredRows()
  private var stream: StructuredStream?
  private var headers = [String]()
  private var fields = [StructuredRows.Field]()
  private var value = ""
  private var column: String?
  private var isNull = false
  private var positional = false
  private var recordBytes = 0
  private var headerBytes = 0

  private init(_ tag: String) { self.tag = tag }

  private static func rowTag(_ tag: String) throws -> String {
    var row = tag.trimmingCharacters(in: .whitespacesAndNewlines)
    if row.hasPrefix("<"), row.hasSuffix(">") { row = String(row.dropFirst().dropLast()) }
    guard !row.isEmpty, !row.contains(where: { $0.isWhitespace || "<>/".contains($0) }) else {
      throw PierError(L("file.xmlTag"))
    }
    return row
  }

  static func validate(_ data: Data) throws {
    guard data.range(of: Data("<!DOCTYPE".utf8)) == nil,
      data.range(of: Data("<!ENTITY".utf8)) == nil else { throw PierError(L("file.xmlDTD")) }
    if data.starts(with: "<?xml".utf8), let end = data.range(of:Data("?>".utf8)) {
      let declaration = String(decoding:data[..<end.lowerBound],as:UTF8.self)
      if declaration.range(of:#"\bencoding\s*=\s*['"](?!UTF-?8['"])"#, options:[.regularExpression,.caseInsensitive]) != nil {
        throw PierError(L("file.structuredEncoding"))
      }
    }
  }

  static func scan(_ source: StructuredInput, tag: String, into stream: StructuredStream) throws {
    var input = XMLImport(try rowTag(tag))
    input.stream = stream
    let options = Int32(XML_PARSE_NONET.rawValue | XML_PARSE_NOERROR.rawValue | XML_PARSE_NOWARNING.rawValue)
    let read: xmlInputReadCallback = { context, output, length in
      guard let context, let output, length > 0 else { return -1 }
      let source = Unmanaged<StructuredInput>.fromOpaque(context).takeUnretainedValue()
      do {
        let data = try source.chunk(Int(length), xml: true)
        data.copyBytes(to: UnsafeMutableRawPointer(output).assumingMemoryBound(to: UInt8.self), count: data.count)
        return Int32(data.count)
      } catch { source.failure = error; return -1 }
    }
    guard let reader = xmlReaderForIO(read, nil, Unmanaged.passUnretained(source).toOpaque(), nil, "UTF-8", options)
    else { throw source.failure ?? PierError(L("file.badXML", ["n": "1"])) }
    defer { xmlFreeTextReader(reader) }
    do { try input.parse(reader) } catch { throw source.failure ?? error }
    guard stream.count > 0 else { throw PierError(L("file.xmlNoRows")) }
  }

  static func read(_ data: Data, tag: String) throws -> StructuredRows {
    let row = try rowTag(tag)
    try validate(data)
    // XMLParser 在回调前就会丢弃文本片段开头的 U+FEFF。直接读取系统解析器的 UTF-8，
    // 不加载 DTD、不展开外部实体，也不把含有字段内容的解析错误写入标准错误。
    let options = Int32(XML_PARSE_NONET.rawValue | XML_PARSE_NOERROR.rawValue | XML_PARSE_NOWARNING.rawValue)
    return try data.withUnsafeBytes { bytes in
      guard let reader = xmlReaderForMemory(
        bytes.bindMemory(to: CChar.self).baseAddress, Int32(bytes.count), nil, "UTF-8", options
      ) else { throw PierError(L("file.badXML", ["n": "1"])) }
      defer { xmlFreeTextReader(reader) }
      var input = XMLImport(row)
      try input.parse(reader)
      guard !input.table.rows.isEmpty else { throw PierError(L("file.xmlNoRows")) }
      return input.table
    }
  }

  private mutating func parse(_ reader: xmlTextReaderPtr) throws {
    func invalid() -> PierError {
      PierError(L("file.badXML", ["n": String(xmlTextReaderGetParserLineNumber(reader))]))
    }
    while true {
      let status = xmlTextReaderRead(reader)
      if status == 0 && path.isEmpty { return }
      guard status == 1 else { throw invalid() }
      switch xmlReaderTypes(rawValue: UInt32(bitPattern: xmlTextReaderNodeType(reader))) {
      case XML_READER_TYPE_ELEMENT:
        guard let raw = xmlTextReaderConstName(reader) else { throw invalid() }
        let name = String(cString: raw)
        let empty = xmlTextReaderIsEmptyElement(reader) == 1
        // 属性名按原始字节区分，不能用 Swift 字典折叠规范等价的列名。
        var attributes = [(name: String, value: String)]()
        var next = xmlTextReaderMoveToNextAttribute(reader)
        while next == 1 {
          guard let key = xmlTextReaderConstName(reader), let value = xmlTextReaderConstValue(reader)
          else { throw invalid() }
          attributes.append((String(cString: key), String(cString: value)))
          next = xmlTextReaderMoveToNextAttribute(reader)
        }
        guard next == 0 else { throw invalid() }
        try start(name, attributes)
        if empty { try end() }
      case XML_READER_TYPE_END_ELEMENT:
        try end()
      case XML_READER_TYPE_TEXT, XML_READER_TYPE_CDATA, XML_READER_TYPE_WHITESPACE,
        XML_READER_TYPE_SIGNIFICANT_WHITESPACE:
        guard let raw = xmlTextReaderConstValue(reader) else { throw invalid() }
        let text = String(cString: raw)
        if column != nil {
          if depth != nil { recordBytes += text.utf8.count } else { headerBytes += text.utf8.count }
          guard max(recordBytes, headerBytes) <= TransferLines.maxRecord else { throw PierError(L("dataRun.recordLimit")) }
          value += text
        }
        else if depth != nil, !text.allSatisfy(\.isWhitespace) { throw PierError(L("file.flatRecord")) }
      case XML_READER_TYPE_DOCUMENT_TYPE, XML_READER_TYPE_ENTITY_REFERENCE:
        throw PierError(L("file.xmlDTD"))
      default: break
      }
    }
  }

  private mutating func start(_ name: String, _ attrs: [(name: String, value: String)]) throws {
    guard column == nil, path.count < 64 else { throw PierError(L("file.flatRecord")) }
    path.append(name)
    if let depth {
      guard path.count == depth + 1, !positional || name == "value" else { throw PierError(L("file.flatRecord")) }
      func attribute(_ key: String) -> String? { attrs.first { $0.name == key }?.value }
      column = name == "field" ? attribute("name") ?? name : name
      recordBytes += (column?.utf8.count ?? 0) + 1
      guard recordBytes <= TransferLines.maxRecord, fields.count < 1_000_000 else { throw PierError(L("dataRun.recordLimit")) }
      let flag = attribute("xsi:nil") ?? attribute("null") ?? "false"
      guard ["false", "true", "0", "1"].contains(flag) else { throw PierError(L("file.flatRecord")) }
      isNull = flag == "true" || flag == "1"
    } else if path == ["result", "columns", "column"] && tag == "row" {
      column = name
    } else if SQL.sameName(name, tag) {
      depth = path.count
      recordBytes = attrs.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count }
      guard recordBytes <= TransferLines.maxRecord else { throw PierError(L("dataRun.recordLimit")) }
      fields.removeAll(keepingCapacity: true)
      guard !positional || path == ["result", "rows", "row"] else { throw PierError(L("file.flatRecord")) }
      for attr in attrs.sorted(by: { $0.name < $1.name }) where attr.name != "xmlns" && !attr.name.hasPrefix("xmlns:") {
        guard !positional else { throw PierError(L("file.flatRecord")) }
        fields.append((attr.name, attr.value))
      }
    }
  }

  private mutating func end() throws {
    defer { path.removeLast() }
    if let column {
      if depth == nil {
        guard headers.count < 1_000_000 else { throw PierError(L("file.cellLimit")) }
        headers.append(value)
      }
      else {
        guard !isNull || value.allSatisfy(\.isWhitespace) else { throw PierError(L("file.flatRecord")) }
        fields.append((column, isNull ? nil : value))
      }
      self.column = nil
      value = ""
    } else if depth == path.count {
      if let stream {
        if positional { try stream.append(fields.map(\.value)) }
        else { try stream.record(fields) }
      } else if positional { try table.exportedRow(fields.map(\.value)) }
      else { try table.append(fields) }
      depth = nil
    } else if path == ["result", "columns"] && tag == "row" && !headers.isEmpty {
      if let stream { try stream.columns(headers) }
      else { try table.exportedColumns(headers) }
      positional = true
    }
  }
}
