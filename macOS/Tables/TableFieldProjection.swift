import Foundation

/// 只放在当前表页。首次读按原始键核对记录，此后直接使用同一任务中的字节。
struct TableFieldLookup: Equatable {
  let column: String
  let target: String
  let predicate: String
  let prefix: String
  let lite: Bool

  // 同行字段共享行键，仅读取该格时才拼出完整查询。
  var sql: String { "SELECT \(SQL.ident(column)) FROM \(target) WHERE \(predicate) LIMIT 2" }
}

struct TableFieldProjection {
  let list: String
  let names: [String]
  private let shape: TableShape
  private let fields: Cells
  private let keys: [Int]
  private let candidates: [Int]
  private let projectedNames: [String]
  private let threshold: Int

  init?(shape: TableShape, fields: Cells, alias: Int?, unique: [Int], budget: Int = RowBudget.bytes) {
    let primary = RowKey.primary(fields)
    let keys = primary.isEmpty ? unique : primary
    guard !shape.view, !keys.isEmpty, !shape.database.isEmpty,
      fields.allSatisfy({ $0.count >= 6 && $0[0] is String && $0[1] is String }),
      keys.allSatisfy({ fields.indices.contains($0) && (!shape.lite || $0 == alias || cellText(fields[$0][2]) == "1") })
    else { return nil }
    let names = fields.map { cellText($0[0]) }
    let types = fields.map { cellText($0[1]).lowercased().prefix { $0.isLetter } }
    // SQLite 不靠列声明猜实际类型；普通列也可能存入 BLOB。整数主键始终原样取回。
    let candidates = fields.indices.filter { i in
      if keys.contains(i) { return false }
      let type = String(types[i])
      return shape.lite || type == "json" || type.hasSuffix("text") || type.hasSuffix("blob")
    }
    guard !candidates.isEmpty, fields.count + candidates.count <= (shape.lite ? 2000 : 4096),
      !fields.contains(where: { cellText($0[5]).uppercased().contains("INVISIBLE") }) else { return nil }
    let threshold = min(128 << 10, (2 << 20) / (fields.count + candidates.count))
    // 投影列不可以使用原名作为别名，否则 ORDER BY 会把所有长值当成 NULL 排序。
    var columns = names.map(SQL.ident)
    // SQLite 按文件编码计算字节数和前缀，驱动返回 UTF-8。UTF-16 文本键的实际
    // 传输长度可能超过内联上限，此时整行走表页缓存，不能依赖分块的键二次定位。
    let utf8 = "OCTET_LENGTH('x') = 1"
    let guards: [String] = shape.lite ? keys.filter { $0 != alias }.map { i in
      let key = columns[i]
      return "(typeof(\(key)) != 'text' OR \(utf8)) AND "
        + "(typeof(\(key)) NOT IN ('blob','text') OR OCTET_LENGTH(\(key)) < \(threshold))"
    } : []
    let keyGuard = guards.isEmpty ? "" : RowMatch.conjunction(guards, lite: shape.lite) + " AND "
    // 每个候选列的值和摘要都使用键条件。超出单条 SQL 预算时直接沿用完整页缓存。
    guard keyGuard.utf8.count * 2 * candidates.count <= budget else { return nil }
    var remaining = budget - 2 * (fields.count + candidates.count - 1)
      - columns.reduce(0) { $0 + $1.utf8.count }
    var wire = names
    var reserved = Set(names.map { $0.lowercased() })
    func wireAlias(_ name: String) -> String {
      var label = name
      while !reserved.insert(label).inserted { label += "_" }
      return label
    }
    for i in candidates {
      let key = columns[i]
      let blob = types[i].hasSuffix("blob")
      let value = shape.lite || blob ? key : "CONVERT(\(key) USING utf8mb4)"
      let bytes = "OCTET_LENGTH(\(value))"
      let eligible = shape.lite
        ? "(typeof(\(key)) = 'blob' OR (typeof(\(key)) = 'text' AND \(utf8))) AND " : ""
      let large = keyGuard + eligible + "\(bytes) >= \(threshold)"
      wire[i] = wireAlias("__pier_value_\(i)")
      columns[i] = "CASE WHEN \(large) THEN NULL ELSE \(key) END AS \(SQL.ident(wire[i]))"
      let label = wireAlias("__pier_\(i)")
      let marker: String
      if shape.lite {
        marker = "(CASE typeof(\(key)) WHEN 'blob' THEN 'b' ELSE 't' END) || \(bytes) || ':' || HEX(SUBSTR(CAST(\(key) AS BLOB),1,128))"
      } else {
        marker = "CONCAT('\(blob ? "b" : "t")',\(bytes),':',HEX(SUBSTRING(CAST(\(value) AS BINARY),1,128)))"
      }
      let summary = "CASE WHEN \(large) THEN \(marker) ELSE NULL END AS \(SQL.ident(label))"
      remaining -= columns[i].utf8.count - key.utf8.count + summary.utf8.count
      guard remaining >= 0 else { return nil }
      columns.append(summary)
      wire.append(label)
    }
    self.shape = shape
    self.fields = fields
    self.keys = keys
    self.names = names
    self.candidates = candidates
    self.projectedNames = wire
    self.threshold = threshold
    list = columns.joined(separator: ", ")
  }

  func decode(_ input: Cells, headers: [String], page: Int) throws -> Cells {
    let invalid = PierError(L("ui.invalid_result"))
    guard headers.elementsEqual(projectedNames, by: SQL.sameName) else { throw invalid }
    let target = shape.target
    return try input.enumerated().map { row, raw in
      guard raw.count == headers.count else { throw invalid }
      var values = Array(raw.prefix(names.count))
      var predicate: String?
      for (offset, i) in candidates.enumerated() {
        let metadata = raw[names.count + offset]
        if metadata is NSNull { continue }
        guard values[i] is NSNull, let marker = metadata as? String, marker.first == "t" || marker.first == "b",
          let end = marker.firstIndex(of: ":"), let count = Int(marker[marker.index(after: marker.startIndex)..<end]),
          count >= threshold, let prefix = RowMutation.decodeHex(String(marker[marker.index(after: end)...])),
          prefix.count == min(128, count) else { throw invalid }
        if predicate == nil {
          let terms = try keys.map { key -> RowMatch.Term in
            guard !(values[key] is NSNull), !(values[key] is DeferredCell) else { throw PierError(L("row.needKey")) }
            return .init(names[key], FieldValue(values[key]), number: shape.lite ? nil : MySQLNumber(cellText(fields[key][1])))
          }
          let match = RowMatch(target: shape.target, lite: shape.lite, keyCount: keys.count, terms: terms)
          guard match.keySize < RowBudget.bytes else { throw PierError(L("field.sqlLimit")) }
          predicate = match.key
        }
        let kind: DeferredCell.Kind = marker.first == "b" ? .binary : .text
        guard let predicate else { throw invalid }
        var ref = DeferredCell(row: row, column: i, bytes: count, kind: kind, sourcePage: page)
        if kind == .text && !prefix.contains(0) {
          for cut in 0...3 {
            if let text = String(exactBytes: prefix.dropLast(cut)) { ref.preview = text; break }
          }
        }
        ref.lookup = TableFieldLookup(column: names[i], target: target, predicate: predicate,
          prefix: prefix.base64EncodedString(), lite: shape.lite)
        values[i] = ref
      }
      return values
    }
  }
}
