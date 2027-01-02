import Foundation

enum DatabaseAction: CaseIterable {
  case create, alter, drop

  var key: String {
    switch self {
    case .create: return "menu.makeDB"
    case .alter: return "menu.alterDB"
    case .drop: return "menu.dropDB"
    }
  }

  func statement(name: String, encoding: CharacterOptions = .init(), server: MySQLCatalog? = nil)
    throws -> String
  {
    guard StoredObject.valid(name), name.unicodeScalars.count <= 64, !name.hasSuffix(" ") else {
      throw PierError(L("database.invalidName"))
    }
    let target = SQL.ident(name)
    if self == .drop { return "DROP DATABASE " + target + ";" }
    if self == .alter && encoding.inherit { throw PierError(L("options.invalidEncoding")) }
    let options = try encoding.sql(using: server, defaultForTable: true)
    return (self == .create ? "CREATE" : "ALTER") + " DATABASE " + target
      + (options.isEmpty ? "" : " " + options) + ";"
  }
}

/// Submits one generated schema command. Only the in-memory example can use
/// a tab's lease. Missing acknowledgements recover by receipt or job, never by
/// resubmitting SQL. A private session always closes after the job finishes.
final class SchemaExecution {
  enum Outcome {
    case applied
    case rejected(String)
    case missing
    case indeterminate(String)
  }
  private let id: String
  private let revision: Int
  private let session: String
  private let originalLease: String
  private let change: TableChange?
  func affects(_ shape: TableShape?) -> Bool {
    guard let change, let shape else { return true }
    return change.affectedShapes.contains { SQL.sameName(shape.target, $0.target) }
  }
  private let sample: Bool
  var onSampleLease: ((String) -> Void)?
  private let injected: StartDelivery.Sender?
  private var send: StartDelivery.Sender { injected ?? RPC.catalog }
  private let report: (Outcome) -> Void
  private var delivery: StartDelivery?
  private var job = "", lease = ""
  private var rollbackReason: String?
  private var previousJob: String?
  private var pollingDelay = 0.1
  private var pageTicket = 0
  private let cleanup = QuitWait()
  var onClosing: (() -> Void)?
  var onClose: ((Bool) -> Void)?
  private enum Phase { case ready, pending, missing, finished }
  private var phase = Phase.ready

  init?(
    profile: Object, change: TableChange? = nil,
    example: (session: String, lease: String)? = nil,
    send: StartDelivery.Sender? = nil,
    report: @escaping (Outcome) -> Void
  ) {
    guard !profile.flag("readonly"), !profile.str("id").isEmpty,
      (change?.shape.lite ?? false) == profile.lite,
      (example != nil) == (profile.str("id") == "demo"), example?.session.isEmpty != true
    else { return nil }
    self.change = change
    sample = example != nil
    session = example?.session ?? UUID().uuidString
    originalLease = example?.lease ?? ""
    id = profile.executionID
    revision = profile.num("revision")
    injected = send
    self.report = report
  }

  func create(name: String, encoding: CharacterOptions, server: MySQLCatalog?) throws {
    guard change == nil else { throw PierError(L("structure.invalid")) }
    try submit(DatabaseAction.create.statement(name: name, encoding: encoding, server: server))
  }

  func apply() throws {
    guard let change else { throw PierError(L("structure.invalid")) }
    try submit(change.sql)
  }

  private func submit(_ sql: String) throws {
    guard phase == .ready else { return }
    var frame: Object = [
      "op": "start", "id": id, "revision": revision, "session": session,
      "lease": rollbackReason == nil ? originalLease : lease,
      "requestID": UUID().uuidString, "confirmed": true, "sql": sql,
    ]
    if let change {
      frame["database"] = change.shape.database
      if change.ddlEscapes && rollbackReason == nil { frame["ddlEscapes"] = true }
    }
    let packet = try RPC.Prepared(frame)
    phase = .pending
    delivery = StartDelivery(packet, send: injected, duringTermination: true) { [weak self] result in
      guard let self, self.phase == .pending else { return }
      switch result {
      case .refused(let error):
        self.finish(
          self.rollbackReason == nil
            ? .rejected(error.localizedDescription)
            : .indeterminate(error.localizedDescription))
      case .unknown: self.pause()
      case .accepted(let token, let lease):
        self.delivery = nil
        if self.rollbackReason != nil { self.previousJob = self.job }
        self.job = token
        self.lease = lease
        if self.sample { self.onSampleLease?(lease) }
        self.read()
      }
    }
    delivery?.submit()
  }

  func check() {
    guard phase == .missing else { return }
    phase = .pending
    if let delivery { delivery.check() } else { read() }
  }

  func dismiss() {
    guard phase == .missing else { return }
    phase = .finished
    closeSession(checkJob: true)
  }

  private func pause() {
    phase = .missing
    report(.missing)
  }

  private var page: Object {
    ["op": "page", "job": job, "page": 0, "set": 0, "typed": true]
  }

