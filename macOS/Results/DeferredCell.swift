import Foundation

/// Only a typed result page can create one. Row and column refer to the
/// published page, even when the grid has been sorted or filtered.
struct DeferredCell: Decodable, Equatable, CustomStringConvertible {
  enum Kind: String, Decodable { case text, binary, encodedText }
  let row: Int
  let column: Int
  let bytes: Int
  let kind: Kind

  // An aggregated grid page can include cells from several physical pages.
  // Only our local reader may bind an origin. Never accept it from a wire value.
  var sourcePage: Int?
  // 仅用于展示，不能作为原值参与复制、筛选条件或 SQL 生成。
  var preview: String?
  // 只由本机根据已校验的表页和行键创建，不从 RPC 元数据反序列化 SQL。
  var lookup: TableFieldLookup?
  private enum CodingKeys: String, CodingKey { case row, column, bytes, kind, preview }

  var description: String {
    let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    let label = (kind == .binary ? "BLOB" : "TEXT") + " · " + size
    guard let preview, !preview.isEmpty else { return label }
    return label + " · " + preview + "…"
  }

  var inlineBytes: Int { kind == .text ? bytes : 7 + (bytes + 2) / 3 * 4 }
}

/// 只有包含分块字段的表页才持有读取任务。最后一个快照、查看器或导出结束后
/// 只释放这个已完成的任务，不关闭借用的查询会话，也不重发 SQL。
final class TableCellCache: Equatable {
  let job: String
  private let send: CatalogReader.Sender

  init(job: String, send: @escaping CatalogReader.Sender) {
    self.job = job
    self.send = send
  }

  static func == (lhs: TableCellCache, rhs: TableCellCache) -> Bool { lhs === rhs }

  deinit { send(["op": "release", "job": job]) { _ in } }
}

struct ResultPage: Equatable {
  let job: String
  let set: Int
  let page: Int
  var tableCache: TableCellCache?

  /// Resolve only the selected cells, counting decoded text or Base64 against
  /// the caller's aggregate budget before making any helper requests.
  func resolve(
    _ rows: Cells, columns: IndexSet? = nil, remaining: inout Int, overflow: String,
    progress: Progress? = nil, fetch: FieldStream.Fetch? = nil
  ) throws -> Cells {
    var pending = [(Int, DeferredCell)]()
    for (r, row) in rows.enumerated() {
      for (c, value) in row.enumerated() where columns?.contains(c) ?? true {
        if let ref = value as? DeferredCell {
          guard c == ref.column, !job.isEmpty, tableCache == nil || ref.sourcePage != nil
          else { throw PierError(L("ui.invalid_result")) }
          remaining -= ref.inlineBytes + 24
          pending.append((r, ref))
        } else {
          remaining -= cellText(value).utf8.count + 24
        }
        guard remaining >= 0 else { throw PierError(overflow) }
      }
    }
    var result = rows
    for (r, ref) in pending {
      let stream = FieldStream(source: self, ref: ref)
      result[r][ref.column] = try stream.value(progress: progress, fetch: fetch)
    }
    return result
  }
}

/// 查询结果只读缓存。按需表字段首次取值时携带原键查询，服务核对摘要后固定缓存。
/// 两种读取都使用发布时的物理坐标，不使用排序或筛选后的行号。
struct FieldStream {
  let source: ResultPage
  let ref: DeferredCell
  static let chunkSize = 256 << 10
  static let textPage = 32 << 10
  typealias Fetch = (Object) throws -> Any

