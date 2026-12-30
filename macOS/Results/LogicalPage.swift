import Foundation

/// 一个显示页可以分段传输。只在后台队列解码；执行期间只取已显示前缀之后的行。
struct LogicalPage {
  static let sizes = [100, 250, 500, 1000]
  let header: Object
  let rows: Cells
  let offset: Int

  /// 元数据按物理页读取。已有下一页就直接取；刚读完首批则立即等终态，
  /// 仅在上次读取没有进展时退避，兼容不支持等待或繁忙的后台。
  static func nextRead(done: Bool, buffered: Bool, advanced: Bool, total: Int, idle: TimeInterval)
    -> (delay: TimeInterval, observed: Int)?
  {
    if buffered { return (0, 0) }
    if done { return nil }
    return (advanced ? 0 : idle, total)
  }

  /// 后台一次只传一段。已发布但还没取完时，不按「等新行」的间隔轮询。
  var hasBufferedRows: Bool {
    guard !rows.isEmpty, !header.flag("done") else { return false }
    let capacity = header.num("effectiveSize")
    let available = header.num("count") - header.num("page") * capacity
    return offset + rows.count < min(capacity, available)
  }

  static func read(
    _ request: Object, lite: Bool, progress: Progress, first: Object? = nil,
    fetch: ResultFilter.ProjectionFetch = { try RPC.readResult($0, progress: $1) as? Object }
  ) throws -> LogicalPage {
    let size = request.num("pageSize"), page = request.num("page")
    let projected = request.str("op") == "projectPage"
    guard sizes.contains(size), (0..<2_000_000).contains(page) else { throw invalid() }
    var next = request
    var offset = request.num("offset")
    var rows = Cells(), seen = Set<[Int]>()
    var header: Object?
    var initial = first
    while true {
      guard !progress.isCancelled else { throw CancellationError() }
      let packet: Object
      if let data = initial {
        packet = data
        initial = nil
      } else {
        guard let data = try fetch(next, progress) else { throw PierError(L("ui.result_expired")) }
        packet = data
      }
      guard !progress.isCancelled else { throw CancellationError() }
      if packet.flag("waiting") {
        guard !projected, header == nil, request.flag("skipUnchanged"),
          packet["total"] as? Int == request["observed"] as? Int else { throw invalid() }
        return LogicalPage(header: packet, rows: [], offset: offset)
      }
      let limit = packet.num("pageLimit"), capacity = min(size, limit)
      let count = packet.num(projected ? "matches" : "count")
      guard (1...1000).contains(limit), (0...2_000_000).contains(count),
        packet["set"] as? Int == request["set"] as? Int, packet["page"] as? Int == page,
        packet.num("pageSize") == size, packet.num("effectiveSize") == capacity,
        packet["displayPages"] as? Int == (count + capacity - 1) / capacity,
        page == 0 || page * capacity < count, let start = packet["offset"] as? Int,
        start == min(offset + rows.count, capacity), !projected || packet.str("view") == request.str("view")
      else { throw invalid() }
      let length = min(capacity, count - page * capacity)
      if projected {
        guard packet["matches"] is Int, packet["deferred"] is Bool,
          packet.flag("deferred") || packet["deferredCells"] == nil else { throw invalid() }
      } else {
        guard packet["done"] is Bool, packet["error"] is NSNull || packet["error"] is String,
          let sets = packet["sets"] as? Int, (0...128).contains(sets),
          let total = packet["total"] as? Int, (count...2_000_000).contains(total),
          sets > request.num("set") || (sets == 0 && total == 0 && request.num("set") == 0)
        else { throw invalid() }
      }
      if let previous = header {
        guard packet.columns.elementsEqual(previous.columns, by: SQL.sameName),
          packet.num("pageLimit") == previous.num("pageLimit"),
          packet.num("pages") == previous.num("pages"), packet.num("count") == previous.num("count"),
          packet.flag("truncated") == previous.flag("truncated"),
          packet.flag("nonFinite") == previous.flag("nonFinite"),
          packet.num("matches") == previous.num("matches"), packet.flag("deferred") == previous.flag("deferred"),
          projected || (packet.flag("done") && packet.num("sets") == previous.num("sets")
            && packet.num("total") == previous.num("total") && packet.str("error") == previous.str("error"))
        else { throw invalid() }
      } else {
        var metadata = packet
        for key in ["rows", "sqliteTypes", "binaryCells", "origins", "deferredCells"] {
          metadata.removeValue(forKey: key)
        }
        header = metadata
      }
      if projected || packet.num("sets") > 0 {
        guard packet["count"] is Int, packet["pages"] is Int, packet["columns"] is [String],
          packet["truncated"] is Bool, (0...2_000_000).contains(packet.num("count")),
          (0...packet.num("count")).contains(packet.num("pages")),
          packet.num("count") <= packet.num("pages") * 250,
          let raw = packet["rows"] as? Cells, raw.count <= length - start,
          !raw.isEmpty || start == length else { throw invalid() }
        let decoded = try decode(packet, lite: lite, requireOrigins: projected, seen: &seen)
        rows.append(contentsOf: decoded)
      } else if packet["rows"] != nil || start != 0 { throw invalid() }
      offset = min(offset, capacity)
      // 接收中的下一段由下一次轮询读取，避免把两个不断变化的计数混成同一份快照。
      if offset + rows.count == length || (!projected && !packet.flag("done")) {
        guard let header else { throw invalid() }
        return LogicalPage(header: header, rows: rows, offset: offset)
      }
      next["offset"] = offset + rows.count
      next.removeValue(forKey: "includeAnalysis")
      next.removeValue(forKey: "skipUnchanged")
      next.removeValue(forKey: "waitMs")
    }
  }

  /// 延迟字段只能使用已验证的物理块号和块内行号，不能沿用显示页号。
  static func decode(_ packet: Object, lite: Bool, requireOrigins: Bool, seen: inout Set<[Int]>) throws -> Cells {
    let chunk = TypedRows(packet, lite: lite)
    guard chunk.validWidth, chunk.reliable || (lite && packet.flag("nonFinite")) else { throw invalid() }
    if !requireOrigins && packet["deferredCells"] == nil && packet["origins"] == nil { return chunk.rows }
    guard let origins = packet["origins"] as? [[Int]], origins.count == chunk.rows.count else { throw invalid() }
    var rows = chunk.rows
    for (row, location) in origins.enumerated() {
      guard location.count == 2, location[0] >= 0, location[0] < packet.num("pages"),
        (0..<250).contains(location[1]), seen.insert(location).inserted else { throw invalid() }
      guard packet["deferredCells"] != nil else { continue }
      for column in rows[row].indices {
        if let ref = rows[row][column] as? DeferredCell {
          var actual = DeferredCell(row: location[1], column: column, bytes: ref.bytes, kind: ref.kind)
          actual.sourcePage = location[0]
          rows[row][column] = actual
        }
      }
    }
    return rows
  }

  private static func invalid() -> PierError { PierError(L("ui.invalid_result")) }
}
