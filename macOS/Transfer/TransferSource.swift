import Foundation

struct SQLTransferBatch {
  let sql: String
  let first: Int
  let last: Int
  let offset: Int64
  var span: String { first == last ? String(first) : "\(first)–\(last)" }
}

/// Reuse the editor lexer and SQLite statement rules, including triggers and
/// DELIMITER. Do not send the tail until it terminates or reaches a real EOF.
final class ScriptStream {
  private let lines: TransferLines
  private let lite: Bool
  private var pending = ""
  private var delimiter = ";"
  private var end = false
  private var firstLine = 1
  private var batches = ArraySlice<SQLTransferBatch>()
  private var delivered = 0

  init(_ file: TransferFile, encoding: FileEncoding, lite: Bool, progress: Progress) throws {
    self.lite = lite
    lines = try TransferLines(file, encoding: encoding, progress: progress)
  }
  func close() { lines.close() }
  func next() throws -> SQLTransferBatch? {
    if lines.progress.isCancelled { throw CancellationError() }
    try lines.checkFile()
    var goal = 32 << 10
    while batches.isEmpty && !end {
      while pending.utf8.count < goal {
        do {
          guard let line = try lines.next() else { end = true; break }
          pending += line
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          throw PierError(L("dataRun.lineError", ["n": String(lines.number + 1), "error": error.localizedDescription]))
        }
      }
      let script = SQLScript(pending, lite: lite, initialDelimiter: delimiter)
      if let invalid = script.spans.first(where: { $0.kind == .invalid }) {
        let line = firstLine + script.text.substring(to: invalid.range.location).filter(\.isNewline).count
        throw PierError(L("dataRun.lineError", ["n": String(line), "error": L("script.delimiter")]))
      }
      let cut = end ? script.text.length : script.completeThrough
      if cut == 0 {
        guard !end else { break }
        guard goal < TransferLines.maxRecord else {
          throw PierError(L("dataRun.lineError", ["n": String(firstLine), "error": L("dataRun.recordLimit")]))
        }
        goal = min(TransferLines.maxRecord, goal * 2)
        continue
      }
      if let alternate = script.alternateBoundaries(initialDelimiter: delimiter),
        alternate.statements != script.statements || alternate.completeThrough != script.completeThrough
          || alternate.activeDelimiter != script.activeDelimiter {
        throw PierError(L("dataRun.lineError", ["n": String(firstLine), "error": L("script.ambiguous")]))
      }
      let custom = Dictionary(uniqueKeysWithValues: script.spans.compactMap { span -> (Int, Int)? in
        guard span.kind == .delimiter else { return nil }
        return (NSMaxRange(span.range), span.range.length)
      })
      // lines.offset 包含预读的后续语句。按原始编码和分隔符累计本批已消费的字节。
      var offset = lines.offset - lines.byteCount(pending)
      var last = 0
      func advance(_ count: Int) {
        guard count > last else { return }
        let s = script.text.substring(with: NSRange(location: last, length: count - last))
        offset += lines.byteCount(s)
        firstLine += s.reduce(0) { $0 + ($1.isNewline ? 1 : 0) }
        last = count
      }
      var pieces: [SQLTransferBatch] = []
      for range in script.statements where NSMaxRange(range) <= cut {
        advance(range.location)
        var sql = script.text.substring(with: range)
        let line = firstLine + sql.prefix(while: \.isWhitespace).filter(\.isNewline).count
        if let length = custom[NSMaxRange(range)] {
          sql = (sql as NSString).substring(to: range.length - length) + ";"
        }
        sql = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sql.utf8.count <= TransferLines.maxRecord, !sql.utf8.contains(0) else {
          throw PierError(L("dataRun.lineError", ["n": String(line), "error": L("dataRun.recordLimit")]))
        }
        let stop = line + sql.reduce(0) { $0 + ($1.isNewline ? 1 : 0) }
        advance(NSMaxRange(range))
        pieces.append(SQLTransferBatch(sql: sql, first: line, last: stop, offset: offset))
      }
      advance(cut)
      delimiter = script.activeDelimiter
      pending = script.text.substring(from: cut)
      batches = pieces[...]
      goal = max(32 << 10, min(TransferLines.maxRecord, pending.utf8.count * 2))
    }
    if let first = batches.popFirst() { delivered += 1; return first }
    if delivered == 0 { throw PierError(L("file.noRows")) }
    return nil
  }
}

