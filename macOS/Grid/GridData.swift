import AppKit

extension QueryPane {
  /// A typed table page is independent of the editor result. After a write,
  /// read on the same live connection so a manual transaction sees its values.
  func readTablePage(_ request: TablePreviewRequest, done: @escaping (Result<TablePreview, Error>) -> Void) {
    if sampleWriting || sampleChanged && (!canReadSample || !sampleReads.isEmpty) {
      done(.failure(PierError(L("tableChange.busy"))))
      return
    }
    let local =
      !lease.isEmpty && !sessionLost && !missingReceipt && !statusUnknown
      && SQL.sameName(dbName, request.shape.database)
      && (profile.str("id") == "demo" || closeRisk.mayRollback || gridEditing.returnTo != nil)
    if local && (!canReadSample || !sampleReads.isEmpty) {
      done(.failure(PierError(L("tableChange.busy"))))
      return
    }
    #if SQLPIER_UI_TESTS
      let send = sendTableRead
    #else
      let send = RPC.catalog
    #endif
    // 事务、示例与写后回读不能拿另一条连接补读。保留当前会话的完整快照。
    var plan = request
    if local { plan.projection = nil }
    let reader = CatalogReader(
      profile: profile, database: plan.shape.database, sql: plan.sql,
      borrowing: local ? (session, lease) : nil, typed: true, table: plan, send: send)
    var rows: Cells = []
    var remaining = 64 << 20
    if local { gridEditing.borrowed = reader }
    previewReader = reader
    // cancel() 会移除数据回调。由清理回调释放原队列，不能让新预览卡在旧任务后。
    reader.onFinish = { [weak self, weak reader] error in
      guard let reader else { return }
      if self?.gridEditing.borrowed === reader, reader.lostLease { self?.markDisconnected() }
      guard reader.wasCancelled else { return }
      if let self, self.gridEditing.borrowed === reader {
        self.gridEditing.borrowed = nil
        if error != nil { self.interruptSample() }
        self.workspace?.updateRun()
      }
      // 离屏时队列不交付数据，按读取器身份结束原标签的等待，再让队列释放槽位。
      if let self, self.previewReader === reader, self.previewStop != nil {
        self.finishStoppedPreview(error)
      }
      done(.failure(error ?? CancellationError()))
    }
    reader.start { [weak self] batch, finished, error in
      if remaining >= 0 {
        for row in batch {
          for value in row {
            remaining -=
              (value as? String)?.utf8.count
              ?? (value as? BinaryCell)?.description.utf8.count ?? 16
          }
        }
        if remaining >= 0 { rows += batch }
      }
      guard finished else { return }
      if self?.gridEditing.borrowed === reader {
        self?.gridEditing.borrowed = nil
        self?.workspace?.updateRun()
        if self?.previewLoading == false {
          DispatchQueue.main.async { [weak self] in self?.reconcilePreview() }
        }
      }
      if let error {
        done(.failure(error))
        return
      }
      guard remaining >= 0, reader.finalCount == nil || reader.finalCount == rows.count else {
        done(.failure(PierError(L("browse.clipped"))))
        return
      }
      do {
        var page = try plan.page(["columns": reader.headers, "rows": rows, "typed": reader.hasCellTypes])
        page.inlineLimit = reader.inlineLimit
        if page.rows.containsDeferred {
          guard let cache = reader.tableCache else { throw PierError(L("ui.invalid_result")) }
          page.cache = cache
        }
        done(.success(page))
      } catch { done(.failure(error)) }
    }
  }
}

/// Never derive a database key from the displayed string or the row number.
struct GridSource {
  let shape: TableShape
  let fields: Cells
  let keys: [Int]
  let preview: TablePreviewRequest?
  let revision: Int
  let connection: String
  let session: String
  let lease: String
  let job: String
  let request: Int
  let generation: Int
  let version: Int
  let page: Int
  let set: Int
  let inlineLimit: Int

