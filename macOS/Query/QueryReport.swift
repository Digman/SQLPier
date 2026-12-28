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
  var statementIssue: String?
  var stagesDenied: Bool?

  /// 旧服务无原因字段。未知值不直接进入界面或导出报告。
  var statementNote: String {
    switch statementIssue {
    case "statusDenied": return L("perf.statusDenied")
    case "statusMissing": return L("perf.statusMissing")
    case "historyDenied": return L("perf.historyDenied")
    case "historyMissing": return L("perf.historyMissing")
    case "historyShort": return L("perf.historyShort")
    case "historyMismatch": return L("perf.historyMismatch")
    case "textMismatch": return L("perf.textMismatch")
    case "historyUnavailable": return L("perf.historyUnavailable")
    default: return L("perf.noStatement")
    }
  }

  static func eligible(_ script: SQLScript) -> Bool {
    let sql = (script.text as String).trimmingCharacters(in: .whitespacesAndNewlines)
    let keyword = sql.prefix { $0.isLetter || $0.isNumber || $0 == "_" }.uppercased()
    return (keyword == "SELECT" || keyword == "WITH")
      && script.statements.count == 1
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
    case overview, diagnostics, plan, stages, timeline, counters, sql
    var title: String {
      switch self {
      case .overview: return L("perf.overview")
      case .diagnostics: return L("perf.diagnostics")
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
  enum Disconnect {
    case beforeQuery, duringQuery, afterQuery, databaseUnknown

    init?(_ page: Object) {
      guard page.flag("done"), page.flag("sessionLost") else { return nil }
      let error = page.str("error")
      if page.flag("outcomeUnknown") { self = .duringQuery }
      else if serviceKeys[error] == "server.databaseUnknown" { self = .databaseUnknown }
      else { self = error.isEmpty ? .afterQuery : .beforeQuery }
    }

    func message(truncated: Bool) -> String {
      switch self {
      case .duringQuery: return L("query.lostDuring")
      case .databaseUnknown: return L("server.databaseUnknown")
      case .beforeQuery, .afterQuery:
        let notice = L(self == .beforeQuery ? "perf.lostBefore" : "perf.lostAfter")
        return truncated ? L("perf.partial") + " · " + notice : notice
      }
    }
  }
  var disconnect: Disconnect?
  var sessionLost: Bool { disconnect != nil }
  var outcomeUnknown: Bool { disconnect == .duringQuery }

  var serviceDuration: String { Self.duration(Double(serviceMS) * 1000) }

  static func duration(_ micros: Double) -> String {
    if micros < 1_000 { return micros.formatted(.number.precision(.fractionLength(0...2))) + " µs" }
    let value = micros < 1_000_000 ? micros / 1_000 : micros / 1_000_000
    return value.formatted(.number.precision(.fractionLength(0...3)))
      + (micros < 1_000_000 ? " ms" : " s")
  }
  var shouldCheckProfiler: Bool {
    analysis == nil && !sessionLost && !truncated
  }

  var summary: String {
    if let disconnect { return disconnect.message(truncated: truncated) }
    if sql.isEmpty { return L("perf.notRun") }
    if truncated { return L("perf.partial") }
    guard let analysis else { return L(requested ? "perf.unsupported" : "perf.noProfile") }
    if analysis.interrupted { return L("perf.cancelled") }
    if analysis.engine == "sqlite" { return L("perf.sqliteHint") }
    return analysis.statement == nil ? analysis.statementNote : L("perf.serverHint")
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
    values.append([L("perf.service"), serviceDuration, core])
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
    case .diagnostics:
      return diagnostics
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
        guard let analysis, !analysis.interrupted, !sessionLost, !truncated else {
          return Table(columns: [], rows: [], note: summary)
        }
        let note: String
        if analysis.engine == "sqlite" { note = L("perf.noRealStages") }
        else if analysis.stagesDenied == true { note = L("perf.stagesDenied") }
        else if analysis.statement == nil { note = analysis.statementNote }
        else { note = L("perf.noStages") }
        return Table(columns: [], rows: [], note: note)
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

  /// Only report facts from the completed statement. Session deltas and
  /// estimated plan rows are not evidence of a problem in this execution.
  private var diagnostics: Table {
    guard let analysis, !analysis.interrupted, !sessionLost, !truncated else {
      return Table(columns: [], rows: [], note: summary)
    }
    let sqlite = analysis.engine == "sqlite"
    let metrics = sqlite ? analysis.counters : analysis.statement
    guard let metrics else { return Table(columns: [], rows: [], note: summary) }
    let checks: [(String, String)] = sqlite
      ? [("FullscanStep", "perf.inspectScan"), ("Sort", "perf.inspectSort"),
         ("AutoIndex", "perf.inspectAutoIndex"), ("RePrepare", "perf.inspectPrepare")]
      : [("NO_INDEX_USED", "perf.inspectScan"), ("NO_GOOD_INDEX_USED", "perf.inspectIndex"),
         ("SELECT_FULL_JOIN", "perf.inspectJoin"), ("CREATED_TMP_DISK_TABLES", "perf.inspectDisk"),
         ("SORT_MERGE_PASSES", "perf.inspectSort"), ("WARNINGS", "perf.inspectWarnings")]
    var rows = [[String]]()
    for (key, label) in checks {
      if let count = metrics[key], count > 0 {
        rows.append([key, count.formatted(), L(label)])
      }
    }
    let available = checks.contains { metrics[$0.0] != nil }
    let note = !available ? L("perf.noSignals") :
      (rows.isEmpty ? L("perf.noFindings") : L("perf.inspectHint"))
    return Table(columns: [L("perf.raw"), L("perf.value"), L("perf.review")], rows: rows, note: note)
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
    let sections = Section.allCases.filter { $0 != .sql }
    let links = sections.map { "<a href=\"#s\($0.rawValue)\">\(escape($0.title))</a>" }.joined()
    let time = Self.duration(Double(totalMS) * 1000)
    var body = """
      <!doctype html><html lang="\(escape(Language.current.locale))"><head><meta charset="utf-8">
      <meta name="viewport" content="width=device-width,initial-scale=1">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
      <title>\(escape(L("perf.title")))</title>
      <style>
      :root{color-scheme:light dark;--ink:#18293c;--soft:#52647b;--paper:#fff;--panel:#f3f6fa;--rule:#dbe3eb;--accent:#27685f}
      @media(prefers-color-scheme:dark){:root{--ink:#e1e9f4;--soft:#a4b4c7;--paper:#171b23;--panel:#1f2733;--rule:#344354;--accent:#74d8c8}}
      *{box-sizing:border-box}body{background:var(--paper);color:var(--ink);font:14px/1.55 system-ui;margin:30px auto;max-width:1120px;padding:0 20px}
      header,nav{display:flex;flex-wrap:wrap;align-items:baseline;gap:9px 20px}
      header{justify-content:space-between;border-bottom:1px solid var(--rule);padding:8px 0 16px}
      nav{margin-top:12px}a{color:var(--accent);text-underline-offset:4px}h1{font-size:23px;margin:0}
      h2{font-size:17px;margin:29px 0 0}p{color:var(--soft);margin:4px 0 10px}
      div,pre{overflow:auto;border:1px solid var(--rule);border-radius:9px}
      pre{padding:15px;background:var(--panel);white-space:pre-wrap;overflow-wrap:anywhere;font:13px/1.6 ui-monospace,monospace}
      table{border-collapse:collapse;width:100%;text-align:left;font-variant-numeric:tabular-nums}
      th,td{padding:7px 13px;vertical-align:top}th{font-size:12px;color:var(--soft);white-space:nowrap}
      th,tr:nth-child(even){background:var(--panel)}td{border-top:1px solid var(--rule);white-space:pre-wrap}
      meter{width:68px;margin-right:10px}strong{font-size:16px;color:var(--accent)}
      @media print{nav{display:none}div{overflow:visible}tr{break-inside:avoid}}
      </style></head><body>
      <header><h1>\(escape(L("perf.title")))</h1>
      <strong>\(escape(L("perf.total"))) · \(escape(time))</strong></header>
      <nav>\(links)<a href="#sql">SQL</a></nav>
      """
    for section in sections {
      let t = table(section)
      body += "<h2 id=\"s\(section.rawValue)\">\(escape(section.title))</h2><p>\(escape(t.note))</p>"
      guard !t.columns.isEmpty else { continue }
      body += "<div><table><thead><tr>"
      body += t.columns.map { "<th scope=\"col\">" + escape($0) + "</th>" }.joined()
      body += "</tr></thead><tbody>"
      for (rowIndex, row) in t.rows.enumerated() {
        body += "<tr>"
        for (index, value) in row.enumerated() {
          body += "<td>"
          if index == 2, t.shares.indices.contains(rowIndex) {
            body += "<meter aria-hidden=\"true\" max=\"1\" value=\"\(t.shares[rowIndex])\"></meter>"
          }
          body += escape(value) + "</td>"
        }
        body += "</tr>"
      }
      body += "</tbody></table></div>"
    }
    body += "<section id=\"sql\">"
    for (name, text) in queries { body += "<h2>\(escape(name))</h2><pre>\(escape(text))</pre>" }
    return body + "</section></body></html>"
  }
}
