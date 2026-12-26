import Foundation
import Darwin

/// A preview and an execution must refer to the same regular file. Every
/// refill checks the open descriptor, even if the path has since been replaced.
struct TransferFile {
  let url: URL
  let size: Int64
  private let identity: stat
  init(_ url: URL) throws {
    self.url = url
    let file = try Self.open(url)
    defer { try? file.close() }
    let info = try Self.info(file)
    identity = info
    size = info.st_size
  }
  private static func open(_ url: URL) throws -> FileHandle {
    guard url.isFileURL else { throw PierError(L("file.regular")) }
    let fd = url.withUnsafeFileSystemRepresentation { name in
      name.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW) } ?? -1
    }
    guard fd >= 0 else { throw PierError(L("file.regular")) }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }
  private static func info(_ file: FileHandle) throws -> stat {
    var value = stat()
    guard fstat(file.fileDescriptor, &value) == 0, value.st_mode & S_IFMT == S_IFREG else {
      throw PierError(L("file.regular"))
    }
    return value
  }
  func verify(_ file: FileHandle) throws {
    let value = try Self.info(file)
    guard identity.st_dev == value.st_dev, identity.st_ino == value.st_ino, size == value.st_size,
      identity.st_mtimespec.tv_sec == value.st_mtimespec.tv_sec,
      identity.st_mtimespec.tv_nsec == value.st_mtimespec.tv_nsec else {
      throw PierError(L("dataRun.changed"))
    }
  }
  func open() throws -> FileHandle {
    let file = try Self.open(url)
    try verify(file)
    return file
  }

  /// Read only the size captured at selection. Recheck identity and size after the last read.
  func smallData(maxBytes: Int = 4 << 20, sizeError: String = "ui.csv_file_limit_is_4_mib") throws -> Data {
    guard size <= maxBytes else { throw PierError(L(sizeError)) }
    let file = try open()
    defer { try? file.close() }
    var bytes = Data()
    while bytes.count < size {
      guard let chunk = try file.read(upToCount: Int(size) - bytes.count), !chunk.isEmpty else {
        throw PierError(L("dataRun.changed"))
      }
      bytes.append(chunk)
    }
    try verify(file)
    return bytes
  }
}

/// Split encoded physical lines before string decoding. UTF-16 code units and
/// multibyte characters can straddle a refill without replacement characters.
final class TransferLines {
  let source: TransferFile
  let progress: Progress
  private let file: FileHandle
  private var format: FileEncoding
  private var buffer = [UInt8]()
  private let chunkSize: Int
  private var start = 0
  private var eof = false
  private(set) var offset: Int64 = 0
  private(set) var number = 0
  static let maxRecord = 8 << 20

  init(_ source: TransferFile, encoding: FileEncoding, progress: Progress, chunk: Int = 128 << 10) throws {
    self.source = source
    file = try source.open()
    format = encoding
    self.progress = progress
    chunkSize = max(4, chunk)
    try refill()
    for (bom, kind): ([UInt8], FileEncoding) in [
      ([0xef,0xbb,0xbf], .utf8), ([0xff,0xfe], .little), ([0xfe,0xff], .big)
    ] where buffer.starts(with: bom) && (encoding == .auto || encoding == kind) {
      format = kind
      start = bom.count
      offset = Int64(start)
      break
    }
  }
  func close() { try? file.close() }
  deinit { close() }
  private func refill() throws {
    if progress.isCancelled { throw CancellationError() }
    let bytes = try file.read(upToCount: chunkSize)
    try source.verify(file)
    if let bytes, !bytes.isEmpty { buffer.append(contentsOf: bytes) } else { eof = true }
  }
  func next() throws -> String? {
    if progress.isCancelled { throw CancellationError() }
    if start >= chunkSize {
      buffer.removeFirst(start)
      start = 0
    }
    let width = format == .little || format == .big ? 2 : 1
    func isByte(_ i: Int, _ expected: UInt8) -> Bool {
      if width == 1 { return buffer[i] == expected }
      return format == .little
        ? buffer[i] == expected && buffer[i+1] == 0 : buffer[i] == 0 && buffer[i+1] == expected
    }
    var end = start
    while true {
      if end + width > buffer.count {
        if eof { end = buffer.count; break }
        try refill()
        continue
      }
      if end - start >= Self.maxRecord { throw PierError(L("dataRun.recordLimit")) }
      let cr = isByte(end, 13)
      let lf = isByte(end, 10)
      end += width
      if cr {
        if end + width > buffer.count && !eof { try refill() }
        if end + width <= buffer.count && isByte(end, 10) { end += width }
        break
      }
      if lf { break }
    }
    if start == end { return nil }
    guard let text = String(exactBytes: buffer[start..<end], encoding: format.encoding),
      !(format == .auto && text.utf8.contains(0)) else { throw PierError(L("file.encodingError")) }
    number += 1
    offset += Int64(end - start)
    start = end
    return text
  }
  func checkFile() throws { try source.verify(file) }

