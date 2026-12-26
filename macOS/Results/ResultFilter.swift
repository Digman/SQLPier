import Foundation

/// A search operates only on one completed, immutable result set. Source page
/// numbers stay independent of the compacted pages shown by the grid.
struct ResultFilter {
  struct Snapshot {
    let source: ResultPage
    let names: [String]
    let pages: Int
    let count: Int
    let lite: Bool
    let typed: Bool
    let truncated: Bool
    var pageSize: Int? = nil
    var pageLimit = 1000
  }

  typealias Fetch = (ResultPage, [Int], Progress) throws -> [Object]
  private struct Part {
    let page: Int
    var slots: [UInt8]
  }
  let snapshot: Snapshot
  private var groups = [[Part]]()
  private(set) var count = 0
  private(set) var deferred = false
  private var projection: ProjectionView?
  var pages: Int { projection?.pages ?? groups.count }
  var canResize: Bool { projection?.snapshot.pageSize != nil }

  /// The first display page is retained during the scan. All later pages are
  /// just physical row positions. A failed/incomplete scan publishes nothing.
  static func scan(
    _ snapshot: Snapshot, search: String, condition: ColumnFilter?, progress: Progress,
    fetch: Fetch = RPC.cachedPages
  ) throws -> (index: ResultFilter, first: Cells) {
    guard (1...2_000_000).contains(snapshot.count),
      (1...snapshot.count).contains(snapshot.pages), !snapshot.names.isEmpty
    else { throw PierError(L("ui.invalid_result")) }
    if let condition {
      guard snapshot.names.indices.contains(condition.column),
        SQL.sameName(snapshot.names[condition.column], condition.name)
      else { throw PierError(L("ui.invalid_result")) }
    }
    var result = ResultFilter(snapshot: snapshot)
    let uppercaseSearch = search.uppercased()
    var first = Cells()
    var visited = 0
    var parts = [Part]()
    var size = 0
    var slots = 0
    try snapshot.readAll(progress: progress, fetch: fetch) { page, rows, deferred in
      visited += rows.count
      guard visited <= snapshot.count else { throw PierError(L("ui.invalid_result")) }
      result.deferred = result.deferred || deferred
      if let condition, !ColumnFilter.loaded(condition.column, rows: rows) {
        throw PierError(L("grid.deferredCondition"))
      }
      for (slot, row) in rows.enumerated() {
        guard ColumnFilter.includes(row, uppercaseSearch: uppercaseSearch, condition: condition)
        else { continue }
        if parts.last?.page != page { parts.append(Part(page: page, slots: [])) }
        parts[parts.count - 1].slots.append(UInt8(slot))
        result.count += 1
        if result.groups.isEmpty { first.append(row) }
        slots += 1
        for cell in row {
          size +=
            (cell as? String)?.utf8.count ?? (cell as? BinaryCell)?.description.utf8.count ?? 16
        }
        if slots == 250 || size >= 256 << 10 {
          result.groups.append(parts)
          parts = []
          size = 0
          slots = 0
        }
      }
      progress.completedUnitCount = Int64(page + 1)
    }
    guard !progress.isCancelled else { throw CancellationError() }
    guard visited == snapshot.count else { throw PierError(L("ui.result_expired")) }
    if !parts.isEmpty { result.groups.append(parts) }
    return (result, first)
  }

  /// Only fetch pages which supplied matches. This also handles sparse hits,
  /// where one display page needs rows from many nonconsecutive cached pages.
  func rows(at page: Int, size: Int? = nil, progress: Progress, fetch: Fetch = RPC.cachedPages) throws -> Cells {
    if let projection {
      return try projection.page(page, progress: progress, size: canResize ? size : nil)
    }
    guard groups.indices.contains(page) else { throw PierError(L("ui.invalid_result")) }
    let parts = groups[page]
    var output = Cells()
    var cursor = 0
    try snapshot.read(parts.map(\.page), progress: progress, fetch: fetch) { index, rows, _ in
      guard parts[cursor].page == index else { throw PierError(L("ui.invalid_result")) }
      for slot in parts[cursor].slots {
        guard rows.indices.contains(Int(slot)) else { throw PierError(L("ui.result_expired")) }
        output.append(rows[Int(slot)])
      }
      cursor += 1
    }
    return output
  }
}

extension ResultFilter.Snapshot {
  /// 复用筛选读取的页身份、列和类型校验；普通翻页只读取指定的一页。
  func pageRows(_ page: Int, progress: Progress) throws -> Cells {
    if let pageSize {
      let request: Object = ["op": "resultPage", "job": source.job, "set": source.set,
        "page": page, "pageSize": pageSize]
      let result = try LogicalPage.read(request, lite: lite, progress: progress)
      let data = result.header
      guard data.flag("done"), data["error"] is NSNull, data.num("sets") > source.set,
        data.num("pages") == pages, data.num("count") == count, data.num("pageLimit") == pageLimit,
        data.flag("nonFinite") == !typed,
        data.flag("truncated") == truncated, data.columns.elementsEqual(names, by: SQL.sameName)
      else { throw PierError(L("ui.result_expired")) }
      return result.rows
    }
    let request: Object = ["op": "page", "job": source.job, "set": source.set, "page": page, "typed": true]
    guard let value = try RPC.readResult(request, progress: progress) as? Object else {
      throw PierError(L("ui.invalid_result"))
    }
    return try validatedRows(value, page: page).rows
  }

