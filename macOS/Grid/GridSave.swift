import AppKit

/// One row operation on the pane's lease. The metadata read and the DML each
/// get one request ID. Recovery only reads a receipt or a page of that job.
final class GridSave {
  enum Kind { case insert, update, delete }
  private let kind: Kind
  private weak var editing: GridEditing?
  private let source: GridSource
  private let sql: String
  private let expected: Int
  private let selection: IndexSet
  private var destination: GridEditing.Destination
  private let sender: StartDelivery.Sender?
  private var delivery: StartDelivery?
  private var job = ""
  private var page = 0
  private var fields: Cells = []
  private var verificationStep = 0
  private var writing = false
  private let parameters: [FieldParameter]
  private var upload: Progress?
  private var uploadJob: String?
  private let writeID = UUID().uuidString
  private var recoveringCheck = false
  private var cancelled = false
  private var priorRisk = SessionCloseRisk()
  private(set) var unknown = false

  init(
    _ editing: GridEditing, source: GridSource, kind: Kind, sql: String, expected: Int,
    destination: GridEditing.Destination, parameters: [FieldParameter] = []
  ) {
    self.kind = kind
    self.parameters = parameters
    self.editing = editing
    self.source = source
    self.sql = sql
    self.expected = expected
    self.destination = destination.anchored(
      in: kind == .delete ? [] : editing.rows, source: source.verification)
    selection = editing.table.selectedRowIndexes
    #if SQLPIER_UI_TESTS
      sender = editing.tab.sendSubmission
    #else
      sender = nil
    #endif
  }

  deinit { releaseUpload() }

  var canStop: Bool { !writing && !unknown && !cancelled }

  // willSend protects closing the session before the receipt arrives. The
  // independent catalog read still belongs to the last verified session mode.
  var updateIsolation: Bool? {
    writing && kind == .update && !unknown ? priorRisk.mayRollback : nil
  }

  func continueEditing(row: Int, column: Int) {
    guard !unknown, !cancelled, !destination.key.isEmpty,
      destination.row == row, destination.column == column, editing?.draft?.row != row
    else { return }
    destination.edit = true
  }

  func start() {
    guard let editing, editing.tab.workspace != nil, editing.operation == nil,
      !editing.tab.sampleWriting, editing.tab.sampleReads.isEmpty else { return }
    editing.operation = self
    editing.tab.running = true
    editing.tab.pendingStart = true
    editing.tab.workspace?.updateRun()
    editing.note(L("row.checkFields"))
    send(source.shape.editFieldsSQL)
  }

  func stop() {
    guard canStop else { return }
    cancelled = true
    upload?.cancel()
    if !job.isEmpty { RPC.send(["op": "cancel", "job": job]) { _ in } }
  }

