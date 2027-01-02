import AppKit

/// 只有列布局完全相同的读取才能共享。SQLite 的原始 notnull、rowid 别名和展示列各不相同。
enum SchemaPart: String {
  case fields, columns, tableColumns, indexes, indexDetails, keys, references, triggers, ddl, comment
  case encodings, options

  static func section(_ page: Int) -> Self {
    switch page {
    case 0: return .fields
    case 1: return .indexes
    case 2: return .keys
    case 3: return .triggers
    default: return .ddl
    }
  }

  static func info(_ section: InfoSection, lite: Bool) -> Self {
    switch section {
    case .fields: return .fields
    case .indexes: return lite ? .indexDetails : .indexes
    case .references: return lite ? .keys : .references
    case .ddl: return .ddl
    case .comment: return .comment
    }
  }
}

/// 主线程拥有缓存与订阅者，只有固定只读请求进入后台。失效的在途读取仍完成原通道的收尾，
/// 但不再接受新订阅者，也不能把结果放回缓存。时间以读取开始为准，命中不延长有效期。
final class SchemaStore {
  static let shared = SchemaStore()
  static let lifetime: TimeInterval = 60
  static let budget = 4 << 20, objectLimit = 256 << 10, capacity = 32
  typealias Reply = PreviewReadQueue.Completion

  struct Key: Hashable {
    let connection: String, revision: Int, refresh: Int, sample: String?
    let database: Data, table: Data, view: Bool, lite: Bool

    init(_ target: InfoTarget, session: String) {
      connection = target.connection
      revision = target.revision
      refresh = target.refresh
      sample = connection == "demo" ? session : nil
      database = Data(target.shape.database.utf8)
      table = Data(target.shape.table.utf8)
      view = target.shape.view
      lite = target.shape.lite
    }
    func matches(_ id: String, _ session: String?, _ shape: TableShape?) -> Bool {
      guard connection == id, session == nil || sample == session else { return false }
      guard let shape else { return true }
      return database.elementsEqual(shape.database.utf8) && table.elementsEqual(shape.table.utf8)
    }
  }

  private struct Snapshot {
    let data: Object, bytes: Int
  }
  private struct History {
    let time: TimeInterval
    var parts = [SchemaPart: Snapshot]()
    var bytes = 0
    var use: UInt64 = 0
  }
  private struct Request: Hashable {
    let key: Key, part: SchemaPart
  }
  private struct Consumer {
    let valid: () -> Bool, receive: Reply
  }
  private final class Flight {
    let request: Request, start: (@escaping Reply) -> Void, cacheable: Bool
    var consumers: [Consumer] = []
    var cancelled = false
    var lowPriority = false
    var time: TimeInterval = 0
    init(_ request: Request, cacheable: Bool, start: @escaping (@escaping Reply) -> Void) {
      self.request = request
      self.cacheable = cacheable
      self.start = start
    }
  }
  private var history = [Key: History]()
  private var flights = [Request: Flight]()
  private var live = [ObjectIdentifier: Flight]()
  private var serial = Set<String>()
  private var queue = [Flight]()
  private var tick: UInt64 = 0
  private let clock: () -> TimeInterval
  private var pressure: DispatchSourceMemoryPressure?
  private var usedService = false
  private let workspaces = NSHashTable<Workspace>.weakObjects()
  private struct PendingChange {
    let id: String, revision: Int, session: String?, tables: Set<Data>?
  }
  private var pendingChanges = [UUID: PendingChange]()
  private(set) var bytes = 0
  var count: Int { history.count }

