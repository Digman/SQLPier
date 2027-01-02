import Foundation

/// The worker has its own session and never borrows an editor's transaction.
/// A missing result can only be inspected, even if the job was not acknowledged.
final class TransferJob {
  enum Phase { case idle, preparing, ready, submitting, missing, closing, finished }
  private enum Step { case metadata, data, commit }
  let source: TransferSource
  private let profile: Object
  let database: String
  private let session = UUID().uuidString
  private var lease = ""
  private var job = ""
  private(set) var currentDB: String

  /// 就绪时显示下一步；回执不明或失败时显示实际发出的步骤，而非下一批的内容。
  var reviewSQL: String? {
    guard let batch else { return nil }
    if phase == .ready { return awaitingCommit ? "COMMIT" : batch.sql }
    switch step {
    case .metadata: return source.target?.shape.editFieldsSQL
    case .data: return batch.sql
    case .commit: return "COMMIT"
    }
  }
  private let injected: StartDelivery.Sender?
  private var send: StartDelivery.Sender { injected ?? RPC.send }
  private var delivery: StartDelivery?
  private var step = Step.data
  private var checkingReceipt = false
  private(set) var awaitingCommit = false
  var paused: Bool { phase == .ready && !lease.isEmpty }
  private var metadata: Cells = []
  private var page = 0
  private var batchAffected = 0
  private(set) var phase = Phase.idle
  private(set) var progress: Double = 0
  private(set) var completed = 0
  private(set) var affected = 0
  private(set) var batch: SQLTransferBatch?
  private(set) var failure: String?
  private(set) var cancelled = false
  private(set) var sessionClosed = false
  // A MySQL script can start a transaction without changing @@autocommit.
  // Report execution only. SQLite supplies a post-statement transaction flag.
  private(set) var uncommitted = false
  private(set) var lastLine = 0
  var onChange: (() -> Void)?
  var onImport: ((TableShape) -> Void)?
  var running: Bool { phase == .preparing || phase == .submitting || phase == .closing }
  var isScript: Bool { source.target == nil }
  var canExecute: Bool {
    !profile.str("id").isEmpty && profile.str("id") != "demo" && !profile.flag("readonly")
      && profile.lite == source.lite
  }

  init(_ source: TransferSource, profile: Object, database: String,
    send: StartDelivery.Sender? = nil)
  {
    self.source = source
    self.profile = profile
    self.database = database
    currentDB = database
    injected = send
  }

  func prepare() {
    guard phase == .idle else { return }
    readFile(initial: true)
  }
  func start() {
    guard phase == .ready, let batch, !cancelled, canExecute else { return }
    if awaitingCommit {
      // “提交事务”只批准本批，下一批仍然要等“继续”。
      awaitingCommit = false
      submit("COMMIT", step: .commit)
      return
    }
    checkingReceipt = false
    do {
      let handle = try source.file.open()
      try handle.close()
    } catch {
      finish(error.localizedDescription)
      return
    }
    if let target = source.target {
      guard SQL.sameName(target.shape.database, database) else { finish(L("file.stale")); return }
      submit(target.shape.editFieldsSQL, step: .metadata)
    } else {
      submit(batch.sql, step: .data)
    }
  }
  func stop() {
    guard running || paused, phase != .closing, !cancelled else { return }
    cancelled = true
    source.progress.cancel()
    if paused { finish(); return }
    onChange?()
    // Finish the in-flight statement including its receipt. Sending an
    // asynchronous KILL here could make the committed range unknowable.
  }
  func check() {
    guard phase == .missing else { return }
    // 手动回读只核对原任务；任何新的 start 都要等用户再次明确继续。
    checkingReceipt = true
    phase = .submitting
    onChange?()
    if let delivery { delivery.check() } else { readResult() }
  }
  func abandon() {
    guard phase == .missing else { return }
    finish(L("dataRun.unknown"))
  }