  /// 上传沿用最后一个验证任务。后台只在正式受理时取走参数，失联只查询原写入回执。
  private func prepareUpload(_ token: String) {
    guard let editing else { return }
    let tab = editing.tab
    let progress = Progress(totalUnitCount: -1)
    upload = progress
    uploadJob = token
    editing.note(L("field.upload"))
    let frame: Object = ["op": "desktop.1.fieldUpload", "id": tab.profile.executionID,
      "session": tab.session, "lease": tab.lease, "job": token, "requestID": writeID]
    let parameters = self.parameters
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = Result { try FieldParameter.upload(parameters, frame: frame, progress: progress) }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.upload === progress else { return }
        self.upload = nil
        guard !self.cancelled else { self.finish(error: L("row.cancelled")); return }
        do {
          try result.get()
          self.writing = true
          self.send(self.sql)
        } catch { self.finish(error: error.localizedDescription) }
      }
    }
  }

  private func releaseUpload() {
    guard let uploadJob else { return }
    self.uploadJob = nil
    RPC.send(["op": "release", "job": uploadJob]) { _ in }
  }

  private func send(_ statement: String) {
    guard let editing, editing.operation === self else { return }
    let tab = editing.tab
    guard editing.active, !tab.sampleWriting, tab.sampleReads.isEmpty, source.matches(tab),
      editing.table.selectedRowIndexes == selection,
      !cancelled
    else {
      finish(error: L(cancelled ? "row.cancelled" : "row.stale"))
      return
    }
    do {
      var frame = try tab.startRequest(statement, origin: writing ? .rowEditor : .reader, deferCells: false)
      if writing, let uploadJob {
        var request = frame.request
        request["uploadJob"] = uploadJob
        request["requestID"] = writeID
        frame = try RPC.Prepared(request)
      }
      if writing {
        priorRisk = tab.closeRisk
        tab.closeRisk.willSend(confirmed: true)
        editing.note(L("gridEdit.saving"))
      }
      delivery = StartDelivery(frame, send: sender) { [weak self] outcome in
        guard let self, let editing = self.editing, editing.operation === self else { return }
        let pane = editing.tab
        switch outcome {
        case .unknown:
          // 后台可能还在受理请求。找回写入任务或放弃本次操作前保留预检任务。
          self.pause()
        case .refused(let error):
          if self.writing { pane.closeRisk = self.priorRisk }
          if error.invalidLease { pane.markDisconnected() }
          self.finish(error: error.localizedDescription)
        case .accepted(let token, let lease):
          if self.writing { self.releaseUpload() }
          self.delivery = nil
          self.job = token
          self.page = 0
          pane.lease = lease
          if self.writing {
            if pane.profile.str("id") == "demo" { pane.sampleChanged = true }
            pane.closeRisk.accepted(job: token)
            pane.timeline.begin(
              self.sql, job: token, profile: pane.profile, database: self.source.shape.database,
              date: Date())
          }
          self.read()
        }
      }
      delivery?.submit()
    } catch { finish(error: error.localizedDescription) }
  }

  private func read(observed: Int = 0) {
    guard !unknown, !job.isEmpty, let editing, editing.operation === self else { return }
    let token = job
    let index = page
    // 与目录读取相同，等待首批数据或结束，不在 SQL 执行期间每 40 ms 空查一次。
    let frame: Object = ["op": "page", "job": token, "page": page, "typed": true,
      "waitMs": 350, "observed": observed]
    (sender ?? RPC.send)(frame) { [weak self] reply in
      guard let self, let editing = self.editing, editing.operation === self,
        self.job == token, self.page == index, !self.unknown
      else { return }
      guard let result = try? reply.get() as? Object, let done = result["done"] as? Bool,
        result["error"] is NSNull || result["error"] is String
      else {
        self.pause()
        return
      }
      let pages = result.num("pages")
      if !self.writing && index < pages {
        self.fields += result.rows
        self.page += 1
      }
      let buffered = !self.writing && self.page < pages
      if let next = LogicalPage.nextRead(done: done, buffered: buffered, advanced: self.page > index,
        total: result.num("total"), idle: 0.04) {
        DispatchQueue.main.asyncAfter(deadline: .now() + next.delay) { [weak self] in
          self?.read(observed: next.observed)
        }
        return
      }
      let pane = editing.tab
      let error = result.str("error")
      let lost = result.flag("sessionLost")
      let unknownOutcome = lost && result.flag("outcomeUnknown")
      if lost { pane.markDisconnected() }
      if self.writing {
        guard
          !error.isEmpty
            || (result["affected"] is NSNumber && result.num("sets") == 1
              && !result.flag("truncated"))
        else {
          self.pause()
          return
        }
        let partial = lost || result.num("affected") != self.expected
        if unknownOutcome {
          pane.timeline.markUnknown(job: token)
        } else {
          pane.timeline.finish(
            job: token, state: !error.isEmpty ? .failed : (partial ? .partial : .success),
            milliseconds: result.num("ms"))
        }
        pane.closeRisk.completed(job: token, page: result, lite: pane.profile.lite)
      }
      defer {
        if self.uploadJob != token { RPC.send(["op": "release", "job": token]) { _ in } }
      }
      self.job = ""
      if !error.isEmpty || result.flag("truncated") || self.cancelled {
        let reason =
          self.cancelled ? L("row.cancelled") : error.isEmpty ? L("row.stale") : displayError(error)
        let text: String
        if !self.writing {
          text = lost ? L("row.notSent") : reason
        } else {
          text = unknownOutcome ? L("query.lostDuring") : L("ui.verify_outcome") + reason
        }
        if self.writing {
          pane.messages.record(job: token, text: text, sql: self.sql, failed: true)
        }
        self.finish(error: text)
        return
      }
      if !self.writing {
        guard !self.recoveringCheck else {
          self.finish(error: L("gridEdit.checkRecovered"))
          return
        }
        let verification = self.source.verification
        guard !lost, verification.matches(self.fields, step: self.verificationStep) else {
          self.finish(error: L("row.stale"))
          return
        }
        self.verificationStep += 1
        self.fields.removeAll()
        if let next = verification.query(self.verificationStep) {
          self.send(next)
        } else if !self.parameters.isEmpty {
          self.prepareUpload(token)
        } else {
          self.writing = true
          self.send(self.sql)
        }
        return
      }
      let affected = result.num("affected")
      let text =
        affected == self.expected
        ? L("row.affected", ["n": String(affected)])
        : L("row.partial", ["expected": String(self.expected), "n": String(affected)])
      pane.messages.record(job: token, text: text, sql: self.sql, failed: affected != self.expected)
      if affected == 0 {
        self.finish(error: L("gridEdit.conflict"))
        return
      }
      self.finish(error: nil)
      editing.acknowledged(
        self.source, destination: self.destination, message: text,
        affected: affected, expected: self.expected, kind: self.kind)
    }
  }

  private func pause() {
    guard let editing else { return }
    if !writing { recoveringCheck = true }
    unknown = true
    let pane = editing.tab
    if writing { pane.timeline.markUnknown(job: job) }
    pane.pendingStart = false
    pane.running = false
    pane.checkStatus.isHidden = false
    pane.checkStatus.isEnabled = true
    editing.note(L("query.receiptMissing"), problem: true)
    pane.layoutRegions()
    pane.workspace?.updateRun()
  }

  func check() {
    guard unknown, let editing else { return }
    unknown = false
    let tab = editing.tab
    tab.running = true
    tab.pendingStart = true
    tab.checkStatus.isHidden = true
    tab.workspace?.updateRun()
    editing.note(L("query.readStatus"))
    if let delivery { delivery.check() } else { read() }
  }

  private func finish(error: String?) {
    releaseUpload()
    guard let editing, editing.operation === self else { return }
    editing.operation = nil
    let tab = editing.tab
    tab.pendingStart = false
    tab.running = false
    tab.checkStatus.isHidden = true
    if let error {
      if editing.draft != nil { editing.needsManualSave = true }
      editing.note(error, problem: true)
      if let draft = editing.draft, draft.row < editing.table.numberOfRows {
        editing.table.selectRowIndexes([draft.row], byExtendingSelection: false)
      }
    }
    tab.workspace?.updateRun()
    tab.layoutRegions()
  }
}
