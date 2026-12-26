import AppKit

/// The last verified mode and the risk of losing writes are separate. A
/// pending command may require a warning before it has a terminal status.
struct SessionCloseRisk {
  enum Status { case automatic, manual, active, unknown }
  private(set) var status: Status?
  private(set) var mayRollback = false
  private var acceptedJob: String?
  private var finishingJob: String?

  mutating func willSend(confirmed: Bool) {
    acceptedJob = nil
    finishingJob = nil
    if confirmed { mayRollback = true }
  }

  mutating func accepted(job: String, sql: String, confirmed: Bool) {
    guard !job.isEmpty else { return }
    acceptedJob = job
    guard confirmed, sql.utf8.count <= 64 else { return }
    var statement = sql.trimmingCharacters(in: .whitespacesAndNewlines)
    if statement.last == ";" {
      statement.removeLast()
      statement = statement.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if ["COMMIT", "ROLLBACK"].contains(statement.uppercased()) { finishingJob = job }
  }

  /// Only the terminal page of this pane's accepted job can update its mode.
  /// Old helpers provide a pre-execution manualCommit hint but no MySQL flags.
  mutating func completed(job: String, page: Object, lite: Bool) {
    guard job == acceptedJob, page.flag("done"),
      page["error"] is NSNull || page["error"] is String else { return }
    let auto = page.strictFlag("autoCommit")
    let active = page.strictFlag("transactionActive")
    let legacy = !lite && page["autoCommit"] == nil && page["transactionActive"] == nil
    let valid = legacy || (active != nil && (lite || auto != nil))
    let success = page.str("error").isEmpty && !page.flag("sessionLost")
      && valid && (!page.flag("truncated") || (!lite && !legacy))
    completed(
      job: job, success: success, transactionActive: active,
      manualCommit: !lite && page.flag("manualCommit"), autoCommit: auto)
  }

  mutating func completed(
    job: String, success: Bool, transactionActive: Bool? = nil, manualCommit: Bool = false,
    autoCommit: Bool? = nil
  ) {
    guard job == acceptedJob else { return }
    acceptedJob = nil
    let completedTransaction = job == finishingJob
    finishingJob = nil
    if manualCommit { mayRollback = true }
    if success, let transactionActive {
      mayRollback = transactionActive
      status = transactionActive ? .active : (autoCommit == false ? .manual : .automatic)
    } else {
      if success && completedTransaction { mayRollback = false }
      status = mayRollback ? .unknown : nil
    }
  }
}

struct CloseDrafts {
  var rows = 0, structures = 0, forms = 0, connections = 0
  var receipt = false

  var hasChanges: Bool { rows + structures + forms + connections > 0 }
  var warnings: [String] {
    var lines = [String]()
    if rows > 0 { lines.append(L("close.rows", ["count": String(rows)])) }
    if structures > 0 { lines.append(L("close.structures", ["count": String(structures)])) }
    if forms > 0 { lines.append(L("close.forms", ["count": String(forms)])) }
    if connections > 0 { lines.append(L("close.connections", ["count": String(connections)])) }
    if receipt { lines.append(L("close.toolReceipt")) }
    return lines
  }
}

struct SessionCloseReview {
  let title: String
  let message: String
  let action: String

  init?(tabs: [QueryPane], subset: Bool, connection: String?, extra: CloseDrafts = .init(),
        toolCount: Int = 0, quitting: Bool = false) {
    let drafts = tabs.filter(\.changed).count
    // 已完成查询的缓存翻页也可能失败，不能把它误报为写入回执丢失。
    let rollback = tabs.contains {
      !$0.missingReceipt && !$0.closedSession && !$0.sessionLost && $0.closeRisk.mayRollback
    }
    let lost = tabs.contains { $0.sessionLost && $0.closeRisk.mayRollback }
    let unknown = tabs.contains(where: \.missingReceipt)
    var warnings = extra.warnings
    if tabs.contains(where: { $0.closedSession && $0.statusUnknown }) {
      warnings.append(L("close.verifySession"))
    }
    if drafts > 0 || rollback || unknown || lost {
      warnings.insert(Self.risks(drafts: drafts, unknown: unknown, lost: lost, rollback: rollback), at: 0)
    }
    guard !warnings.isEmpty else { return nil }

    if quitting {
      title = L("close.quit")
    } else if subset, toolCount == 0, tabs.count == 1, let tab = tabs.first {
      title = L("close.tab", ["name": Self.name(tab.caption)])
    } else if subset {
      title = L("close.tabs", ["count": String(tabs.count + toolCount)])
    } else if let connection, !connection.isEmpty {
      title = L("close.connection", ["name": Self.name(connection)])
    } else {
      title = L("ui.close_sessions")
    }

    message = warnings.joined(separator: "\n")
    let discard = drafts > 0 || extra.hasChanges
    action = quitting ? L(discard ? "close.discardQuit" : "ui.quit_sqlpier")
      : L(discard ? "close.discard" : "ui.close")
  }

