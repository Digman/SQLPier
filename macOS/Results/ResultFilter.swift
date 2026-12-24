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
  var pages: Int { groups.count }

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
    var first = Cells()
    var visited = 0
    var parts = [Part]()
    var size = 0
    var slots = 0
    var start = 0
    while start < snapshot.pages {
      let indices = Array(start..<min(start + 250, snapshot.pages))
      try snapshot.read(indices, progress: progress, fetch: fetch) { page, rows, deferred in
        visited += rows.count
        guard visited <= snapshot.count else { throw PierError(L("ui.invalid_result")) }
        result.deferred = result.deferred || deferred
        if let condition, !ColumnFilter.loaded(condition.column, rows: rows) {
          throw PierError(L("grid.deferredCondition"))
        }
        for (slot, row) in rows.enumerated() {
          guard ColumnFilter.includes(row, search: search, condition: condition) else { continue }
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
      start += indices.count
    }
    guard !progress.isCancelled else { throw CancellationError() }
    guard visited == snapshot.count else { throw PierError(L("ui.result_expired")) }
    if !parts.isEmpty { result.groups.append(parts) }
    return (result, first)
  }

  /// Only fetch pages which supplied matches. This also handles sparse hits,
  /// where one display page needs rows from many nonconsecutive cached pages.
  func rows(at page: Int, progress: Progress, fetch: Fetch = RPC.cachedPages) throws -> Cells {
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
          guard page.flag("done"), page["error"] is NSNull,
            page["page"] as? Int == index, page.num("pages") == pages, page.num("count") == count,
            page.num("sets") > source.set, page.flag("truncated") == truncated,
            page.columns.elementsEqual(names, by: SQL.sameName),
            (1...250).contains(page.rows.count)
          else { throw PierError(L("ui.result_expired")) }
          let chunk = TypedRows(page, lite: lite)
          guard chunk.validWidth, chunk.reliable == typed else {
            throw PierError(L("ui.invalid_result"))
          }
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
