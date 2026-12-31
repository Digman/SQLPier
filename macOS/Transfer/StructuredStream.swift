import Darwin
import Foundation

/// 在批准写入前完整验证结构。记录暂存到匿名文件，晚出现的列也能参与映射，
/// 执行时只读取下一批，不重新解析可能已被替换的源文件。
final class StructuredStream {
  private let handle: FileHandle
  private var written: UInt64 = 0
  private let encoder = JSONEncoder()
  private let decoder = JSONDecoder()
  private let reading = NSLock()
  private var buffer = Data()
  private(set) var count = 0
  private(set) var names = [String]()
  private var positions = [Data: Int]()
  private var positionalWidth: Int?
  private var sample = [[String?]]()
  private var sampled = 0

  private init() throws {
    guard let tmp = tmpfile() else { throw PierError(L("query.cacheCreate")) }
    defer { fclose(tmp) }
    let fd = fcntl(fileno(tmp), F_DUPFD_CLOEXEC, 0)
    guard fd >= 0 else { throw PierError(L("query.cacheCreate")) }
    handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    encoder.outputFormatting = .withoutEscapingSlashes
  }

  static func scan(_ file: TransferFile, format: ImportFormat, tag: String, progress: Progress) throws -> StructuredStream {
    let input = try StructuredInput(file, progress)
    let result = try StructuredStream()
    switch format {
    case .json: try JSONRecords(input).scan(result)
    case .xml: try XMLImport.scan(input, tag: tag, into: result)
    case .delimited: throw PierError(L("ui.invalid_result"))
    }
    try input.finish()
    guard result.count > 0, !result.names.isEmpty else { throw PierError(L("file.noRows")) }
    try result.flush()
    return result
  }

  func columns(_ value: [String]) throws {
    guard names.isEmpty, !value.isEmpty, value.count <= 1_000_000,
      value.allSatisfy({ !$0.utf8.contains(0) }) else { throw PierError(L("file.flatRecord")) }
    if let width = positionalWidth, width != value.count {
      throw RecordWidthError(record: 1, found: width, expected: value.count)
    }
    positionalWidth = value.count
    names = value
  }

  func record(_ fields: [StructuredRows.Field]) throws {
    guard positionalWidth == nil, !fields.isEmpty else { throw PierError(L("file.flatRecord")) }
    var row = [String?](repeating: nil, count: names.count)
    var seen = IndexSet()
    for (key, value) in fields {
      guard !key.isEmpty, !key.utf8.contains(0) else { throw PierError(L("file.flatRecord")) }
      let bytes = Data(key.utf8)
      let i: Int
      if let slot = positions[bytes] { i = slot }
      else {
        guard names.count < 1_000_000 / (count + 1) else { throw PierError(L("file.cellLimit")) }
        i = names.count
        names.append(key)
        positions[bytes] = i
        row.append(nil)
      }
      guard !seen.contains(i) else { throw PierError(L("file.duplicateField")) }
      seen.insert(i)
      row[i] = value
    }
    try append(row)
  }

  func append(_ row: [String?]) throws {
    // JSON 对象成员没有顺序。先读到 rows 时按首行宽度暂存，最后仍要核对 columns。
    if names.isEmpty && positionalWidth == nil { positionalWidth = row.count }
    let width = positionalWidth ?? names.count
    guard width > 0, row.count == width else {
      throw RecordWidthError(record: count + 1, found: row.count, expected: width)
    }
    guard width <= 1_000_000 / (count + 1) else { throw PierError(L("file.cellLimit")) }
    let data = try encoder.encode(row)
    guard data.count <= TransferLines.maxRecord else { throw PierError(L("dataRun.recordLimit")) }
    if sample.count < 100 && sampled < 512 << 10 { sample.append(row); sampled += data.count }
    count += 1
    withUnsafeBytes(of: UInt32(data.count).littleEndian) { buffer.append(contentsOf: $0) }
    buffer.append(data)
    if buffer.count >= 512 << 10 { try flush() }
  }

  private func flush() throws {
    try handle.write(contentsOf: buffer)
    written += UInt64(buffer.count)
    buffer.removeAll(keepingCapacity: true)
  }

  private func padded(_ row: [String?]) -> [String?] {
    guard row.count < names.count else { return row }
    return row + Array(repeating: nil, count: names.count - row.count)
  }

  func preview() throws -> DelimitedImport {
    var data = StructuredRows()
    try data.exportedColumns(names)
    for row in sample { try data.exportedRow(padded(row)) }
    return DelimitedImport(structured: data)
  }

  func next(_ file: TransferFile, offset consumed: inout UInt64, progress: Progress) throws -> [[String?]] {
    reading.lock()
    defer { reading.unlock() }
    try handle.seek(toOffset: consumed)
    let check = try file.open()
    defer { try? check.close() }
    var rows = [[String?]]()
    let start = consumed
    while consumed < written, rows.count < 200, consumed - start < 512 << 10 {
      if progress.isCancelled { throw CancellationError() }
      guard let header = try handle.read(upToCount: 4), header.count == 4 else { throw PierError(L("query.cacheRead")) }
      let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
      guard size <= TransferLines.maxRecord, let data = try handle.read(upToCount: size), data.count == size,
        let row = try? decoder.decode([String?].self, from: data), row.count <= names.count
      else { throw PierError(L("query.cacheRead")) }
      rows.append(padded(row))
      consumed += UInt64(size + 4)
    }
    try file.verify(check)
    return rows
  }
}

