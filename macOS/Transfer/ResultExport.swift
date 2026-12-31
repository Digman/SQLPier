import Foundation

/// Export either an exact snapshot of the visible selection or the pages
/// of one completed result. Never execute the original SQL to fetch more.
struct ResultExport {
  let source: ResultPage
  let names: [String]
  let indexes: IndexSet
  let snapshot: Cells
  let typed: Bool
  let allPages: Int?
  let expected: Int
  let truncated: Bool
  // 表格拖动列只改变输出顺序，读取延迟值必须使用原列号。
  var columnOrder: [Int]?
  var outputColumns: [Int] { columnOrder ?? Array(indexes) }

  func write(
    _ format: ResultFile, to outputFile: AtomicOutput, progress: Progress,
    fetch: FieldStream.Fetch? = nil
  ) throws -> Int {
    var count = 0
    try outputFile.save(progress: progress) { file in
      count = try stream(format, progress: progress, fetch: fetch) {
        try file.write(contentsOf: Data($0.utf8))
      }
    }
    return count
  }

  /// Copy from already-fetched pages. Do not publish a prefix when a page
  /// expires, the helper reports truncation, or the output exceeds the limit.
  func clipboardText(
    _ format: ResultFile, progress: Progress, limit: Int = 16 << 20,
    fetch: FieldStream.Fetch? = nil
  ) throws -> String {
    guard !truncated else { throw PierError(L("grid.incomplete")) }
    var text = ""
    _ = try stream(format, progress: progress, fetch: fetch, copyLimit: limit) { part in
      guard part.utf8.count <= limit - text.utf8.count else {
        throw PierError(L("grid.copyLimit"))
      }
      text += part
    }
    return text
  }

  private func stream(
    _ format: ResultFile, progress: Progress, fetch: FieldStream.Fetch?, copyLimit: Int? = nil,
    emit: (String) throws -> Void
  ) throws -> Int {
    let order = outputColumns
    guard !indexes.isEmpty, indexes.allSatisfy(names.indices.contains),
      order.count == indexes.count, columnOrder == nil || IndexSet(order) == indexes,
      order.map({ names[$0] }).elementsEqual(
        format.columns, by: { $0.utf8.elementsEqual($1.utf8) }),
      expected >= 0
    else { throw PierError(L("ui.invalid_result")) }
    var output = format
    func page(_ rows: Cells, typed: Bool, id: ResultPage) throws {
      guard rows.allSatisfy({ $0.count == names.count }) else {
        throw PierError(L("ui.invalid_result"))
      }
      if let copyLimit {
        // Avoid fetching a deferred field that alone exceeds the entire
        // clipboard budget. The encoded byte count is checked again on emit.
        for row in rows {
          for index in indexes {
            if let value = row[index] as? DeferredCell, value.inlineBytes > copyLimit {
              throw PierError(L("grid.copyLimit"))
            }
          }
        }
      }
      // 含分块字段的表页逐行输出，不同时展开整页的原始值和 Base64。
      func write(_ batch: Cells) throws {
        var remaining = 64 << 20
        let loaded = try id.resolve(
          batch, columns: indexes, remaining: &remaining,
          overflow: L("file.pageLimit"), progress: progress, fetch: fetch)
        let selected = loaded.map { row in order.map { row[$0] } }
        let block = try output.append(selected, typed: typed)
        if progress.isCancelled { throw CancellationError() }
        try emit(block)
        progress.completedUnitCount = Int64(output.count)
      }
      if id.tableCache != nil {
        for row in rows { try autoreleasepool { try write([row]) } }
      } else {
        try write(rows)
      }
    }
    progress.totalUnitCount = Int64(expected)
    try emit(try output.start())
    if let pages = allPages {
      let cached = ResultFilter.Snapshot(source: source, names: names, pages: pages, count: expected,
        lite: format.lite, typed: typed, truncated: truncated)
      let read: ResultFilter.Fetch = { source, indices, progress in
        guard let fetch else { return try RPC.cachedPages(source, indices: indices, progress: progress) }
        guard let index = indices.first, let value = try fetch([
          "op": "page", "typed": true, "job": source.job, "set": source.set, "page": index,
        ]) as? Object else { throw PierError(L("ui.invalid_result")) }
        return [value]
      }
      try cached.readAll(progress: progress, fetch: read) { index, rows, _ in
        try autoreleasepool {
          try page(rows, typed: typed, id: ResultPage(job: source.job, set: source.set, page: index))
        }
      }
    } else {
      try page(snapshot, typed: typed, id: source)
    }
    guard output.count == expected else { throw PierError(L("file.incomplete")) }
    if progress.isCancelled { throw CancellationError() }
    try emit(try output.finish())
    return output.count
  }
}
