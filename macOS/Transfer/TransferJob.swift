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
  private var currentDB: String
  private let send: StartDelivery.Sender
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
  var running: Bool { phase == .preparing || phase == .submitting || phase == .closing }
  var isScript: Bool { source.target == nil }
  var canExecute: Bool {
    !profile.str("id").isEmpty && profile.str("id") != "demo" && !profile.flag("readonly")
      && profile.lite == source.lite
  }

  init(_ source: TransferSource, profile: Object, database: String,
    send: @escaping StartDelivery.Sender = RPC.send)
  {
    self.source = source
    self.profile = profile
    self.database = database
    currentDB = database
    self.send = send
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
    do { _ = try RPC.frame(frame) } catch { finish(error.localizedDescription); return }
    phase = .submitting
    page = 0
    job = ""
    onChange?()
    delivery = StartDelivery(frame, send: send) { [weak self] outcome in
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

  private func readResult() {
    let token = job
    guard !token.isEmpty, phase == .submitting else { return }
    let frame: Object = ["op": "page", "job": token, "page": page, "set": 0,
      "typed": true, "waitMs": 500, "observed": 0]
    send(frame) { [weak self] result in
      guard let self, self.phase == .submitting, token == self.job else { return }
      guard let data = try? result.get() as? Object, let done = data["done"] as? Bool,
        data["error"] is NSNull || data["error"] is String else { self.missing(); return }
      if self.step == .metadata, self.page < data.num("pages") {
        self.metadata += data.rows
        self.page += 1
      }
      if !done || self.step == .metadata && self.page < data.num("pages") {
        DispatchQueue.main.asyncAfter(deadline: .now() + (done ? 0 : 0.05)) { [weak self] in
          self?.readResult()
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
      // 新服务以最终事务标记为准。只有旧 MySQL 服务可以退回执行前的手动提交提示。
      let active = data.strictFlag("transactionActive")
      let legacy = !source.lite && data["transactionActive"] == nil && data["autoCommit"] == nil
      guard legacy || (active != nil && (source.lite || data.strictFlag("autoCommit") != nil)) else {
        finish(L("dataRun.unknown"))
        return
      }
      if active ?? (step == .data && data.flag("manualCommit")) {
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
      uncommitted = source.lite && data["transactionActive"] as? Bool != false
      // A successful USE changes the expected context for later statements.
      if !source.lite, let database = Self.selectedDatabase(batch.sql) { currentDB = database }
    }
    affected += batchAffected
    completed += isScript ? 1 : batch.last - batch.first + 1
    lastLine = batch.last
    progress = min(0.99, Double(batch.offset) / Double(max(1, source.file.size)))
    self.batch = nil
    if !released { finish(L("dataRun.cleanup")); return }
    readFile(initial: false)
  }

  static func selectedDatabase(_ statement: String) -> String? {
    guard statement.range(of: "USE", options: .caseInsensitive) != nil else { return nil }
    let parsed = SQLScript(statement, lite: false)
    let stripped = NSMutableString(string: statement)
    for span in parsed.spans.reversed() where span.kind == .comment || span.kind == .line {
      let value = parsed.text.substring(with: span.range)
      guard !value.hasPrefix("/*!"), !value.hasPrefix("/*M!") else { return nil }
      stripped.replaceCharacters(in: span.range, with: " ")
    }
    var text = (stripped as String).trimmingCharacters(in: .whitespacesAndNewlines)
    if text.last == ";" { text.removeLast() }
    guard text.prefix(3).uppercased() == "USE", text.dropFirst(3).first?.isWhitespace == true else {
      return nil
    }
    let name = text.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines)
    if name.count > 2, name.first?.asciiValue == 96, name.last?.asciiValue == 96 {
      let tick = String(UnicodeScalar(96))
      return String(name.dropFirst().dropLast()).replacingOccurrences(of: tick + tick, with: tick)
    }
    return !name.isEmpty && name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" })
      ? name : nil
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
