import AppKit

/// Only track the possibility of unsaved writes. A successful page of a
/// different job must never clear an earlier, unacknowledged write.
struct SessionCloseRisk {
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

  mutating func completed(
    job: String, success: Bool, transactionActive: Bool? = nil, manualCommit: Bool = false
  ) {
    guard job == acceptedJob else { return }
    acceptedJob = nil
    let completedTransaction = job == finishingJob
    finishingJob = nil
    if manualCommit { mayRollback = true }
    guard success else { return }
    if let transactionActive {
      mayRollback = transactionActive
    } else if completedTransaction {
      mayRollback = false
    }
  }
}

struct SessionCloseReview {
  let title: String
  let message: String
  let action: String

  init?(tabs: [QueryPane], subset: Bool, connection: String?) {
    let drafts = tabs.filter(\.changed).count
    let rollback = tabs.contains {
      !$0.missingReceipt && !$0.sessionLost && $0.closeRisk.mayRollback
    }
    let lost = tabs.contains { $0.sessionLost && $0.closeRisk.mayRollback }
    let unknown = tabs.contains(where: \.missingReceipt)
    guard drafts > 0 || rollback || unknown || lost else { return nil }

    if subset, tabs.count == 1, let tab = tabs.first {
      title = L("close.tab", ["name": Self.name(tab.caption)])
    } else if subset {
      title = L("close.tabs", ["count": String(tabs.count)])
    } else if let connection, !connection.isEmpty {
      title = L("close.connection", ["name": Self.name(connection)])
    } else {
      title = L("ui.close_sessions")
    }

    message = Self.risks(drafts: drafts, unknown: unknown, lost: lost, rollback: rollback)
    action = L(drafts > 0 ? "close.discard" : "ui.close")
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

  private static func name(_ source: String) -> String {
    let flat = source.components(separatedBy: .newlines).joined(separator: " ")
    if flat.count <= 44 { return flat }
    return flat.prefix(26) + "…" + flat.suffix(15)
  }

  func dialog() -> CompactAlert {
    CompactAlert(title, message, confirm: action, destructive: true)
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
    }
  }

  private let window: ObjectIdentifier
  private let active: ObjectIdentifier?
  private let workspaces: [ObjectIdentifier]
  private let indices: [Int]
  private let tabs: [[Tab]]

  init(_ owner: MainWindow) {
    window = ObjectIdentifier(owner)
    active = owner.active.map(ObjectIdentifier.init)
    workspaces = owner.workspaces.map(ObjectIdentifier.init)
    indices = owner.workspaces.map(\.index)
    tabs = owner.workspaces.map { $0.tabs.map(Tab.init) }
  }
}
