import AppKit

final class TransferPanel: ToolPanel {
  var transferring = false
  override var submitting: Bool { transferring || super.submitting }
}

/// A command works on the connection and file shown in the header, even when
/// the user switches query tabs while the transfer is in the background.
final class TransferPage: NSObject {
  private weak var workspace: Workspace?
  private let profile: Object
  private let database: String
  private var job: TransferJob
  private let panel = TransferPanel(
    contentRect: NSRect(x: 0, y: 0, width: 880, height: 530),
    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
  private let root = Panel(Design.canvas)
  private let header = Panel(Design.surface)
  private let footer = Panel(Design.chrome)
  private let file = label("", InterfaceType.panelTitle, .semibold)
  private let target = label("", 12, .medium)
  private let section = label("", 12, .semibold)
  private let encoding = popup(FileEncoding.allCases.map(\.title))
  private let sql = NSTextView()
  private lazy var scroll = scrollPane(sql, horizontal: false)
  private let progress = NSProgressIndicator()
  private let status = label("", 12, .medium)
  private let detail = NSTextField(wrappingLabelWithString: "")
  private lazy var start = NSButton(title: "", target: self, action: #selector(submit))
  private lazy var cancel = NSButton(title: L("ui.close"), target: self, action: #selector(close))
  private var preview = ""

  init(_ ws: Workspace, source: TransferSource) {
    workspace = ws
    profile = ws.profile
    database = ws.database
    job = TransferJob(source, profile: ws.profile, database: ws.database)
    super.init()
    panel.contentView = root
    panel.contentMinSize = .init(width: 670, height: 424)
    panel.title = L(job.isScript ? "dataRun.runScript" : "dataRun.import")
    panel.initialFirstResponder = sql
    file.stringValue = source.file.url.lastPathComponent
    file.toolTip = file.stringValue
    file.lineBreakMode = .byTruncatingMiddle
    target.lineBreakMode = .byTruncatingMiddle
    updateTarget()
    target.textColor = Design.muted
    encoding.isHidden = !job.isScript
    encoding.target = self
    encoding.action = #selector(changeEncoding)
    encoding.setAccessibilityLabel(L("file.encoding"))
    header.edges = .minYEdge
    footer.edges = .maxYEdge
    header.add(file, target, encoding)
    sql.isEditable = false
    sql.isSelectable = true
    sql.isRichText = false
    sql.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    sql.backgroundColor = Design.canvas
    sql.textColor = Design.text
    sql.textContainerInset = NSSize(width: 14, height: 10)
    sql.isVerticallyResizable = true
    sql.autoresizingMask = [.width]
    sql.textContainer?.widthTracksTextView = true
    sql.usesFindBar = true
    detail.font = .systemFont(ofSize: InterfaceType.caption)
    detail.isSelectable = true
    progress.style = .bar
    progress.minValue = 0
    progress.maxValue = 1
    progress.isIndeterminate = false
    footer.add(progress, status, detail, start, cancel)
    root.add(header, section, scroll, footer)
    root.onResize = { [weak self] in self?.layout() }
    layout()
  }

  #if SQLPIER_UI_TESTS
    func showForTest(send: @escaping StartDelivery.Sender) -> (
      target: NSTextField, sql: NSTextView, start: NSButton, cancel: NSButton, detail: NSTextField
    ) {
      job = TransferJob(job.source, profile: profile, database: database, send: send)
      show()
      return (target, sql, start, cancel, detail)
    }
  #endif

  func show() {
    guard let ws = workspace, let window = ws.owner, let tab = ws.current, window.active === ws else { return }
    panel.present(in: window, for: tab, retaining: self, page: .transfer, cancel: { [weak self] in self?.close() })
    prepare()
  }
  private func layout() {
    let width = root.bounds.width, height = root.bounds.height
    header.box(0, height - 65, width, 65)
    file.box(18, 33, width - (job.isScript ? 230 : 36), 22)
    target.box(18, 11, width - (job.isScript ? 230 : 36), 18)
    encoding.box(width - 192, 18, 174, 28)
    section.box(18, height - 101, width - 36, 23)
    scroll.box(0, 112, width, max(50, height - 218))
    footer.box(0, 0, width, 112)
    progress.box(17, 92, width - 34, 10)
    status.box(18, 63, width - 36, 23)
    let actions = DialogActions(width: width, centerY: 33)
    let edge = actions.trailing(start.isHidden ? [(cancel, 128)] : [(cancel, 128), (start, 140)])
    detail.box(18, 7, max(110, edge - 28), 51)
  }

  var closeState: ToolCloseState {
    if job.paused || job.phase == .missing { return .review }
    if job.running { return .busy }
    if job.phase == .finished && job.failure != nil && wasSubmitted { return .review }
    return .clean
  }
  func releaseSource() { job.source.close() }

  var canStop: Bool { (job.running || job.paused) && job.phase != .closing && !job.cancelled }
  func stop() { if canStop { job.stop() } }

  private func prepare() {
    preview = ""
    sql.string = ""
    job.onChange = { [weak self] in self?.update() }
    job.onImport = { [profile] shape in
      GridWrite(shape: shape, changesCount: true).publish(to: profile)
    }
    job.prepare()
  }
  @objc private func changeEncoding() {
    guard job.isScript, job.completed == 0, !job.running, job.phase != .missing,
      FileEncoding.allCases.indices.contains(encoding.indexOfSelectedItem) else { return }
    job.source.close()
    job = TransferJob(.init(script: job.source.file, encoding: FileEncoding.allCases[encoding.indexOfSelectedItem],
      lite: profile.lite), profile: profile, database: database)
    prepare()
  }
  @objc private func submit() {
    if job.phase == .missing { job.check(); return }
    guard let ws = workspace, ws.owner?.active === ws,
      ws.profile.str("id") == profile.str("id"), ws.profile.num("revision") == profile.num("revision"),
      SQL.sameName(ws.database, database), job.canExecute, job.phase == .ready else {
      notice(L("file.stale"))
      return
    }
    job.start()
  }
  @objc private func close() {
    if job.running { job.stop(); return }
    if job.phase == .missing {
      if alert(L("dataRun.unknown"), L("dataRun.abandonNote"), confirm: L("dataRun.abandon")) {
        job.abandon()
      }
      return
    }
    if job.paused { job.stop(); return }
    job.source.close()
    panel.finishTool()
  }

  private var displayedDatabase: String?
  private func updateTarget() {
    guard !SQL.sameName(displayedDatabase, job.currentDB) else { return }
    displayedDatabase = job.currentDB
    let size = ByteCountFormatter.string(fromByteCount: job.source.file.size, countStyle: .file)
    target.stringValue = [profile.str("name"), job.source.target?.shape.target ?? job.currentDB, size]
      .filter { !$0.isEmpty }.joined(separator: "   /   ")
    target.toolTip = target.stringValue
  }

  private func update() {
    updateTarget()
    let ready = job.phase == .ready
    let unknown = job.phase == .missing
    let done = job.phase == .finished
    let previous = panel.transferring
    panel.transferring = job.running
    if previous != panel.transferring || job.cancelled { workspace?.updateRun() }
    // Keep the review stable. Rendering every subsequent batch wastes CPU and
    // can displace a user's selection while they inspect the first statement.
    if let batch = job.batch, ready || unknown || done, let statement = job.reviewSQL {
      preview = String(statement.prefix(65536))
      if preview.utf8.count != statement.utf8.count { preview += "\n…" }
      sql.string = preview
      section.stringValue = L(job.isScript ? "dataRun.scriptRange" : "dataRun.rowsRange", ["range": batch.span])
    }
    if section.stringValue.isEmpty { section.stringValue = L("ui.preview") }
    let summary = L(job.isScript ? "dataRun.scriptProgress" : "dataRun.progress", [
      "n": job.completed.formatted(), "line": job.lastLine.formatted(), "affected": job.affected.formatted()])
    status.stringValue = summary
    status.textColor = Design.text
    progress.doubleValue = job.progress
    start.isHidden = !ready && !unknown
    if job.paused {
      start.title = L(job.awaitingCommit ? "classic.commit" : "ui.continue")
    } else {
      start.title = L(unknown ? "dataRun.check" : job.isScript ? "dataRun.runScript" : "dataRun.import")
    }
    start.isEnabled = unknown || ready && job.canExecute
    cancel.title = L(unknown ? "dataRun.abandon" : job.running || job.paused ? "ui.stop" : "ui.close")
    Shortcuts.shared.hints.watch(cancel, title: cancel.title, ids: canStop ? ["ui.stop"] : [])
    cancel.isEnabled = !job.running || (!job.cancelled && job.phase != .closing)
    encoding.isEnabled = (ready || done) && !wasSubmitted
    detail.textColor = Design.muted
    switch job.phase {
    case .idle, .preparing:
      detail.stringValue = L("file.reading")
    case .ready:
      if job.paused {
        detail.stringValue = L(job.awaitingCommit ? "dataRun.rollback" : "menu.confirmTarget")
      } else {
        detail.stringValue = L(job.canExecute ? job.isScript ? "dataRun.scriptNote" : "dataRun.commitNote"
          : "dataRun.unavailable")
      }
    case .submitting, .closing:
      wasSubmitted = true
      encoding.isEnabled = false
      let range = job.batch?.span ?? ""
      detail.stringValue = job.cancelled ? L("dataRun.stopping")
        : L(job.isScript ? "dataRun.scriptRange" : "dataRun.rowsRange", ["range": range])
    case .missing:
      detail.stringValue = L("dataRun.unknown")
      detail.textColor = .systemOrange
    case .finished:
      if let failure = job.failure {
        if job.batch == nil {
          preview = ""
          section.stringValue = L("ui.import_failed")
        }
        sql.string = failure + (preview.isEmpty ? "" : "\n\n" + preview)
        detail.stringValue = failure
        detail.textColor = .systemRed
      } else {
        detail.stringValue = L(job.cancelled ? "dataRun.cancelled" : "dataRun.finished")
        if job.uncommitted { detail.stringValue += " " + L("dataRun.rollback") }
        detail.textColor = job.cancelled || job.uncommitted ? .systemOrange : Design.positive
      }
    }
    if done, job.isScript, !job.source.lite, wasSubmitted {
      status.stringValue += " · " + L("dataRun.executionOnly")
      status.toolTip = status.stringValue
      if job.sessionClosed {
        if job.failure == nil && !job.cancelled {
          detail.stringValue = L("dataRun.scriptClosed")
          detail.textColor = Design.muted
        } else {
          sql.string = L("dataRun.scriptClosed") + "\n\n" + sql.string
        }
      }
    }
    detail.toolTip = detail.stringValue
    if lastPhase != job.phase { layout(); lastPhase = job.phase }
  }
  private var lastPhase: TransferJob.Phase?
  private var wasSubmitted = false
}