  func byteCount(_ text: String) -> Int64 {
    Int64(text.lengthOfBytes(using: format.encoding))
  }
}

final class DelimitedStream {
  let lines: TransferLines
  private let options: DelimitedImport.Options
  private var record = 0
  private var rowIndex = 0
  private var heading: [String?]?
  private var width: Int?
  init(_ file: TransferFile, options: DelimitedImport.Options, progress: Progress) throws {
    guard options.skip >= 0 else { throw PierError(L("file.noRows")) }
    self.options = options
    lines = try TransferLines(file, encoding: options.encoding, progress: progress)
  }

  private func readRecord() throws -> [String?]? {
    var text = ""
    var quoted = false
    var atStart = true
    let separator = UInt8(options.delimiter.rawValue)
    while let line = try lines.next() {
      guard text.utf8.count + line.utf8.count <= TransferLines.maxRecord else {
        throw PierError(L("dataRun.recordLimit"))
      }
      text += line
      if let quote = options.quote {
        var bytes = line.utf8[...]
        while let byte = bytes.popFirst() {
          if quoted {
            if byte == quote {
              if bytes.first == quote { bytes.removeFirst() } else { quoted = false }
            }
          } else {
            if byte == quote, atStart { quoted = true }
            atStart = byte == separator
          }
        }
      }
      if !quoted { break }
    }
    if text.isEmpty { return nil }
    let row = try SQL.csv(text, delimiter: separator, rowLimit: 1, quote: options.quote,
      nullToken: options.nullToken, cellLimit: 1_000_000, stripBOM: false)
    guard let first = row.first else { throw PierError(L("file.noRows")) }
    return first
  }

  func next(limit: Int = 200) throws -> DelimitedImport? {
    var rows = [[String?]]()
    let offset = lines.offset
    var cells = 0
    while rows.count < limit {
      let firstLine = lines.number + 1
      let next: [String?]?
      do { next = try readRecord() } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw PierError(L("dataRun.lineError", ["n": String(firstLine), "error": error.localizedDescription]))
      }
      guard let values = next else { break }
      record += 1
      if record <= options.skip { continue }
      if width == nil {
        width = values.count
        if options.header { heading = values; continue }
      }
      rowIndex += 1
      guard let width, width == values.count else {
        throw PierError(L("file.width", ["n": String(rowIndex), "found": String(values.count),
          "expected": String(self.width ?? 0)]))
      }
      cells += width
      rows.append(values)
      if lines.offset - offset >= 512 << 10 || cells >= 100_000 { break }
    }
    guard !rows.isEmpty else { return nil }
    if let heading { rows.insert(heading, at: 0) }
    var adjusted = options
    adjusted.skip = 0
    return try DelimitedImport(records: rows, options: adjusted)
  }
}