  init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
    self.clock = clock
  }

  func attach(_ ws: Workspace) {
    if matching(ws.profile).contains(where: \.infoNeedsVerification) {
      ws.infoNeedsVerification = true
    }
    workspaces.add(ws)
  }

  func detach(_ ws: Workspace) {
    workspaces.remove(ws)
    let id = ws.profile.executionID, revision = ws.profile.num("revision")
    if !workspaces.allObjects.contains(where: { $0.profile.executionID == id && $0.profile.num("revision") == revision }) {
      invalidate(id, revision: revision)
    }
  }

  /// A saved profile can have several windows, or a new revision with a different server.
  func matching(_ profile: Object) -> [Workspace] {
    let id = profile.executionID, revision = profile.num("revision")
    guard id != "demo" else { return [] }
    return workspaces.allObjects.filter { $0.profile.executionID == id && $0.profile.num("revision") == revision }
  }

  /// 原窗口可能先关闭。清理只持有运行标识，不延长连接、窗口或示例标签的生命周期。
  func beginCleanup(_ ws: Workspace, tab: QueryPane) -> (Bool) -> Void {
    trackChange(ws.profile, tab: tab)
  }

  /// The reviewed copy plan already names the tables that may be rebuilt.
  func beginCopy(to profile: Object, tables: Set<Data>) -> (Bool) -> Void {
    trackChange(profile, tab: nil, tables: tables)
  }

  private func trackChange(_ profile: Object, tab: QueryPane?, tables: Set<Data>? = nil) -> (Bool) -> Void {
    let token = UUID(), id = profile.executionID
    pendingChanges[token] = PendingChange(id: id, revision: profile.num("revision"),
      session: id == "demo" ? tab?.session : nil, tables: tables)
    return { [weak tab] confirmed in
      guard let change = self.pendingChanges.removeValue(forKey: token) else { return }
      self.expire(change, tab: tab, confirmed: confirmed)
    }
  }

  private func expire(_ change: PendingChange, tab: QueryPane?, confirmed: Bool) {
    let tables = confirmed ? change.tables : nil
    invalidate { key in
      guard key.revision == change.revision, key.matches(change.id, change.session, nil) else { return false }
      guard let tables else { return true }
      let name = SQL.qualified(String(decoding: key.database, as: UTF8.self), String(decoding: key.table, as: UTF8.self))
      return tables.contains(Data(name.utf8))
    }
    for other in workspaces.allObjects where other.profile.executionID == change.id
      && other.profile.num("revision") == change.revision {
      if change.session != nil && tab?.workspace !== other { continue }
      if !confirmed { other.infoNeedsVerification = true }
      other.schemaRevision &+= 1
      other.expireSchemaViews(shape: nil, source: tab, tables: tables)
    }
  }

  /// 同一运行身份可能同时出现在独立窗口和分屏。未完成的批次不能成为另一个页面的历史。
  func canReuse(in ws: Workspace, tab: QueryPane, shape: TableShape? = nil) -> Bool {
    guard !tab.schemaUncertain, !tab.sessionLost, !tab.closedSession else { return false }
    let id = ws.profile.executionID, revision = ws.profile.num("revision")
    for change in pendingChanges.values where change.id == id && change.revision == revision {
      if let session = change.session, session != tab.session { continue }
      if let tables = change.tables, let shape, !tables.contains(Data(shape.target.utf8)) { continue }
      return false
    }
    if id == "demo" {
      return !ws.infoNeedsVerification && ws.tableWrite?.affects(shape) != true
    }
    return !workspaces.allObjects.contains { other in
      other.profile.executionID == id && other.profile.num("revision") == revision
        && (other.infoNeedsVerification || other.tableWrite?.affects(shape) == true
        || other.tabs.contains(where: \.schemaMutationPending))
    }
  }

  func verifiedByUser(_ ws: Workspace) {
    ws.infoNeedsVerification = false
    for other in matching(ws.profile) where other !== ws { other.infoNeedsVerification = false }
  }

  func observe(service: Bool) {
    usedService = usedService || service
    guard pressure == nil else { return }
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    source.setEventHandler { [weak self] in
      guard let self else { return }
      purge()
      for ws in workspaces.allObjects { ws.releaseHiddenMetadata() }
      if usedService && workspaces.allObjects.contains(where: { $0.profile.num("schemaRead") == 1 }) {
        RPC.send(["op": "schemaTrim"]) { _ in }
      }
    }
    pressure = source
    source.resume()
  }

  func purge() {
    history.removeAll()
    bytes = 0
  }

  private func remove(_ key: Key) {
    bytes -= history.removeValue(forKey: key)?.bytes ?? 0
  }

  func invalidate(_ id: String, session: String? = nil, shape: TableShape? = nil, revision: Int? = nil) {
    invalidate { (revision == nil || $0.revision == revision) && $0.matches(id, session, shape) }
  }

  private func invalidate(where matches: (Key) -> Bool) {
    for key in history.keys where matches(key) { remove(key) }
    for request in flights.keys where matches(request.key) { flights[request] = nil }
    for flight in live.values where matches(flight.request.key) { flight.cancelled = true }
  }

  func invalidate(in ws: Workspace, tab: QueryPane?, shape: TableShape? = nil) {
    let id = ws.profile.executionID
    invalidate(id, session: id == "demo" ? tab?.session : nil, shape: shape, revision: ws.profile.num("revision"))
    ws.schemaRevision &+= 1
    for other in matching(ws.profile) where other !== ws {
      if ws.infoNeedsVerification { other.infoNeedsVerification = true }
      other.schemaRevision &+= 1
      other.expireSchemaViews(shape: shape, source: nil)
    }
  }

  // 计入 Swift 容器、Any 槽位、字符串正文和对象标识，不把引用共享的页面计入历史预算。
  private func snapshot(_ value: Any, _ request: Request) -> Snapshot? {
    guard let object = value as? Object, !object.flag("truncated"), object.str("error").isEmpty,
      let columns = object["columns"] as? [String], !columns.isEmpty,
      let rows = object["rows"] as? Cells, rows.count <= Self.objectLimit / 64 else { return nil }
    var cost = 512 + rows.count * 64 + columns.reduce(0) { $0 + 64 + $1.utf8.count }
    for row in rows {
      guard row.count == columns.count else { return nil }
      cost += 64 * row.count
      for cell in row {
        if let text = cell as? String { cost += text.utf8.count }
        else if !(cell is NSNull || cell is NSNumber) { return nil }
      }
      if cost > Self.objectLimit { return nil }
    }
    switch request.part {
    case .fields, .columns, .tableColumns:
      guard !rows.isEmpty, columns.count >= 6,
        rows.allSatisfy({ $0[0] is String && $0[1] is String }) else { return nil }
    case .ddl:
      let k = request.key
      let shape = TableShape(database: String(decoding: k.database, as: UTF8.self),
        table: String(decoding: k.table, as: UTF8.self), lite: k.lite, view: k.view)
      guard (try? shape.definition(object)) != nil else { return nil }
    case .comment: guard rows.count == 1, columns.count == 1, rows[0][0] is String else { return nil }
    default: break
    }
    return Snapshot(data: ["columns": columns, "rows": rows], bytes: cost)
  }

  private func insert(_ value: Snapshot, for request: Request, time: TimeInterval) {
    let key = request.key
    var entry = history[key] ?? History(time: time,
      bytes: 512 + key.database.count + key.table.count + key.connection.utf8.count)
    remove(key)
    if request.part == .fields && !key.lite { entry.bytes -= entry.parts.removeValue(forKey: .columns)?.bytes ?? 0 }
    entry.bytes -= entry.parts.updateValue(value, forKey: request.part)?.bytes ?? 0
    entry.bytes += value.bytes
    guard entry.bytes <= Self.objectLimit, clock() - entry.time < Self.lifetime else { return }
    while history.count >= Self.capacity || bytes + entry.bytes > Self.budget {
      guard let oldest = history.min(by: { $0.value.use < $1.value.use })?.key else { break }
      remove(oldest)
    }
    tick &+= 1
    entry.use = tick
    history[key] = entry
    bytes += entry.bytes
  }

  func timestamp(_ key: Key) -> TimeInterval? {
    guard let time = history[key]?.time else { return nil }
    guard clock() - time < Self.lifetime else { remove(key); return nil }
    return time
  }

  func cached(_ key: Key, _ part: SchemaPart) -> Object? {
    guard timestamp(key) != nil, let entry = history[key] else { return nil }
    tick &+= 1
    history[key]?.use = tick
    if !key.lite, part == .columns, let full = entry.parts[.fields]?.data,
      let projected = Self.columns(full) { return projected }
    if part == .comment, !key.lite, !key.view,
      let ddl = entry.parts[.ddl]?.data.rows.first?[1] as? String, let text = TableComment.read(ddl) {
      return ["columns": ["TABLE_COMMENT"], "rows": [[text]]]
    }
    return entry.parts[part]?.data
  }

  static func sameRows(_ left: Cells, _ right: Cells) -> Bool {
    left.elementsEqual(right, by: sameRow)
  }

  static func sameRow(_ left: [Any], _ right: [Any]) -> Bool {
    left.elementsEqual(right) { x, y in
      if x is NSNull { return y is NSNull }
      if let s = x as? String, let t = y as? String { return SQL.sameName(s, t) }
      if let x = x as? NSNumber, let y = y as? NSNumber { return x == y }
      return false
    }
  }

  private static func columns(_ full: Object) -> Object? {
    let labels = ["Field", "Type", "Null", "Key", "Default", "Extra"]
    let headers = full.columns.map { $0.lowercased() }
    let order = labels.compactMap { headers.firstIndex(of: $0.lowercased()) }
    guard order.count == labels.count, full.rows.allSatisfy({ $0.count == headers.count }) else { return nil }
    return ["columns": labels, "rows": full.rows.map { row in order.map { row[$0] } }]
  }

  private func reuse(_ request: Request, _ consumer: Consumer) -> Bool {
    if let value = cached(request.key, request.part) {
      consumer.receive(.success(value))
      return true
    }
    guard let flight = flights[request], flight.cacheable else { return false }
    flight.consumers.append(consumer)
    return true
  }

  /// Share an existing index read with the tree, without starting a full
  /// index query just to list names. A composite index has one row per part.
  func reuseIndexNames(in ws: Workspace, table: String, valid: @escaping () -> Bool, receive: @escaping Reply) -> Bool {
    let shape = TableShape(database: ws.database, table: table, lite: ws.profile.lite, view: false)
    guard let tab = ws.current, canReuse(in: ws, tab: tab, shape: shape) else { return false }
    let request = Request(key: ws.schemaKey(shape, tab: tab), part: .indexes)
    return reuse(request, Consumer(valid: valid) { result in
      receive(result.flatMap { raw in
        guard let data = raw as? Object, !data.flag("truncated"), data.str("error").isEmpty,
          let key = data.columns.firstIndex(where: { $0.lowercased() == (shape.lite ? "name" : "key_name") }),
          let rows = data["rows"] as? Cells else { return .failure(PierError(L("ui.invalid_result"))) }
        var seen = Set<Data>(), names = Cells()
        for row in rows {
          guard row.count == data.columns.count, let name = row[key] as? String, !name.isEmpty else {
            return .failure(PierError(L("ui.invalid_result")))
          }
          if seen.insert(Data(name.utf8)).inserted { names.append([name]) }
        }
        return .success(["rows": names] as Object)
      })
    })
  }

  func read(_ key: Key, _ part: SchemaPart, serialized: Bool, cache: Bool, lowPriority: Bool = false,
    valid: @escaping () -> Bool, start: @escaping (@escaping Reply) -> Void, receive: @escaping Reply) {
    guard valid() else { receive(.failure(CancellationError())); return }
    let request = Request(key: key, part: part)
    let consumer = Consumer(valid: valid, receive: receive)
    if cache, reuse(request, consumer) { return }
    if cache, !key.lite, part == .columns, let full = flights[Request(key: key, part: .fields)], full.cacheable {
      full.consumers.append(Consumer(valid: valid) { result in
        receive(result.flatMap { raw in
          guard let data = raw as? Object, !data.flag("truncated"), data.str("error").isEmpty,
            let value = Self.columns(data) else { return .failure(PierError(L("structure.fail"))) }
          return .success(value)
        })
      })
      return
    }
    let flight = Flight(request, cacheable: cache, start: start)
    flight.consumers = [consumer]
    if cache { flights[request] = flight } else { live[ObjectIdentifier(flight)] = flight }
    if serialized && !serial.insert(key.connection).inserted {
      guard queue.count < 32 else { finish(flight, .failure(PierError(L("tableChange.busy")))); return }
      flight.lowPriority = lowPriority
      if !lowPriority, let first = queue.firstIndex(where: \.lowPriority) { queue.insert(flight, at: first) }
      else { queue.append(flight) }
    } else { run(flight, serialized: serialized) }
  }

  private func run(_ flight: Flight, serialized: Bool) {
    let id = flight.request.key.connection
    let done: Reply = { [weak self] result in
      guard let self else { return }
      self.finish(flight, result)
      guard serialized else { return }
      if let next = self.queue.firstIndex(where: { $0.request.key.connection == id }) {
        self.run(self.queue.remove(at: next), serialized: true)
      } else { self.serial.remove(id) }
    }
    guard !flight.cancelled, (!flight.cacheable || flights[flight.request] === flight),
      flight.consumers.contains(where: { $0.valid() })
    else { done(.failure(CancellationError())); return }
    flight.time = clock()
    flight.start(done)
  }

  private func finish(_ flight: Flight, _ result: Result<Any, Error>) {
    if !flight.cacheable { live[ObjectIdentifier(flight)] = nil }
    let current = !flight.cancelled && (!flight.cacheable || flights[flight.request] === flight)
    if current && flight.cacheable {
      flights[flight.request] = nil
      if case .success(let raw) = result, flight.consumers.contains(where: { $0.valid() }),
        let value = snapshot(raw, flight.request) { insert(value, for: flight.request, time: flight.time) }
      if case .failure = result { remove(flight.request.key) }
    }
    for consumer in flight.consumers {
      consumer.receive(current && consumer.valid() ? result : .failure(CancellationError()))
    }
    flight.consumers.removeAll()
  }
}