  private func validatedRows(_ data: Object, page: Int) throws -> TypedRows {
    guard data.flag("done"), data["error"] is NSNull,
      data["page"] as? Int == page, data.num("pages") == pages, data.num("count") == count,
      data.num("sets") > source.set, data.flag("truncated") == truncated,
      data.columns.elementsEqual(names, by: SQL.sameName), (1...250).contains(data.rows.count)
    else { throw PierError(L("ui.result_expired")) }
    let chunk = TypedRows(data, lite: lite)
    guard chunk.validWidth, chunk.reliable == typed else { throw PierError(L("ui.invalid_result")) }
    return chunk
  }

  /// 每次最多请求 250 页。后台可以只返回前缀，因此下一次从实际返回的末页继续。
  func readAll(progress: Progress, fetch: ResultFilter.Fetch,
    consume: (Int, Cells, Bool) throws -> Void) throws {
    guard pages >= 0, pages <= count else { throw PierError(L("ui.invalid_result")) }
    for start in stride(from: 0, to: pages, by: 250) {
      let indices = Array(start..<min(start + 250, pages))
      try read(indices, progress: progress, fetch: fetch, consume: consume)
    }
  }

  fileprivate func read(
    _ indices: [Int], progress: Progress, fetch: ResultFilter.Fetch,
    consume: (Int, Cells, Bool) throws -> Void
  ) throws {
    var offset = 0
    while offset < indices.count {
      if progress.isCancelled { throw CancellationError() }
      try autoreleasepool {
        let batch = try fetch(source, Array(indices[offset...]), progress)
        guard !batch.isEmpty, batch.count <= indices.count - offset else {
          throw PierError(L("ui.invalid_result"))
        }
        for page in batch {
          if progress.isCancelled { throw CancellationError() }
          let index = indices[offset]
          let chunk = try validatedRows(page, page: index)
          let deferred = page["deferredCells"] != nil
          var rows = chunk.rows
          if deferred {
            for r in rows.indices {
              for c in rows[r].indices {
                if var ref = rows[r][c] as? DeferredCell {
                  ref.sourcePage = index
                  rows[r][c] = ref
                }
              }
            }
          }
          try consume(index, rows, deferred)
          offset += 1
        }
      }
    }
    if progress.isCancelled { throw CancellationError() }
  }
}
struct CacheOrder: Equatable {
  let column: Int
  let ascending: Bool
}

extension ResultFilter {
  typealias ProjectionFetch = (Object, Progress) throws -> Object?

  /// The local daemon builds the display order from an immutable job. A
  /// missing handshake can only fall back to reading the original pages.
  /// Never try to repeat SQL or silently downgrade global sorting to one page.
  static func project(
    _ snapshot: Snapshot, search: String, condition: ColumnFilter?, order: CacheOrder?,
    progress: Progress, fetch: @escaping ProjectionFetch = exchange,
    release: @escaping (Object) -> Void = releaseView
  ) throws -> (index: ResultFilter, first: Cells) {
    guard !progress.isCancelled else { throw CancellationError() }
    var query: Object = [
      "set": snapshot.source.set, "columns": snapshot.names, "pages": snapshot.pages,
      "count": snapshot.count, "lite": snapshot.lite, "truncated": snapshot.truncated,
      "search": search,
    ]
    if let condition {
      guard snapshot.names.indices.contains(condition.column),
        SQL.sameName(snapshot.names[condition.column], condition.name)
      else { throw PierError(L("ui.invalid_result")) }
      let kind: String
      switch condition.operand {
      case .null: kind = "null"
      case .text: kind = "text"
      case .number: kind = "number"
      case .encodedText: kind = "encodedText"
      case .binary: kind = "binary"
      }
      query["condition"] = [
        "column": condition.column,
        "op": String(condition.condition.rawValue.dropFirst("grid.".count)),
        "kind": kind, "value": kind == "null" ? "" : condition.operand.raw,
      ] as Object
    }
    if let order {
      guard snapshot.names.indices.contains(order.column) else { throw PierError(L("ui.invalid_result")) }
      query["order"] = ["column": order.column, "ascending": order.ascending] as Object
    }
    var request: Object = ["op": "project", "job": snapshot.source.job, "projection": query]
    if let size = snapshot.pageSize { request["pageSize"] = size }
    guard snapshot.typed || snapshot.pageSize != nil, let reply = try fetch(request, progress) else {
      if order != nil { throw PierError(L("cache.sortUnavailable")) }
      if snapshot.pageSize != nil { throw PierError(L("ui.result_expired")) }
      return try scan(snapshot, search: search, condition: condition, progress: progress)
    }
    let view = try ProjectionView(reply, snapshot: snapshot, fetch: fetch, release: release)
    var index = ResultFilter(snapshot: snapshot)
    index.projection = view
    index.count = view.matches
    index.deferred = view.deferred
    let first = try view.page(0, progress: progress, first: reply)
    guard !progress.isCancelled else { throw CancellationError() }
    progress.completedUnitCount = Int64(snapshot.pages)
    return (index, first)
  }