struct ImportTarget {
  let shape: TableShape
  let columns: [DelimitedImport.Column]
  let mapping: [Int?]
  let policy: DelimitedImport.Policy

  func matches(_ rows: Cells) -> Bool {
    guard let actual = try? DelimitedImport.schema(rows, lite: shape.lite),
      actual.columns.count == columns.count else { return false }
    return actual.columns.elementsEqual(columns) { left, right in
      SQL.sameName(left.name, right.name) && SQL.sameName(left.type, right.type)
    }
  }
  func batch(_ input: DelimitedImport, starting: Int, offset: Int64,
    progress: Progress) throws -> SQLTransferBatch {
    let sql = try input.sql(table: shape.table, database: shape.database, lite: shape.lite,
      columns: columns, mapping: mapping, policy: policy, progress: progress)
    return SQLTransferBatch(sql: sql, first: starting, last: starting + input.rows.count - 1, offset: offset)
  }
}

/// Each transfer owns one sequential producer. The next batch is requested only
/// after the previous server receipt and result have been checked.
final class TransferSource {
  let progress = Progress(totalUnitCount: -1)
  let file: TransferFile
  let target: ImportTarget?
  let encoding: FileEncoding
  let lite: Bool
  private var input: DelimitedImport?
  private let options: DelimitedImport.Options?
  private var script: ScriptStream?
  private var csv: DelimitedStream?
  private var structured: StructuredStream?
  private var structuredOffset: UInt64 = 0
  private var position = 0

  init(script file: TransferFile, encoding: FileEncoding, lite: Bool) {
    self.file = file
    self.encoding = encoding
    self.lite = lite
    target = nil
    input = nil
    options = nil
  }
  init(file: TransferFile, target: ImportTarget, input: DelimitedImport, stream: DelimitedImport.Options?,
    structured: StructuredStream? = nil) {
    self.structured = structured
    self.file = file
    self.target = target
    self.input = input
    options = stream
    encoding = stream?.encoding ?? .utf8
    lite = target.shape.lite
  }

  func close() {
    script?.close()
    csv?.lines.close()
    csv = nil
    structured = nil
    script = nil
    input = nil
  }
  func next() throws -> SQLTransferBatch? {
    if progress.isCancelled { throw CancellationError() }
    guard let target, let input else {
      if script == nil { script = try ScriptStream(file, encoding: encoding, lite: lite, progress: progress) }
      return try script?.next()
    }
    let group: DelimitedImport
    let offset: Int64
    if let structured {
      guard input.names.elementsEqual(structured.names, by: SQL.sameName) else { throw PierError(L("file.stale")) }
      let rows = try structured.next(file, offset: &structuredOffset, progress: progress)
      guard !rows.isEmpty else { return nil }
      group = try input.replacingRows(rows)
      offset = Int64(Double(position + rows.count) / Double(structured.count) * Double(file.size))
    } else if let options {
      if csv == nil { csv = try DelimitedStream(file, options: options, progress: progress) }
      guard let csv, let next = try csv.next() else { return nil }
      try csv.lines.checkFile()
      guard input.names.elementsEqual(next.names, by: SQL.sameName) else {
        throw PierError(L("file.stale"))
      }
      group = next
      offset = csv.lines.offset
    } else {
      guard position < input.rows.count else { return nil }
      var end = position
      var size = 0
      while end < input.rows.count, end - position < 200, size < 512 << 10 {
        for value in input.rows[end] { size += (value?.utf8.count ?? 0) + 4 }
        end += 1
      }
      group = try input.replacingRows(Array(input.rows[position..<end]))
      offset = (Int64(end) * file.size) / Int64(input.rows.count)
    }
    do {
      let batch = try target.batch(group, starting: position + 1, offset: offset, progress: progress)
      position += group.rows.count
      return batch
    } catch is CancellationError { throw CancellationError() }
    catch {
      let span = "\(position + 1)–\(position + group.rows.count)"
      throw PierError(L("dataRun.rowsRange", ["range": span]) + " · " + error.localizedDescription)
    }
  }
}
