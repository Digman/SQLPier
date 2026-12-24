import Foundation

/// Additional evidence for a single completed result. Invalid or unknown
/// diagnostics never invalidate the result itself.
struct QueryAnalysis: Decodable {
  struct Plan: Decodable {
    let columns: [String]
    let rows: [[String?]]
    let clipped: Bool
  }
  struct Stage: Decodable {
    let name: String
    let micros: Double
  }
  let engine: String
  let readMicros: UInt64
  let firstMicros: UInt64?
  let plan: Plan?
  let rewritten: String?
  let counters: [String: UInt64]?
  let statement: [String: UInt64]?
  let stages: [Stage]
  let stageSource: String?
  let interrupted: Bool

  static func eligible(_ input: String, lite: Bool) -> Bool {
    let sql = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let keyword = sql.prefix { $0.isLetter || $0.isNumber || $0 == "_" }.uppercased()
    return (keyword == "SELECT" || keyword == "WITH")
      && SQLScript(sql, lite: lite).statements.count == 1
  }
  static func decode(_ page: Object, lite: Bool) -> Self? {
    guard page.flag("done"), page.str("error").isEmpty, page.num("sets") == 1,
      let raw = page["analysis"] as? Object, JSONSerialization.isValidJSONObject(raw),
      let data = try? JSONSerialization.data(withJSONObject: raw),
      let value = try? JSONDecoder().decode(Self.self, from: data),
      value.engine == (lite ? "sqlite" : "mysql"),
      (value.firstMicros ?? 0) <= value.readMicros,
      (value.rewritten?.utf8.count ?? 0) <= 64 << 10,
      value.stages.count <= 128,
      value.stages.allSatisfy({ $0.micros.isFinite && $0.micros >= 0 && $0.name.utf8.count <= 256 }
      ),
      value.stages.reduce(0.0, { $0 + $1.micros }).isFinite,
      value.stages.isEmpty
        || (!lite && ["performance_schema", "show_profile"].contains(value.stageSource)),
      !lite || (value.statement == nil && value.rewritten == nil)
    else { return nil }
    if let plan = value.plan {
      guard (1...32).contains(plan.columns.count), plan.rows.count <= 256,
        plan.rows.allSatisfy({ $0.count == plan.columns.count })
      else { return nil }
    }
    return value
  }
}

enum ProfileAvailability: Equatable {
  case supported
  case unsupported(String)
  case unknown

  init(_ ping: Object?, writableEditor: Bool = false) {
    guard let ping, !ping.str("version").isEmpty else {
      self = .unknown
      return
    }
    self =
      ping.flag("queryProfiler") && (!writableEditor || ping.flag("editorProfiler"))
      ? .supported : .unsupported(ping.str("version"))
  }

  var warning: String? {
    switch self {
    case .supported: return nil
    case .unsupported(let version): return L("perf.version", ["version": version])
    case .unknown: return L("perf.checkFailed")
    }
  }
}

struct QueryReport {
  enum Section: Int, CaseIterable {
    case overview, plan, stages, timeline, counters, sql
    var title: String {
      switch self {
      case .overview: return L("perf.overview")
      case .plan: return L("perf.plan")
      case .stages: return L("perf.stages")
      case .timeline: return L("perf.timeline")
      case .counters: return L("perf.counters")
      case .sql: return "SQL"
      }
    }
  }
  struct Table {
    let columns: [String]
    let rows: [[String]]
    let note: String
    var shares: [Double] = []
  }

  let sql: String
  let rows: Int
  let sets: Int
  let serviceMS: Int
  let totalMS: Int
  let truncated: Bool
  let requested: Bool
  let analysis: QueryAnalysis?
  var sessionLost = false

  static func duration(_ micros: Double) -> String {
    if micros < 1_000 { return micros.formatted(.number.precision(.fractionLength(0...2))) + " µs" }
    let value = micros < 1_000_000 ? micros / 1_000 : micros / 1_000_000
    return value.formatted(.number.precision(.fractionLength(0...3)))
      + (micros < 1_000_000 ? " ms" : " s")
  }
  static func disconnectMessage(before: Bool, truncated: Bool) -> String {
    let notice = L(before ? "perf.lostBefore" : "perf.lostAfter")
    return truncated ? L("perf.partial") + "  ·  " + notice : notice
  }
  var shouldCheckProfiler: Bool {
    analysis == nil && !sessionLost && !truncated
  }

