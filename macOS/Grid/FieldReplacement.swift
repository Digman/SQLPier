import Foundation

/// 草稿只记住用户选定的文件身份。传输结束前不发送 DML，失败不会写入已传前缀。
struct FieldReplacement {
  let id = UUID()
  let file: TransferFile
  let binary: Bool
  let original: FieldStream?
  var title: String {
    let size = ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
    return L("field.stagedFile", ["name": file.url.lastPathComponent, "size": size])
  }
}

enum FieldParameter {
  static let uploadLimit = 512 << 20

  case file(TransferFile, binary: Bool)
  case original(FieldStream)
  case bytes(Data, text: Bool = false)

  var text: Bool {
    switch self {
    case .file(_, let binary): return !binary
    case .original(let stream): return stream.ref.kind != .binary
    case .bytes(_, let text): return text
    }
  }

  var count: Int {
    switch self {
    case .file(let file, _): return Int(file.size)
    case .original(let stream): return stream.ref.bytes
    case .bytes(let bytes, _): return bytes.count
    }
  }

  func send(progress: Progress, consume: (Data) throws -> Void) throws {
    switch self {
    case .original(let stream): try stream.streamOriginal(progress: progress, consume: consume)
    case .bytes(let data, _):
      for start in stride(from: 0, to: data.count, by: FieldStream.chunkSize) {
        try consume(data.subdata(in: start..<min(start + FieldStream.chunkSize, data.count)))
      }
    case .file(let file, let binary):
      let input = try file.open()
      defer { try? input.close() }
      var remaining = count
      var carry = Data()
      while remaining > 0 {
        if progress.isCancelled { throw CancellationError() }
        guard let block = try input.read(upToCount: min(FieldStream.chunkSize, remaining)), !block.isEmpty
        else { throw PierError(L("dataRun.changed")) }
        remaining -= block.count
        if !binary {
          let data = carry + block
          let maxDrop = remaining == 0 ? 0 : min(3, data.count)
          guard let drop = (0...maxDrop).first(where: { String(bytes: data.dropLast($0), encoding: .utf8) != nil })
          else { throw PierError(L("field.utf8")) }
          carry = Data(data.suffix(drop))
        }
        try file.verify(input)
        try consume(block)
      }
      try file.verify(input)
    }
  }

  static func upload(_ params: [Self], frame: Object, progress: Progress,
    send: (Object) throws -> Any = RPC.call) throws {
    var offset = 0
    let sizes = params.map(\.count)
    let total = sizes.reduce(0, +)
    guard (1...uploadLimit).contains(total) else { throw PierError(L("field.uploadLimit")) }
    progress.totalUnitCount = Int64(total)
    for param in params {
      try param.send(progress: progress) { block in
        if progress.isCancelled { throw CancellationError() }
        var request = frame
        if offset == 0 {
          request["sizes"] = sizes
          request["textParameters"] = params.map(\.text)
        }
        request["data"] = block.base64EncodedString()
        request["offset"] = offset
        guard let reply = try send(request) as? Object, reply.strictInt("next") == offset + block.count else {
          throw PierError(L("ui.invalid_result"))
        }
        offset += block.count
        progress.completedUnitCount = Int64(offset)
      }
    }
    guard offset == total else { throw PierError(L("dataRun.changed")) }
    if progress.isCancelled { throw CancellationError() }
  }
}

extension GridEditing.Draft {
  /// 文件和原值均用位置参数；普通修改与文件替换始终合并在同一条受保护的 UPDATE。
  func savePlan() throws -> (sql: String, expected: Int, parameters: [FieldParameter]) {
    if replacements.isEmpty {
      let plan = try model.plan()
      return (plan.sql, plan.expected, [])
    }
    guard model.action == .update, !model.batch, !model.keys.isEmpty else { throw PierError(L("row.stale")) }
    let names = model.columns.map(\.name)
    let writer = RowStatements(target: model.target, names: names, keys: model.keys, lite: model.lite,
      types: model.columns.map(\.type))
    var sets = [String](), originals = [String](), checked = [Int]()
    var newValues = [FieldParameter](), oldValues = [FieldParameter]()
    var inlineBytes = 0
    for i in names.indices {
      let column = model.columns[i]
      let key = SQL.ident(names[i])
      guard let change = replacements[i] else {
        let assignment = try model.assignment(at: i)
        if let next = assignment?.literalValue ?? column.original {
          inlineBytes += next.pageBytes(lite: model.lite, inlineLimit: model.inlineLimit)
        }
        if let assignment {
          let numeric = assignment.literalValue.flatMap { writer.number(i)?.literal($0) }
          sets.append(key + " = " + (numeric ?? assignment.sql(lite: model.lite)))
          checked.append(i)
        }
        continue
      }
      guard !column.primary, !column.rule.generated, model.inputs[i].mode == .omit,
        [.text, .binary].contains(column.rule.type) else { throw PierError(L("row.stale")) }
      if change.file.size == 0 {
        let check = try change.file.open()
        try check.close()
        sets.append(key + (change.binary ? " = X''" : " = ''"))
      } else {
        let expression = model.lite || change.binary ? "?" : "CONVERT(? USING utf8mb4)"
        sets.append("\(key) = \(expression)")
        newValues.append(.file(change.file, binary: change.binary))
      }
      if change.file.size < model.inlineLimit {
        let bytes = Int(change.file.size)
        inlineBytes += 7 + (bytes + 2) / 3 * 4
      }
      let binary: Bool
      if let stream = change.original {
        guard stream.ref.column == i else { throw PierError(L("row.stale")) }
        oldValues.append(.original(stream))
        binary = stream.ref.kind == .binary
      } else if let old = column.original {
        if case .number = old {
          checked.append(i)
          continue
        }
        if old == .null || old.byteCount == 0 {
          checked.append(i)
          continue
        }
        if case .binary = old { binary = true } else { binary = false }
        oldValues.append(.bytes(old.data, text: !binary))
      } else { throw PierError(L("large.requiresRead")) }
      if model.lite {
        originals.append("typeof(\(key)) = '\(binary ? "blob" : "text")' AND CAST(\(key) AS BLOB) = CAST(? AS BLOB)")
      } else {
        let lhs = binary ? key : "CONVERT(\(key) USING utf8mb4)"
        originals.append("CAST(\(lhs) AS BINARY) = CAST(? AS BINARY)")
      }
    }
    guard inlineBytes <= FieldCodec.rowLimit else { throw PierError(L("row.pageLimit")) }
    let match = try writer.match(model.columns.map(\.original), checking: checked)
    guard match.fits(bytes: RowBudget.bytes) else { throw PierError(L("field.sqlLimit")) }
    let predicate = RowMatch.conjunction([match.sql] + originals, lite: model.lite)
    let sql = "UPDATE \(model.target)\nSET " + sets.joined(separator: ",\n    ") + "\nWHERE (" + predicate + ");"
    guard sql.utf8.count <= RowBudget.bytes else { throw PierError(L("field.sqlLimit")) }
    let parameters = newValues + oldValues
    guard parameters.reduce(0, { $0 + $1.count }) <= FieldParameter.uploadLimit else {
      throw PierError(L("field.uploadLimit"))
    }
    return (sql, 1, parameters)
  }
}
