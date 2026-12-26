import Foundation

/// A tab owns the live log. The saved subset deliberately excludes tickets,
/// leases, host names, server error text and result data. SQL itself may
/// still contain private values, so local retention requires opt-in.
struct QueryRecord: Codable, Equatable {
  enum State: String, Codable, CaseIterable {
    case running, success, failed, partial, unknown
    var title: String {
      switch self {
      case .running: return L("history.running")
      case .success: return L("history.success")
      case .failed: return L("history.failed")
      case .partial: return L("history.partial")
      case .unknown: return L("history.unknown")
      }
    }
    var complete: Bool { self != .running && self != .unknown }
  }

  let id: UUID
  let connection: String
  let revision: Int
  let database: String
  let date: Date
  let sql: String
  var state: State
  var milliseconds: Int? = nil

  func belongs(to name: String, revision: Int) -> Bool {
    SQL.sameName(connection, name) && self.revision == revision
  }

  var statusTitle: String {
    guard let milliseconds else { return state.title }
    return "\(state.title) · \(milliseconds) ms"
  }

  var title: String {
    var parts = [date.formatted(date: .numeric, time: .standard)]
    if !database.isEmpty { parts.append(database) }
    parts.append(statusTitle)
    return parts.joined(separator: " · ")
  }
}

struct QueryHistoryFilter {
  enum Period: Int, CaseIterable {
    case all, today, week, month
    var title: String {
      switch self {
      case .all: return L("history.allTime")
      case .today: return L("history.today")
      case .week: return L("history.week")
      case .month: return L("history.month")
      }
    }
  }
  static let durations = [0, 100, 500, 1000, 5000, 30000]
  var database: String?
  var state: QueryRecord.State?
  var minimum = 0
  var period = Period.all

  func accepts(_ record: QueryRecord, now: Date, calendar: Calendar = .current) -> Bool {
    if let database, !SQL.sameName(record.database, database) { return false }
    if let state, record.state != state { return false }
    if minimum > 0, (record.milliseconds ?? -1) < minimum { return false }
    let days: Int
    switch period {
    case .all: return true
    case .today: days = 1
    case .week: days = 7
    case .month: days = 30
    }
    let today = calendar.startOfDay(for: now)
    guard let start = calendar.date(byAdding: .day, value: 1 - days, to: today) else { return false }
    return record.date >= start && record.date <= now
  }
}

/// Called on the main thread by query completion and the preferences sheet.
/// Capture is opt-in. A token issued before a clear, disable, or re-enable
/// cannot repopulate the archive when a long-running statement finishes.
final class QueryArchive {
  static let shared = QueryArchive(previewFolder == nil ? Preferences.storage : nil)
  static let changed = Notification.Name("SQLPier.queryHistoryChanged")
  static let recordLimit = 500
  static let byteLimit = 512 * 1024
  private static let enabledKey = "history.enabled"
  private static let dataKey = "history.queries"
  private let defaults: UserDefaults?
  private(set) var token: UUID?
  private var stored = [(record: QueryRecord, data: Data)]()
  private var size = 0
  var enabled: Bool { token != nil }
  var count: Int { stored.count }
  // Damaged or newly excluded records can remain on disk even when no query is visible.
  var canClear: Bool { !stored.isEmpty || defaults?.object(forKey: Self.dataKey) != nil }
  var records: [QueryRecord] { enabled ? stored.map { $0.record } : [] }

  init(_ defaults: UserDefaults?) {
    self.defaults = defaults
    token = defaults?.bool(forKey: Self.enabledKey) == true ? UUID() : nil
    if let values = defaults?.array(forKey: Self.dataKey) as? [Data] { restore(values) }
  }

  func setEnabled(_ keep: Bool) {
    guard keep != enabled else { return }
    token = keep ? UUID() : nil
    defaults?.set(keep, forKey: Self.enabledKey)
    NotificationCenter.default.post(name: Self.changed, object: self)
  }