  private func read(
    _ range: Range<Int>, progress: Progress? = nil, fetch: Fetch?, reporting: Bool = false,
    consume: (Data) throws -> Void
  ) throws {
    guard range.lowerBound >= 0, range.upperBound <= ref.bytes else {
      throw PierError(L("ui.invalid_result"))
    }
    let load = fetch ?? { try RPC.readResult($0, progress: progress) }
    var offset = range.lowerBound
    while offset < range.upperBound {
      if progress?.isCancelled == true { throw CancellationError() }
      let length = min(Self.chunkSize, range.upperBound - offset)
      let data = try autoreleasepool { () throws -> Data in
        var request: Object = [
          "op": "cell", "job": source.job, "set": source.set, "page": ref.sourcePage ?? source.page,
          "row": ref.row, "column": ref.column, "offset": offset, "length": length,
        ]
        if let lookup = ref.lookup, offset == range.lowerBound {
          guard source.tableCache != nil, ref.sourcePage != nil else { throw PierError(L("row.stale")) }
          request["op"] = "desktop.1.tableField"
          request["sql"] = lookup.sql
          request["prefix"] = lookup.prefix
          request["bytes"] = ref.bytes
          request["binary"] = ref.kind == .binary
        }
        guard
          let reply = try load(request) as? Object,
          let start = reply["offset"] as? NSNumber, CFGetTypeID(start) != CFBooleanGetTypeID(),
          let size = reply["bytes"] as? NSNumber, CFGetTypeID(size) != CFBooleanGetTypeID(),
          start == NSNumber(value: offset), size == NSNumber(value: ref.bytes),
          let content = Data(base64Encoded: reply.str("data")), content.count == length
        else { throw PierError(L("ui.invalid_result")) }
        return content
      }
      if progress?.isCancelled == true { throw CancellationError() }
      try consume(data)
      offset += data.count
      if reporting { progress?.completedUnitCount = Int64(offset - range.lowerBound) }
    }
  }

  func data(_ range: Range<Int>, progress: Progress? = nil, fetch: Fetch? = nil) throws -> Data {
    var data = Data()
    try read(range, progress: progress, fetch: fetch) { data.append($0) }
    return data
  }

  func value(progress: Progress? = nil, fetch: Fetch? = nil) throws -> Any {
    let raw = try data(0..<ref.bytes, progress: progress, fetch: fetch)
    switch ref.kind {
    case .text:
      guard let text = String(exactBytes: raw), !raw.contains(0) else {
        if let lookup = ref.lookup {
          return BinaryCell(description: "base64:" + raw.base64EncodedString(), textStorage: lookup.lite)
        }
        throw PierError(L("field.utf8"))
      }
      return text
    case .binary, .encodedText:
      return BinaryCell(
        description: "base64:" + raw.base64EncodedString(), textStorage: ref.kind == .encodedText)
    }
  }

  /// A UTF-8 scalar belongs to the block containing its leading byte. Read
  /// up to three extra bytes so crossing a boundary never loses a scalar.
  func preview(page: Int, hex: Bool, progress: Progress? = nil, fetch: Fetch? = nil) throws
    -> String
  {
    let size = hex ? FieldCodec.hexPage : Self.textPage
    guard page >= 0, ref.bytes > 0, page <= (ref.bytes - 1) / size else {
      throw PierError(L("ui.invalid_result"))
    }
    let start = page * size
    let end = min(start + size, ref.bytes)
    let raw = try data(
      start..<min(ref.bytes, end + (hex ? 0 : 3)), progress: progress, fetch: fetch)
    if hex { return FieldCodec.dump(raw, page: 0, base: start) }
    var a = 0
    var b = end - start
    if start > 0 {
      while a < min(3, b), raw[a] & 0xC0 == 0x80 { a += 1 }
    }
    while b < raw.count, raw[b] & 0xC0 == 0x80 { b += 1 }
    guard let text = String(exactBytes: raw[a..<b]) else {
      throw PierError(L("field.utf8"))
    }
    return text
  }

  func streamOriginal(progress: Progress, consume: (Data) throws -> Void) throws {
    try read(0..<ref.bytes, progress: progress, fetch: nil, consume: consume)
  }

  func save(to output: AtomicOutput, progress: Progress, fetch: Fetch? = nil) throws {
    try output.save(progress: progress) { file in
      try read(0..<ref.bytes, progress: progress, fetch: fetch, reporting: true) {
        try file.write(contentsOf: $0)
      }
    }
  }
}

extension Array where Element == [Any] {
  var containsDeferred: Bool { contains { $0.contains { $0 is DeferredCell } } }
}