  static func risks(drafts: Int, unknown: Bool, lost: Bool, rollback: Bool) -> String {
    if unknown || lost {
      var risks = [String]()
      if unknown {
        risks.append(L(drafts > 0 ? "close.receiptDraft" : "close.receiptMissing"))
      } else if drafts > 0 {
        risks.append(drafts == 1 ? L("close.drafts") : L("close.many", ["count": String(drafts)]))
      }
      if lost { risks.append(L("perf.transaction")) }
      if rollback { risks.append(L("close.otherTransactions")) }
      return risks.joined(separator: "\n")
    }
    if drafts > 1 {
      return L(rollback ? "close.manyBoth" : "close.many", ["count": String(drafts)])
    }
    if drafts == 1 {
      return L(rollback ? "ui.unsaved_sql_will_be_lost_open" : "close.drafts")
    }
    return L("close.transaction")
  }

  static func name(_ source: String) -> String {
    let flat = source.components(separatedBy: .newlines).joined(separator: " ")
    if flat.count <= 44 { return flat }
    return flat.prefix(26) + "…" + flat.suffix(15)
  }

  func dialog() -> CompactAlert {
    CompactAlert(title, message, confirm: action, destructive: true)
  }
}

/// 比较网格输入时只在值副本上合并活动编辑器，不切换焦点、不保存行。
struct GridCloseDraft: Equatable {
  let id: UUID
  let inputs: [RowMutation.Input]

  init?(_ grid: GridEditing) {
    guard let draft = grid.draft else { return nil }
    var row = draft.model
    if let editor = grid.editor {
      let input = editor.currentEditor()?.string ?? editor.stringValue
      if grid.editorChanged || !SQL.sameName(input, grid.originalInput) {
        row.stage(.init(mode: .text, text: input), at: grid.editingColumn)
      }
    }
    guard row.action != .update || row.dirty else { return nil }
    id = draft.id
    inputs = row.inputs
  }
}

/// Modal loops can run pending catalog and editor callbacks. Any change to the
/// approved window, tab set, or draft cancels the close instead of redirecting it.
struct WindowCloseTarget: Equatable {
  private struct Tab: Equatable {
    let id: ObjectIdentifier
    let edits: Int
    let generation: Int
    let dirty: Bool
    let running: Bool
    let savingOutput: Bool
    let sessionLost: Bool
    let missing: Bool
    let database: Data
    let session: DesktopSession?
    let rollback: Bool
    let unknown: Bool
    let row: GridCloseDraft?

    init(_ tab: QueryPane) {
      id = ObjectIdentifier(tab)
      edits = tab.editRevision
      generation = tab.generation
      dirty = tab.changed
      running = tab.running
      savingOutput = tab.savingOutput
      sessionLost = tab.sessionLost
      missing = tab.missingReceipt
      database = Data(tab.dbName.utf8)
      session = DesktopSession(tab)
      rollback = tab.closeRisk.mayRollback
      unknown = tab.statusUnknown
      row = GridCloseDraft(tab.gridEditing)
    }
  }

  private let window: ObjectIdentifier
  private let active: ObjectIdentifier?
  private let workspaces: [ObjectIdentifier]
  private let indices: [Int]
  private let pages: [[ObjectIdentifier]]
  private let visible: [ObjectIdentifier?]
  private let pinned: [[Bool]]
  private let tools: [ObjectIdentifier]
  private let connection: ObjectIdentifier?
  private let connectionRevision: Int?
  private let connectionDirty: Bool
  private let tabs: [[Tab]]

  init(_ owner: MainWindow) { self.init(owner, only: nil) }

  init(_ owner: MainWindow, only workspace: Workspace?) {
    let reviewed = workspace.map { [$0] } ?? owner.workspaces
    window = ObjectIdentifier(owner)
    active = owner.active.map(ObjectIdentifier.init)
    workspaces = reviewed.map(ObjectIdentifier.init)
    indices = reviewed.map(\.index)
    pages = reviewed.map { $0.workPages.map(ObjectIdentifier.init) }
    visible = reviewed.map { $0.selectedPage.map(ObjectIdentifier.init) }
    pinned = reviewed.map { $0.workPages.map(\.pinned) }
    tools = owner.toolsOpen.map(ObjectIdentifier.init)
    let editor = owner.connectionManager?.editor
    connection = editor.map(ObjectIdentifier.init)
    connectionRevision = editor?.editRevision
    connectionDirty = editor?.dirty == true
    tabs = reviewed.map { $0.tabs.map(Tab.init) }
  }
}
