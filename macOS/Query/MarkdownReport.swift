import AppKit

/// 只使用同一任务的执行摘要、选区和已有计划。额外字段每次都要显式选择。
struct MarkdownReport {
  let report: QueryReport
  let database: String
  let set: Int
  var includeSQL = false
  var includeDatabase = false
  var includePlan = false

  func scope(rows: Int, columns: Int) -> String {
    L("report.scope", ["set": String(set + 1), "sets": String(report.sets),
      "rows": String(rows), "columns": String(columns)])
  }

  /// 用比内容中连续反引号更长的围栏，防止 SQL 或库名提前结束代码块。
  private func block(_ value: String, language: String = "") -> String {
    var length = 3, run = 0
    for byte in value.utf8 {
      run = byte == 96 ? run + 1 : 0
      length = max(length, run + 1)
    }
    let fence = String(repeating: "`", count: length)
    return "\(fence)\(language)\n\(value)\n\(fence)"
  }

  func text(_ snapshot: ResultExport, format: ResultFile, progress: Progress, limit: Int = 16 << 20) throws -> String {
    guard snapshot.source.set == set, snapshot.allPages == nil, snapshot.expected > 0,
      snapshot.expected == snapshot.snapshot.count, format.format == .markdown else {
      throw PierError(L("ui.invalid_result"))
    }
    let header = try prefix(rows: snapshot.expected, columns: snapshot.indexes.count)
    let remaining = limit - header.utf8.count
    guard remaining > 0 else { throw PierError(L("grid.copyLimit")) }
    return try header + snapshot.clipboardText(format, progress: progress, limit: remaining)
  }

  private func prefix(rows: Int, columns: Int) throws -> String {
    var lines = ["## " + L("report.title"), "", "- " + scope(rows: rows, columns: columns),
      "- \(L("perf.rows")): \(report.rows)", "- \(L("perf.service")): \(report.serviceDuration)"]
    if report.truncated { lines.append("- " + L("perf.partial")) }
    if report.sessionLost { lines.append("- " + L("perf.lostAfter")) }
    if includeDatabase && !database.isEmpty { lines += ["", "### " + L("ui.database"), "", block(database)] }
    if includeSQL { lines += ["", "### " + L("perf.original"), "", block(report.sql, language: "sql")] }
    if includePlan, report.analysis?.plan != nil {
      let plan = report.table(.plan)
      var file = ResultFile(.markdown, columns: plan.columns, target: "", lite: false)
      let table = try file.start() + file.append(plan.rows, typed: false)
      lines += ["", "### " + L("perf.plan"), "", plan.note, "", table]
    }
    lines += ["", "### " + L("ui.results"), "", ""]
    return lines.joined(separator: "\n")
  }
}

final class MarkdownReportDialog {
  let dialog: FormDialog
  let sql = NSButton(checkboxWithTitle: L("report.sql"), target: nil, action: nil)
  let database = NSButton(checkboxWithTitle: L("report.database"), target: nil, action: nil)
  let plan = NSButton(checkboxWithTitle: L("report.plan"), target: nil, action: nil)

  init(_ source: MarkdownReport, rows: Int, columns: Int) {
    let body = Panel(Design.canvas)
    body.box(0, 0, 456, 128)
    let scope = label(source.scope(rows: rows, columns: columns), InterfaceType.body, .medium)
    scope.box(0, 106, 456, 22)
    database.isEnabled = !source.database.isEmpty
    plan.isEnabled = source.report.analysis?.plan != nil
    if !plan.isEnabled { plan.title = L("report.noPlan") }
    for (i, option) in [sql, database, plan].enumerated() {
      option.state = .off
      option.box(0, 72 - CGFloat(i) * 32, 456, 24)
      body.addSubview(option)
    }
    body.addSubview(scope)
    var note = L("report.privacy")
    if source.report.truncated { note += "\n" + L("perf.partial") }
    dialog = FormDialog(L("grid.markdownReport"), note, confirm: L("ui.copy"), content: body,
      symbol: "doc.on.clipboard", defaultAction: true)
  }
}