  private func readFile(initial: Bool) {
    if cancelled { finish(); return }
    phase = .preparing
    onChange?()
    let source = source
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let result = Result { try source.next() }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.phase == .preparing else { return }
        if self.cancelled { self.finish(); return }
        do {
          self.batch = try result.get()
          guard let batch = self.batch else {
            self.progress = 1
            self.finish(initial ? L("file.noRows") : nil)
            return
          }
          if initial || self.checkingReceipt {
            self.phase = .ready
            self.onChange?()
          } else {
            self.submit(batch.sql, step: .data)
          }
        } catch { self.finish(error.localizedDescription) }
      }
    }
  }

  private func submit(_ sql: String, step: Step) {
    guard canExecute, !sql.isEmpty, sql.utf8.count <= 8 << 20 else {
      finish(L("file.tooMuchSQL"))
      return
    }
    self.step = step
    var frame: Object = [
      "op": "start", "id": profile.executionID, "revision": profile.num("revision"),
      "session": session, "lease": lease, "requestID": UUID().uuidString, "database": currentDB,
      "sql": sql, "confirmed": step != .metadata,
    ]
    if isScript { frame["editorRun"] = true }
    let packet: RPC.Prepared
    do { packet = try RPC.Prepared(frame) } catch { finish(error.localizedDescription); return }
    phase = .submitting
    page = 0
    job = ""
    onChange?()
    delivery = StartDelivery(packet, send: injected) { [weak self] outcome in
      guard let self, self.phase == .submitting else { return }
      switch outcome {
      case .unknown: self.missing()
      case .refused(let error): self.finish(error.localizedDescription)
      case .accepted(let token, let lease):
        self.delivery = nil
        self.lease = lease
        self.job = token
        self.readResult()
      }
    }
    delivery?.submit()
  }

  private func readResult(observed: Int = 0) {
    let token = job
    guard !token.isEmpty, phase == .submitting else { return }
    let frame: Object = ["op": "page", "job": token, "page": page, "set": 0,
      "typed": true, "waitMs": 500, "observed": observed]
    send(frame) { [weak self] result in
      guard let self, self.phase == .submitting, token == self.job else { return }
      guard let data = try? result.get() as? Object, let done = data["done"] as? Bool,
        data["error"] is NSNull || data["error"] is String else { self.missing(); return }
      let pages = self.step == .metadata ? data.num("pages") : 0
      let advanced = self.page < pages
      if advanced {
        self.metadata += data.rows
        self.page += 1
      }
      if let next = LogicalPage.nextRead(done: done, buffered: self.page < pages, advanced: advanced,
        total: data.num("total"), idle: 0.05) {
        DispatchQueue.main.asyncAfter(deadline: .now() + next.delay) { [weak self] in
          self?.readResult(observed: next.observed)
        }
        return
      }
      guard !data.flag("sessionLost") else { self.finish(L("dataRun.unknown")); return }
      let error = data.str("error")
      if !error.isEmpty {
        let caution = self.step == .metadata ? "" : L("ui.verify_outcome") + "\n"
        self.finish(caution + displayError(error))
        return
      }
      guard data["affected"] is NSNumber, data.num("sets") > 0,
        self.isScript || (data.num("sets") == 1 && !data.flag("truncated"))
      else { self.missing(); return }
      self.send(["op": "release", "job": token]) { [weak self] released in
        guard let self, self.phase == .submitting, self.job == token else { return }
        let clean = (try? released.get() as? Bool) == true
        self.accept(data, released: clean)
      }
    }
  }

  private func accept(_ data: Object, released: Bool) {
    guard let batch else { finish(L("dataRun.unknown")); return }
    if step == .metadata {
      guard !cancelled else { finish(); return }
      guard released, source.target?.matches(metadata) == true else { finish(L("file.stale")); return }
      metadata.removeAll()
      if checkingReceipt {
        phase = .ready
        onChange?()
      } else {
        submit(batch.sql, step: .data)
      }
      return
    }
    if step == .data { batchAffected = data.num("affected") }
    if !isScript {
      guard let transaction = SessionTransaction(data, lite: source.lite) else {
        finish(L("dataRun.unknown"))
        return
      }
      if transaction.active {
        guard !source.lite, step == .data else { finish(L("dataRun.unknown")); return }
        guard released else { finish(L("dataRun.cleanup")); return }
        if checkingReceipt {
          if cancelled { finish(); return }
          awaitingCommit = true
          phase = .ready
          onChange?()
        } else {
          submit("COMMIT", step: .commit)
        }
        return
      }
    }
    if isScript {
      uncommitted = source.lite && data.strictFlag("transactionActive") != false
      if !source.lite {
        let selected = data.str("sessionDatabase")
        if !selected.isEmpty {
          currentDB = selected
        } else if batch.sql.range(of: "USE", options: .caseInsensitive) != nil,
          SQLScript(batch.sql, lite: false).selectsDatabase {
          finish(L("server.databaseUnknown"))
          return
        }
      }
    }
    affected += batchAffected
    // Publish only the batch the server has acknowledged, even if the next
    // batch fails, is cancelled or needs a manual receipt check.
    if batchAffected > 0, let target = source.target { onImport?(target.shape) }
    completed += isScript ? 1 : batch.last - batch.first + 1
    lastLine = batch.last
    progress = min(0.99, Double(batch.offset) / Double(max(1, source.file.size)))
    self.batch = nil
    if !released { finish(L("dataRun.cleanup")); return }
    readFile(initial: false)
  }

  private func missing() { phase = .missing; onChange?() }
  private func finish(_ issue: String? = nil) {
    source.close()
    failure = issue
    delivery = nil
    guard !lease.isEmpty else { phase = .finished; onChange?(); return }
    phase = .closing
    onChange?()
    send(["op": "close", "id": profile.executionID, "session": session, "lease": lease]) {
      [weak self] reply in
      guard let self, self.phase == .closing else { return }
      self.sessionClosed = (try? reply.get() as? Bool) == true
      if !self.sessionClosed {
        self.failure = [issue, L("dataRun.cleanup")].compactMap { $0 }.joined(separator: "\n")
      }
      self.phase = .finished
      self.onChange?()
    }
  }
}