  var summary: String {
    if sessionLost { return Self.disconnectMessage(before: sql.isEmpty, truncated: truncated) }
    if sql.isEmpty { return L("perf.notRun") }
    if truncated { return L("perf.partial") }
    guard let analysis else { return L(requested ? "perf.unsupported" : "perf.noProfile") }
    if analysis.interrupted { return L("perf.cancelled") }
    if analysis.engine == "sqlite" { return L("perf.sqliteHint") }
    return L(analysis.statement == nil ? "perf.noStatement" : "perf.serverHint")
  }
  var stats: [[String]] {
    let client = L("perf.sourceClient")
    let core = L("perf.sourceCore")
    let driver = L("perf.sourceDriver")
    var values = [[String]]()
    if let a = analysis {
      if let t = a.firstMicros {
        values.append([L("perf.first"), Self.duration(Double(t)), driver])
      }
      values.append([L("perf.driver"), Self.duration(Double(a.readMicros)), driver])
    }
    values.append([L("perf.service"), Self.duration(Double(serviceMS) * 1000), core])
    values.append([L("perf.total"), Self.duration(Double(totalMS) * 1000), client])
    values.append([L("perf.rows"), rows.formatted(), L("perf.sourceRows")])
    values.append([L("perf.sets"), sets.formatted(), client])
    if let statement = analysis?.statement {
      let metrics = [
        ("TIMER_WAIT", "perf.server"), ("LOCK_TIME", "perf.lock"),
        ("ROWS_EXAMINED", "perf.examined"), ("CREATED_TMP_TABLES", "perf.temporaries"),
        ("CREATED_TMP_DISK_TABLES", "perf.disk"), ("SORT_ROWS", "perf.sorts"),
        ("NO_INDEX_USED", "perf.noIndex"),
      ]
      for (key, label) in metrics {
        guard let n = statement[key] else { continue }
        let display: String
        switch key {
        case "TIMER_WAIT", "LOCK_TIME": display = Self.duration(Double(n) / 1_000_000)
        case "NO_INDEX_USED": display = L(n == 0 ? "perf.no" : "perf.yes")
        default: display = n.formatted()
        }
        values.append([L(label), display, key])
      }
    }
    if analysis?.engine == "sqlite", let counters = analysis?.counters {
      for (key, label) in [
        ("FullscanStep", "perf.fullScan"), ("Sort", "perf.sortOps"),
        ("AutoIndex", "perf.autoIndex"), ("VmStep", "perf.steps"),
      ] {
        if let v = counters[key] { values.append([L(label), v.formatted(), key]) }
      }
    }
    return values
  }

  var queries: [(String, String)] {
    var parts = [(L("perf.original"), sql)]
    if let rewrite = analysis?.rewritten, !rewrite.isEmpty {
      parts.append((L("perf.rewritten"), rewrite))
    }
    return parts
  }
  var sqlText: String {
    queries.map { "-- " + $0.0 + "\n" + $0.1 }.joined(separator: "\n\n")
  }

  func table(_ section: Section) -> Table {
    switch section {
    case .overview:
      return Table(
        columns: [L("perf.metric"), L("perf.value"), L("perf.source")],
        rows: sql.isEmpty ? [] : stats, note: summary)
    case .plan:
      guard let plan = analysis?.plan else {
        return Table(
          columns: [], rows: [], note: analysis == nil ? summary : L("perf.noPlan"))
      }
      return Table(
        columns: plan.columns, rows: plan.rows.map { $0.map { $0 ?? "NULL" } },
        note: L(plan.clipped ? "perf.planClipped" : "perf.estimate"))
    case .stages, .timeline:
      guard let a = analysis, !a.stages.isEmpty, let source = a.stageSource else {
        return Table(
          columns: [], rows: [],
          note: analysis == nil
            ? summary : L(analysis?.engine == "sqlite" ? "perf.noRealStages" : "perf.noStages"))
      }
      return stageTable(a.stages, source: source, grouped: section == .stages)
    case .counters:
      guard let a = analysis else { return Table(columns: [], rows: [], note: summary) }
      var data = [[String]]()
      for (group, metrics) in [
        ("Performance Schema", a.statement),
        (a.engine == "sqlite" ? "SQLite" : L("perf.session"), a.counters),
      ] {
        for (k, v) in (metrics ?? [:]).sorted(by: { $0.key < $1.key }) {
          let suffix = (k == "TIMER_WAIT" || k == "LOCK_TIME") ? " ps" : ""
          data.append([k, v.formatted() + suffix, group])
        }
      }
      let note: String
      if a.counters == nil {
        note = L("perf.noCounters")
      } else if a.engine == "sqlite" {
        note = L("perf.sqliteCounters")
      } else if a.counters?.isEmpty == true {
        note = L("perf.same")
      } else {
        note = L("perf.sessionHint")
      }
      return Table(
        columns: [L("perf.raw"), L("perf.value"), L("perf.source")], rows: data, note: note)
    case .sql: return Table(columns: [], rows: [], note: L("perf.privacy"))
    }
  }