  private static func exchange(_ request: Object, progress: Progress) throws -> Object? {
    if progress.isCancelled { throw CancellationError() }
    guard let response = try DesktopChannelPool.shared.exchange(
      RPC.frame(request), progress: progress)
    else { return nil }
    if !response.flag("ok") && response.str("error") == "Unloaded projection column" {
      throw PierError(L("cache.unloaded"))
    }
    guard let value = try RPC.checkedReply(response) as? Object else {
      throw PierError(L("ui.invalid_result"))
    }
    return value
  }

  private static func releaseView(_ request: Object) {
    // Never relaunch a stopped helper just to forget a temporary index.
    DispatchQueue.global(qos: .utility).async {
      guard let packet = try? RPC.frame(request) else { return }
      _ = try? DesktopChannelPool.shared.exchange(packet, progress: nil)
    }
  }
}

/// Every copy shares the same lease. A late release is harmless because
/// the backend compares both job and view before dropping any positions.
private final class ProjectionView {
  let snapshot: ResultFilter.Snapshot
  let id: String
  let pages: Int
  let matches: Int
  let deferred: Bool
  private let fetch: ResultFilter.ProjectionFetch
  private let release: (Object) -> Void

  init(
    _ data: Object, snapshot: ResultFilter.Snapshot,
    fetch: @escaping ResultFilter.ProjectionFetch, release: @escaping (Object) -> Void
  ) throws {
    guard UUID(uuidString: data.str("view")) != nil,
      let pages = data["displayPages"] as? Int, let matches = data["matches"] as? Int,
      let deferred = data["deferred"] as? Bool,
      (0...snapshot.count).contains(matches), (0...matches).contains(pages),
      matches <= pages * (snapshot.pageSize ?? 250), (pages == 0) == (matches == 0)
    else { throw PierError(L("ui.invalid_result")) }
    self.snapshot = snapshot
    self.id = data.str("view")
    self.pages = pages
    self.matches = matches
    self.deferred = deferred
    self.fetch = fetch
    self.release = release
  }

  deinit {
    release(["op": "projectRelease", "job": snapshot.source.job, "view": id])
  }

  func page(_ number: Int, progress: Progress, size: Int? = nil, first: Object? = nil) throws -> Cells {
    if progress.isCancelled { throw CancellationError() }
    var request: Object = [
      "op": "projectPage", "job": snapshot.source.job, "set": snapshot.source.set,
      "view": id, "page": number,
    ]
    if let size = size ?? snapshot.pageSize {
      request["pageSize"] = size
      let result = try LogicalPage.read(request, lite: snapshot.lite, progress: progress, first: first, fetch: fetch)
      try validate(result.header, number: number)
      guard result.header.num("pageLimit") == snapshot.pageLimit,
        result.header.flag("nonFinite") == !snapshot.typed else { throw PierError(L("ui.result_expired")) }
      return result.rows
    }
    guard first != nil || (0..<pages).contains(number) else { throw PierError(L("ui.invalid_result")) }
    guard let data = try first ?? fetch(request, progress) else { throw PierError(L("ui.result_expired")) }
    guard !progress.isCancelled else { throw CancellationError() }
    try validate(data, number: number)
    guard data["displayPages"] as? Int == pages, let values = data["rows"] as? Cells,
      values.count <= min(250, matches), (matches == 0) == values.isEmpty,
      deferred || data["deferredCells"] == nil else { throw PierError(L("ui.invalid_result")) }
    var seen = Set<[Int]>()
    return try LogicalPage.decode(data, lite: snapshot.lite, requireOrigins: true, seen: &seen)
  }

  private func validate(_ data: Object, number: Int) throws {
    guard data.str("view") == id, data["set"] as? Int == snapshot.source.set,
      data["page"] as? Int == number, data.num("pages") == snapshot.pages,
      data.num("count") == snapshot.count, data["matches"] as? Int == matches,
      data["deferred"] as? Bool == deferred, data["truncated"] as? Bool == snapshot.truncated,
      data.columns.elementsEqual(snapshot.names, by: SQL.sameName)
    else { throw PierError(L("ui.result_expired")) }
  }
}