/// 共享有界读取；XML 回调和 JSON 分帧均在同一个已验证的文件描述符上前进。
final class StructuredInput {
  let file: TransferFile
  let progress: Progress
  private let handle: FileHandle
  private var read: Int64 = 0
  private var carry = Data()
  private var declaration: Data? = Data()
  var failure: Error?
  init(_ file: TransferFile, _ progress: Progress) throws {
    self.file = file
    self.progress = progress
    handle = try file.open()
  }
  deinit { try? handle.close() }

  func chunk(_ limit: Int = 128 << 10, xml: Bool = false) throws -> Data {
    if progress.isCancelled { throw CancellationError() }
    guard read < file.size else { return Data() }
    var data = try handle.read(upToCount: min(limit, Int(file.size - read))) ?? Data()
    guard !data.isEmpty else { throw PierError(L("dataRun.changed")) }
    let first = read == 0
    read += Int64(data.count)
    try file.verify(handle)
    if first && data.starts(with: [0xef, 0xbb, 0xbf]) { data = Data(data.dropFirst(3)) }
    guard !data.contains(0) else { throw PierError(L("file.structuredEncoding")) }
    if xml {
      let combined = carry + data
      guard combined.range(of: Data("<!DOCTYPE".utf8)) == nil, combined.range(of: Data("<!ENTITY".utf8)) == nil
      else { throw PierError(L("file.xmlDTD")) }
      carry = Data(combined.suffix(8))
      if declaration != nil {
        declaration?.append(data)
        if let head = declaration, head.count >= 5 {
          if !head.starts(with: "<?xml".utf8) { declaration = nil }
          else if head.range(of: Data("?>".utf8)) != nil {
            try XMLImport.validate(head)
            declaration = nil
          } else if head.count > TransferLines.maxRecord { throw PierError(L("file.structuredEncoding")) }
        }
      }
    }
    return data
  }
  func finish() throws {
    if let failure { throw failure }
    if progress.isCancelled { throw CancellationError() }
    guard read == file.size else { throw PierError(L("file.flatRecord")) }
    try file.verify(handle)
  }
}

/// 只在字符串外切分完整记录；每条对象继续由 JSONImport 校验原始数字、列顺序与重复键。
final class JSONRecords {
  private let input: StructuredInput?
  private var buffer = ArraySlice<UInt8>()
  private let invalid = PierError(L("file.flatRecord"))
  init(_ input: StructuredInput) { self.input = input }
  init(_ data: Data) {
    input = nil
    buffer = ArraySlice(data)
  }
  private func peek() throws -> UInt8? {
    if buffer.isEmpty, let input { buffer = ArraySlice(try input.chunk()) }
    return buffer.first
  }
  private func skip() throws {
    while let byte = try peek(), byte == 32 || byte == 9 || byte == 10 || byte == 13 { buffer.removeFirst() }
  }
  private func eat(_ byte: UInt8) throws -> Bool {
    try skip()
    guard try peek() == byte else { return false }
    buffer.removeFirst()
    return true
  }
  private func block(_ open: UInt8, _ close: UInt8) throws -> Data {
    guard try eat(open) else { throw invalid }
    var result = Data([open])
    var quoted = open == 34, escape = false
    while try peek() != nil {
      var length = 0
      var finished = false
      for byte in buffer {
        length += 1
        if escape { escape = false; continue }
        if quoted && byte == 92 { escape = true; continue }
        if byte == 34 { quoted.toggle() }
        if !quoted && byte == close { finished = true; break }
        if !quoted && (byte == 91 || byte == 123) { throw invalid }
      }
      guard result.count + length <= TransferLines.maxRecord else { throw PierError(L("dataRun.recordLimit")) }
      result.append(contentsOf: buffer.prefix(length))
      buffer = buffer.dropFirst(length)
      if finished { return result }
    }
    throw invalid
  }
  func scan(_ output: StructuredStream) throws {
    if try eat(91) {
      repeat {
        let raw = try block(123, 125)
        let record = try JSONImport.read(Data([91]) + raw + Data([93]))
        try output.record(Array(zip(record.names, record.rows[0])))
      } while try eat(44)
      guard try eat(93) else { throw invalid }
      try skip()
      guard try peek() == nil else { throw invalid }
    } else {
      try readExport(columns: output.columns, row: output.append)
    }
  }

  func readExport(columns: ([String]) throws -> Void, row: ([String?]) throws -> Void) throws {
    guard try eat(123) else { throw invalid }
    let decoder = JSONDecoder()
    func array<T: Decodable>(_ type: T.Type) throws -> T {
      let raw = try block(91, 93)
      // Foundation 允许数组末尾多余的逗号，导入只接受完整记录。
      guard raw.dropLast().last(where: { $0 > 32 }) != 44,
        let value = try? decoder.decode(type, from: raw) else { throw invalid }
      return value
    }
    var members = Set<String>()
    repeat {
      let raw = try block(34, 34)
      guard let key = try? decoder.decode(String.self, from: raw),
        members.insert(key).inserted, try eat(58) else { throw invalid }
      switch key {
      case "columns": try columns(array([String].self))
      case "rows":
        guard try eat(91) else { throw invalid }
        repeat { try row(array([String?].self)) } while try eat(44)
        guard try eat(93) else { throw invalid }
      default: throw invalid
      }
    } while try eat(44)
    guard members.count == 2, try eat(125) else { throw invalid }
    try skip()
    guard try peek() == nil else { throw invalid }
  }
}