  private func stageTable(_ stages: [QueryAnalysis.Stage], source: String, grouped: Bool) -> Table {
    let total = stages.reduce(0.0) { $0 + $1.micros }
    let groups: [(name: String, micros: Double, count: Int)]
    if grouped {
      groups = Dictionary(grouping: stages, by: \.name)
        .map { name, events in (name, events.reduce(0.0) { $0 + $1.micros }, events.count) }
        .sorted { lhs, rhs in
          lhs.1 == rhs.1 ? lhs.0 < rhs.0 : lhs.1 > rhs.1
        }
    } else {
      groups = stages.map { ($0.name, $0.micros, 1) }
    }
    var columns = [L("perf.stage"), L("perf.duration"), L("perf.share")]
    if grouped { columns += [L("perf.calls"), L("perf.average")] }
    let shares = groups.map { total > 0 ? $0.micros / total : 0 }
    let data = zip(groups, shares).map { item, share in
      var row = [
        item.name, Self.duration(item.micros),
        share.formatted(.percent.precision(.fractionLength(0...2))),
      ]
      if grouped {
        row += [item.count.formatted(), Self.duration(item.micros / Double(item.count))]
      }
      return row
    }
    let origin = source == "show_profile" ? "SHOW PROFILE" : "Performance Schema"
    return Table(
      columns: columns, rows: data,
      note: L("perf.partialStages", ["source": origin]), shares: shares)
  }

  var plain: String {
    var parts = [L("perf.title")]
    for section in Section.allCases where section != .sql {
      let t = table(section)
      parts += ["", section.title, t.note]
      if !t.columns.isEmpty {
        parts.append(
          GridTransfer(names: t.columns, rows: t.rows.map { $0.map(FieldValue.text) }).tsv(
            headers: true))
      }
    }
    return (parts + ["", sqlText]).joined(separator: "\n")
  }

  /// Escape every database-provided value. This is a static local document,
  /// with no remote styles, scripts or embedded database result cells.
  var html: String {
    let escape = ResultFile.escape
    var body = """
      <!doctype html><html lang="\(escape(Language.current.locale))"><head><meta charset="utf-8">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
      <title>\(escape(L("perf.title")))</title>
      <style>
      :root{color-scheme:light dark}body{font:14px/1.5 system-ui;margin:3% auto;max-width:1140px;padding:0 28px}
      h1{font-size:23px}h2{font-size:17px;border-bottom:2px solid #3c7cdc;padding-bottom:.4em;margin-top:1.8em}
      p{opacity:.8}div{overflow:auto}table{width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}
      th,td{text-align:left;padding:7px 10px;border-bottom:1px solid #80808045;vertical-align:top;white-space:pre-wrap}
      th,pre{background:#5987da16}pre{padding:14px;white-space:pre-wrap;overflow-wrap:anywhere}
      </style></head><body><h1>\(escape(L("perf.title")))</h1>
      """
    for section in Section.allCases where section != .sql {
      let t = table(section)
      body += "<h2>\(escape(section.title))</h2><p>\(escape(t.note))</p>"
      guard !t.columns.isEmpty else { continue }
      body +=
        "<div><table><thead><tr>" + t.columns.map { "<th>" + escape($0) + "</th>" }.joined()
        + "</tr></thead><tbody>"
      for row in t.rows {
        body += "<tr>" + row.map { "<td>" + escape($0) + "</td>" }.joined() + "</tr>"
      }
      body += "</tbody></table></div>"
    }
    for (name, text) in queries { body += "<h2>\(escape(name))</h2><pre>\(escape(text))</pre>" }
    return body + "</body></html>"
  }
}