  init?(_ tab: QueryPane) {
    guard let ws = tab.workspace, !tab.closedSession, !tab.sessionLost,
      !tab.profile.flag("readonly"), !tab.statusUnknown, !tab.missingReceipt,
      ws.profile.str("id") == tab.profile.str("id"),
      ws.profile.num("revision") == tab.profile.num("revision")
    else { return nil }
    if tab.mode == "classic.table_data" {
      guard let snapshot = tab.tableSnapshot,
        tab.previewActive || tab.gridEditing.draft?.source.preview == snapshot.request,
        snapshot.request.revision == tab.profile.num("revision"),
        snapshot.typed, !snapshot.request.shape.view, !snapshot.fields.isEmpty,
        snapshot.catalogState == .current
      else { return nil }
      preview = snapshot.request
      fields = snapshot.fields
      keys = snapshot.uniqueKey.isEmpty ? RowKey.primary(fields) : snapshot.uniqueKey
      shape = snapshot.request.shape
      inlineLimit = snapshot.inlineLimit
    } else {
      guard tab.mode.isEmpty, !tab.textMode, tab.typedPage, !tab.failed, tab.baseTableMetadata,
        !tab.job.isEmpty, !tab.lease.isEmpty, tab.filterIssue == nil, tab.grid.waitingRows == nil
      else { return nil }
      shape = TableShape(
        database: tab.dbName, table: tab.tableName, lite: tab.profile.lite, view: false)
      fields = tab.fields
      keys = tab.pk
      preview = nil
      inlineLimit = tab.inlineLimit
    }
    guard SQL.sameName(ws.database, shape.database), SQL.sameName(tab.dbName, shape.database) else {
      return nil
    }
    guard keys.allSatisfy(fields.indices.contains) else { return nil }
    job = tab.job
    session = tab.session
    lease = tab.lease
    connection = tab.profile.str("id")
    request = tab.requestNumber
    generation = tab.generation
    revision = tab.profile.num("revision")
    version = tab.gridVersion
    page = tab.page
    set = tab.set
  }

  func matches(_ tab: QueryPane) -> Bool {
    guard let current = GridSource(tab) else { return false }
    return matches(current)
  }

  func matches(_ current: GridSource) -> Bool {
    guard SQL.sameName(current.shape.target, shape.target),
      current.preview == preview, current.revision == revision, current.request == request,
      current.session == session, current.connection == connection,
      lease.isEmpty || current.lease == lease,
      current.generation == generation, current.job == job,
      preview != nil || (current.version == version && current.page == page && current.set == set)
    else { return false }
    return current.keys == keys && verification.matches(current.fields, step: 0)
  }

  var verification: RowVerification {
    RowVerification(shape: shape, fields: fields, keys: keys)
  }

  func mutation(_ action: RowMutation.Action, row: [Any]?) throws -> RowMutation {
    try RowMutation(
      action: action, target: shape.target, lite: shape.lite,
      fields: fields, keys: keys, row: row, inlineLimit: inlineLimit)
  }

  func deletion(_ rows: Cells) throws -> String {
    guard !rows.containsDeferred else { throw RowMutation.Issue("large.requiresRead") }
    let statement = RowStatements(
      target: shape.target, names: fields.map { cellText($0[0]) },
      keys: keys, lite: shape.lite, types: fields.map { cellText($0[1]) })
    return try statement.delete(rows.map { $0.map(FieldValue.init) })
  }
}

extension RowMutation {
  /// Only the active row has a working copy. Raw pages and their keys stay
  /// untouched until the server acknowledges the statement and we reload.
  func displayValue(at i: Int) -> FieldValue? {
    let input = inputs[i]
    switch input.mode {
    case .omit: return action == .update ? columns[i].original : nil
    case .source: return columns[i].original
    case .databaseDefault: return nil
    case .null: return .null
    case .text: return .text(input.text)
    case .hex: return Self.decodeHex(input.text).map(FieldValue.binary)
    case .emptyBytes: return .binary(Data())
    }
  }

  mutating func stage(_ input: Input, at i: Int) {
    inputs[i] = input
    if action == .update {
      do {
        if try assignment(at: i) == nil { inputs[i] = initial[i] }
      } catch {
        // Keep malformed input in the draft until corrected or cancelled.
      }
    }
  }

  func needsSheet(_ i: Int) -> Bool {
    let c = columns[i]
    if [.binary, .json, .bits, .vector, .spatial].contains(c.rule.type) { return true }
    let type = c.type.uppercased().prefix { $0.isLetter }
    if !lite && ["TEXT", "MEDIUMTEXT", "TINYTEXT", "LONGTEXT", "CLOB"].contains(String(type)) {
      return true
    }
    guard let value = displayValue(at: i) else { return false }
    return value.binary || value.byteCount > 512 || value.raw.contains(where: \.isNewline)
      || (c.rule.type == .text && (value.raw.first == "{" || value.raw.first == "[")
        && FieldCodec.validJSON(value.data))
  }
}