extension Workspace {
  func schemaKey(_ shape: TableShape, tab: QueryPane) -> SchemaStore.Key {
    SchemaStore.Key(InfoTarget(connection: profile.executionID, revision: profile.num("revision"),
      refresh: refreshID, shape: shape), session: tab.session)
  }

  /// 写前核验、比较和任意 SQL 仍走独立的 readSchema，不订阅这里的请求。
  func readPart(_ part: SchemaPart, shape: TableShape, sql: String, from source: TableTarget? = nil,
    live: Bool = false, lowPriority: Bool = false, valid: @escaping () -> Bool = { true },
    _ done: @escaping SchemaStore.Reply) {
    guard let tab = source == nil ? current : source?.tab,
      source == nil || (source?.workspace === self && SQL.sameName(source?.database, tab.dbName)),
      !tab.closedSession, !tab.sessionLost else { done(.failure(PierError(L("structure.changed")))); return }
    let key = schemaKey(shape, tab: tab)
    let pooled = !shape.lite && profile.num("schemaRead") == 1
    let store = SchemaStore.shared
    store.observe(service: pooled)
    let reusable = !live && store.canReuse(in: self, tab: tab, shape: shape)
    let start: (@escaping SchemaStore.Reply) -> Void
    if pooled {
      // 队列只持有固定参数。首个订阅窗口退出后，其余同身份的订阅者仍可启动读取。
      let request: Object = ["op": "schemaRead", "id": key.connection, "revision": key.revision,
        "database": shape.database, "table": shape.table, "view": shape.view, "kind": part.rawValue]
      #if SQLPIER_UI_TESTS
        let send = schemaSender ?? RPC.send
      #else
        let send = RPC.send
      #endif
      start = { reply in send(request, reply) }
    } else {
      start = { [weak self] reply in
        guard let self else { reply(.failure(CancellationError())); return }
        self.readSchema(sql, from: source, reply)
      }
    }
    store.read(key, part, serialized: pooled, cache: reusable, lowPriority: lowPriority, valid: {
      [weak self, weak tab] in
      guard let self, let tab, tab.workspace === self, !tab.sessionLost, !tab.closedSession,
        self.tabs.contains(where: { $0 === tab }), self.schemaKey(shape, tab: tab) == key else { return false }
      return valid() && (!reusable || store.canReuse(in: self, tab: tab, shape: shape))
    }, start: start, receive: done)
  }
}