  // Skip the whole statement instead of silently changing a runnable query.
  // This is a best-effort filter. Ordinary SQL can still contain sensitive values.
  private static let credential = try! NSRegularExpression(
    pattern: #"(?i)password|passwd|pwd|identified|secret|cookie|credential|api[_ -]?key|access[_ -]?key|private[_ -]?key|token|authorization|authentication|bearer\s|://[^/\s]+@"#)
  private static let keyDirective = try! NSRegularExpression(
    pattern: #"(?i)\b(?:pragma|attach)\b"#)
  private static let keyName = try! NSRegularExpression(
    pattern: #"(?i)\b(?:text|hex)?(?:re)?key\b"#)

  static func suitable(_ record: QueryRecord) -> Bool {
    guard record.state.complete, let elapsed = record.milliseconds, elapsed >= 0,
      !record.connection.isEmpty, !record.connection.contains(":"),
      !record.sql.isEmpty, record.sql.utf8.count <= 16 * 1024,
      record.database.utf8.count <= 512, record.connection.utf8.count <= 256,
      !record.sql.utf8.contains(0) else { return false }
    let all = NSRange(location: 0, length: record.sql.utf16.count)
    guard credential.firstMatch(in: record.sql, range: all) == nil else { return false }
    // Names may be quoted or separated by comments. Failed statements can
    // contain a credential even when they cannot be parsed as valid SQL.
    return keyDirective.firstMatch(in: record.sql, range: all) == nil
      || keyName.firstMatch(in: record.sql, range: all) == nil
  }

  func contains(connection: String, revision: Int) -> Bool {
    enabled && stored.contains(where: { $0.record.belongs(to: connection, revision: revision) })
  }

  private func restore(_ values: [Data]) {
    let decode = JSONDecoder()
    var seen = Set<UUID>()
    for data in values.prefix(Self.recordLimit) {
      guard size + data.count <= Self.byteLimit,
        let row = try? decode.decode(QueryRecord.self, from: data), Self.suitable(row),
        seen.insert(row.id).inserted else { continue }
      stored.append((row, data))
      size += data.count
    }
  }

  func append(_ record: QueryRecord, using started: UUID?) {
    guard let started, token == started, Self.suitable(record),
      !stored.contains(where: { $0.record.id == record.id }),
      let data = try? JSONEncoder().encode(record), data.count <= Self.byteLimit else { return }
    stored.insert((record, data), at: 0)
    size += data.count
    while stored.count > Self.recordLimit || size > Self.byteLimit {
      size -= stored.removeLast().data.count
    }
    save()
  }

  func clear() {
    if enabled { token = UUID() }
    stored.removeAll()
    size = 0
    defaults?.removeObject(forKey: Self.dataKey)
    NotificationCenter.default.post(name: Self.changed, object: self)
  }

  func remove(_ ids: Set<UUID>) {
    guard !ids.isEmpty else { return }
    let count = stored.count
    stored.removeAll { ids.contains($0.record.id) }
    guard stored.count != count else { return }
    size = stored.reduce(0) { $0 + $1.data.count }
    save()
    NotificationCenter.default.post(name: Self.changed, object: self)
  }

  private func save() {
    if stored.isEmpty { defaults?.removeObject(forKey: Self.dataKey) }
    else { defaults?.set(stored.map { $0.data }, forKey: Self.dataKey) }
  }
}

struct QueryTimeline {
  private(set) var entries = [QueryRecord]()
  private var bytes = 0
  private var current: (job: String, id: UUID, token: UUID?)?

  mutating func begin(
    _ sql: String, job: String, profile: Object, database: String, date: Date,
    token: UUID? = nil
  ) {
    guard !sql.isEmpty else { return }
    let id = UUID()
    let event = QueryRecord(
      id: id, connection: profile.str("id"), revision: profile.num("revision"),
      database: database, date: date, sql: sql, state: job.isEmpty ? .unknown : .running)
    entries.insert(event, at: 0)
    current = job.isEmpty ? nil : (job, id, token)
    bytes += sql.utf8.count
    while entries.count > 100 || (bytes > 8 << 20 && entries.count > 1) {
      bytes -= entries.removeLast().sql.utf8.count
    }
  }

  mutating func markUnknown(job: String) {
    guard current?.job == job, let id = current?.id, entries.first?.id == id else { return }
    entries[0].state = .unknown
  }

  /// Paging, filtering and reconnect checks must never append a second entry.
  mutating func finish(
    job: String, state: QueryRecord.State, milliseconds: Int, archive: QueryArchive = .shared
  ) {
    guard let pending = current, pending.job == job, entries.first?.id == pending.id,
      state.complete else { return }
    current = nil
    entries[0].state = state
    entries[0].milliseconds = max(0, milliseconds)
    if pending.token != nil { archive.append(entries[0], using: pending.token) }
  }

  func merged(with archive: [QueryRecord], connection: String, revision: Int) -> [QueryRecord] {
    let live = Set(entries.map(\.id))
    let other = archive.filter { $0.belongs(to: connection, revision: revision) && !live.contains($0.id) }
    return (entries + other).sorted { $0.date > $1.date }
  }
}

extension QueryPane {
  var hasQueryHistory: Bool {
    !timeline.entries.isEmpty
      || QueryArchive.shared.contains(connection: profile.str("id"), revision: profile.num("revision"))
  }
}