  private func read() {
    guard phase == .pending, !job.isEmpty else { return }
    pageTicket += 1
    let ticket = pageTicket
    var frame = page
    frame["waitMs"] = 350
    frame["observed"] = 0
    send(frame) { [weak self] result in
      guard let self, self.phase == .pending, self.pageTicket == ticket else { return }
      self.pageTicket += 1
      guard let data = try? result.get() as? Object, let done = data["done"] as? Bool else {
        self.pause()
        return
      }
      if !done {
        DispatchQueue.main.asyncAfter(deadline: .now() + self.pollingDelay) { [weak self] in
          self?.read()
        }
        self.pollingDelay = min(1, self.pollingDelay * 2)
        return
      }
      let error = data.str("error")
      let count = data.num("sets")
      if let reason = self.rollbackReason {
        if !data.flag("sessionLost"), data["error"] is NSNull, count == 1,
          data["transactionActive"] as? Bool == false, data["affected"] is NSNumber
        {
          self.finish(.rejected(reason))
        } else {
          self.finish(.indeterminate([reason, error].joined(separator: " ")))
        }
        return
      }
      // Only a completed BEGIN on the borrowed, previously idle example
      // proves that this operation owns the transaction. Never roll back a
      // user's session or retry a failed statement.
      if self.sample, let change = self.change, change.statements > 1,
        count > 0, count < change.statements, !error.isEmpty, !data.flag("sessionLost")
      {
        self.rollbackReason = displayError(error)
        self.phase = .ready
        do { try self.submit("ROLLBACK;") } catch {
          self.finish(.indeterminate(error.localizedDescription))
        }
        return
      }
      let partial =
        self.change?.action == .copy && self.change?.shape.lite == false
        && count > 0 && self.change?.statements != 1
      if !data.flag("sessionLost"), !error.isEmpty, !partial,
        self.explicitRefusal(error, completed: count)
      {
        self.finish(.rejected(displayError(error)))
      } else if data.flag("sessionLost") || !error.isEmpty || data.flag("transactionActive") {
        let detail = [partial ? L("tableChange.partial") : "", displayError(error)]
          .filter { !$0.isEmpty }.joined(separator: " ")
        self.finish(.indeterminate(detail))
      } else if data["error"] is NSNull, count == (self.change?.statements ?? 1),
        data["affected"] is NSNumber, !data.flag("truncated")
      {
        self.finish(.applied)
      } else {
        self.pause()
      }
    }
  }

  // Never turn a disconnect, a worker failure or a partly committed copy into
  // a retryable validation error. SQLite rolls back unfinished transactions
  // when the private connection closes. A borrowed sample must not be closed.
  private func explicitRefusal(_ error: String, completed: Int) -> Bool {
    if change?.shape.lite == true {
      guard completed == 0 || (!sample && change?.statements != 1) else { return false }
      return error.range(
        of:
          #"(?i)^(?:table .* already exists|index .* already exists|duplicate column name:|no such (?:table|column|index):|near .*syntax error|database is (?:locked|busy)|(?:UNIQUE|NOT NULL|CHECK|FOREIGN KEY) constraint failed|cannot (?:add|drop|rename) |error in (?:table|index|view|trigger) |attempt to write a readonly database)"#,
        options: .regularExpression) != nil
    }
    let codes =
      change == nil
      ? "1007|1044|1045|1102|1115|1253|1273"
      : "1005|1008|1022|1044|1045|1046|1049|1050|1051|1054|1059|1060|1061|1062|1063|1064|1067|1068|1069|1070|1071|1072|1075|1082|1090|1091|1102|1103|1107|1115|1118|1136|1142|1143|1146|1166|1170|1215|1253|1265|1273|1292|1364|1366|1406|1451|1452|1553|1701|1822|1826|1832|1833|3780"
    return completed == 0
      && error.range(
        of: #"^MySqlError \{ ERROR ("# + codes + #") \([A-Z0-9]{5}\): "#,
        options: .regularExpression) != nil
  }

  private func finish(_ outcome: Outcome) {
    phase = .finished
    if !lease.isEmpty { closeSession(checkJob: false) }
    report(outcome)
  }

  private func closeSession(checkJob: Bool) {
    onClosing?()
    guard !lease.isEmpty else {
      onClose?(false)
      return
    }
    // Keep the lease alive independently of the sheet. Closing a running
    // job is refused. Wait only for its status and never cancel the DDL.
    cleanup.arm(seconds: 8) { [self] in onClose?(false) }
    if checkJob { awaitCompletion() } else { release() }
  }

  private func awaitCompletion() {
    guard !cleanup.finished else { return }
    send(page) { [weak self] response in
      guard let self, !self.cleanup.finished else { return }
      if let data = try? response.get() as? Object, data["done"] as? Bool == false {
        let timer = Timer(fire: Date(timeIntervalSinceNow: 0.5), interval: 0, repeats: false) {
          [weak self] _ in self?.awaitCompletion()
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
      } else {
        self.release()
      }
    }
  }

  private func release() {
    let frame: Object =
      sample
      ? ["op": "release", "job": job]
      : ["op": "close", "id": id, "session": session, "lease": lease]
    send(frame) { [weak self] result in
      guard let self, !self.cleanup.finished else { return }
      let ok = (try? result.get() as? Bool) == true
      if let previous = self.previousJob {
        self.send(["op": "release", "job": previous]) { [weak self] reply in
          guard let self, self.cleanup.complete() else { return }
          self.onClose?(ok && (try? reply.get() as? Bool) == true)
        }
      } else if self.cleanup.complete() {
        self.onClose?(ok)
      }
    }
  }
}
