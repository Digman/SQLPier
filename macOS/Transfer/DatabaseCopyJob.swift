import Foundation

/// One reviewed snapshot and one possible write. Reconnection can read the
/// original admission, but can never submit another job or rebuild a table.
final class DatabaseCopyJob {
  enum Phase: String {
    case idle, planning, ready, running, cancelled, failed, finished, unknown, missing
    case cleaning, cleanupPending
  }
  private let send: CatalogReader.Sender
  private var token = ""
  private var detailID = 0
  private var stopPending = false
  private var previewError = ""
  private(set) var requestID = ""
  private(set) var phase = Phase.idle
  private(set) var cancelling = false
  private(set) var status = Object()
  private(set) var items = [Object]()
  private(set) var error = ""
  var onChange: (() -> Void)?
  var busy: Bool { phase == .planning || phase == .running || phase == .cleaning }
  var needsReview: Bool { phase == .missing || phase == .unknown || phase == .cleanupPending }
  var canStart: Bool { phase == .ready && status.flag("actionable") && requestID.isEmpty && !cancelling }

  init(send: @escaping CatalogReader.Sender = RPC.catalog) { self.send = send }

  func preview(_ spec: Object) {
    guard phase == .idle else { return }
    phase = .planning
    onChange?()
    send(["op": "copyPlan", "spec": spec]) { [self] result in
      do {
        guard let data = try result.get() as? Object, UUID(uuidString: data.str("job")) != nil else {
          throw PierError(L("ui.invalid_result"))
        }
        token = data.str("job")
        if cancelling { sendStop() }
        read()
      } catch { failed(error) }
    }
  }

  func start(rebuild: Bool) {
    guard canStart, status.strictFlag("destructive") == rebuild else { return }
    requestID = UUID().uuidString
    phase = .running
    detailID += 1
    onChange?()
    send(["op": "copyStart", "job": token, "requestID": requestID,
      "confirmed": true, "rebuild": rebuild]) { [self] result in
      do {
        guard let data = try result.get() as? Object, data.str("job") == token else {
          throw PierError(L("ui.invalid_result"))
        }
        read()
      } catch {
        failed(error, rejected: (error as? PierError)?.serverReply == true)
      }
    }
  }

  func checkReceipt() {
    guard phase == .missing else { return }
    error = ""
    phase = .running
    onChange?()
    read(receipt: true)
  }

  private func read(offset: Int = 0, receipt: Bool = false) {
    var frame: Object = ["op": receipt ? "copyReceipt" : "copyStatus", "job": token, "offset": offset]
    if receipt { frame["requestID"] = requestID }
    send(frame) { [self] response in
      do {
        guard let page = try response.get() as? Object, let next = Phase(rawValue: page.str("phase")),
          next != .idle, next != .missing, next != .cleaning, next != .cleanupPending,
          page.strictInt("offset") == offset,
          let total = page.strictInt("total"), total >= offset,
          let chunk = page["items"] as? [Object], chunk.count == min(200, total - offset),
          chunk.allSatisfy(Self.validItem),
          page.strictFlag("destructive") != nil, page.strictFlag("actionable") != nil,
          requestID.isEmpty ? ![.running, .finished, .unknown].contains(next) : ![.ready, .planning].contains(next)
        else { throw PierError(L("ui.invalid_result")) }
        status = page
        if next == .planning || next == .running {
          if next == .running, items.count == total {
            items.replaceSubrange(offset..<(offset + chunk.count), with: chunk)
          }
          onChange?()
          let current = page.num("current")
          let start = current < total && current >= 0 ? current / 200 * 200 : 0
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.read(offset: start) }
          return
        }
        if offset != 0 && phase == .running && pending.isEmpty {
          read()
          return
        }
        if offset == 0 { pending.removeAll(keepingCapacity: true) }
        guard pending.count == offset else { throw PierError(L("ui.invalid_result")) }
        pending.append(contentsOf: chunk)
        if pending.count < total {
          read(offset: pending.count)
          return
        }
        guard page.flag("destructive") == pending.contains(where: { $0.str("action") == "rebuild" }),
          page.flag("actionable") == pending.contains(where: { $0.str("action") != "skip" })
        else { throw PierError(L("ui.invalid_result")) }
        items = pending
        pending = []
        phase = next == .ready && cancelling ? .cancelled : next
        error = Self.issue(page.str("error"))
        onChange?()
      } catch { failed(error) }
    }
  }

  private var pending = [Object]()

  private static func validItem(_ item: Object) -> Bool {
    ["from", "to", "table"].allSatisfy { CatalogDirectory.validName(item.str($0)) }
      && ["create", "merge", "skip", "rebuild"].contains(item.str("action"))
      && CopyConflict(rawValue: item.str("conflict")) != nil
      && item.strictFlag("createDatabase") != nil && item["report"] is Object
  }

  func detail(_ index: Int, _ apply: @escaping (String) -> Void) {
    guard !busy, items.indices.contains(index) else { return }
    detailID += 1
    let ticket = detailID
    send(["op": "copyStatus", "job": token, "detail": index]) { [weak self] result in
      guard let self, ticket == detailID else { return }
      do {
        guard let response = try result.get() as? Object, let sql = response["sql"] as? String else {
          throw PierError(L("ui.invalid_result"))
        }
        apply(sql)
      } catch { apply(error.localizedDescription) }
    }
  }

  func stop() {
    guard busy, !cancelling else { return }
    error = ""
    cancelling = true
    onChange?()
    if !token.isEmpty { sendStop() }
  }

  private func sendStop() {
    stopPending = true
    send(["op": "copyCancel", "job": token]) { [self] result in
      stopPending = false
      if phase == .cleaning {
        guard Self.acknowledged(result) else { cleanupUnconfirmed(); return }
        checkStopped(until: .now() + 5)
        return
      }
      guard case .failure(let failure) = result else { return }
      // The write reply can go missing first. Allow another stop if its
      // receipt later shows a running job, preserving the lost-reply message.
      cancelling = false
      guard busy else { return }
      error = failure.localizedDescription
      onChange?()
    }
  }

  private static func acknowledged(_ result: Result<Any, Error>) -> Bool {
    guard let value = try? result.get() else { return false }
    return ["ok": value].strictFlag("ok") == true
  }

  // Only a preflight can be cancelled this way. Once submitted, recovery
  // must use the original write receipt, even if the start reply was lost.
  func retryCleanup() {
    guard phase == .cleanupPending, requestID.isEmpty else { return }
    beginCleanup()
  }

  private func beginCleanup() {
    phase = .cleaning
    let alreadyStopping = cancelling
    cancelling = true
    error = ""
    onChange?()
    guard !stopPending else { return }
    if alreadyStopping { checkStopped(until: .now() + 5) } else { sendStop() }
  }

  private func checkStopped(until deadline: DispatchTime) {
    guard DispatchTime.now() < deadline else { cleanupUnconfirmed(); return }
    send(["op": "copyStatus", "job": token, "offset": 0]) { [self] response in
      guard let page = try? response.get() as? Object else { cleanupUnconfirmed(); return }
      switch page.str("phase") {
      case "planning":
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in checkStopped(until: deadline) }
      case "cancelled", "failed", "ready":
        send(["op": "copyRelease", "job": token]) { [self] result in
          guard Self.acknowledged(result) else { cleanupUnconfirmed(); return }
          token = ""
          cancelling = false
          phase = .failed
          error = previewError
          onChange?()
        }
      default: cleanupUnconfirmed()
      }
    }
  }

  private func cleanupUnconfirmed() {
    cancelling = false
    phase = .cleanupPending
    error = L("copy.cleanupPending") + " " + token
    onChange?()
  }

  func close() {
    onChange = nil
    detailID += 1
    guard !busy, !token.isEmpty, phase != .missing, phase != .cleanupPending else { return }
    send(["op": "copyRelease", "job": token]) { _ in }
    token = ""
  }

  static func issue(_ code: String) -> String {
    if code.hasPrefix("copy.server:") {
      return L("copy.server", ["code": String(code.dropFirst("copy.server:".count))])
    }
    return code.hasPrefix("copy.") ? L(code) : code
  }

  private func failed(_ failure: Error, rejected: Bool = false) {
    pending = []
    let key = (failure as? PierError)?.message ?? ""
    error = key.hasPrefix("copy.") ? Self.issue(key) : failure.localizedDescription
    if requestID.isEmpty && !token.isEmpty {
      previewError = error
      beginCleanup()
      return
    }
    phase = requestID.isEmpty || rejected ? .failed : .missing
    onChange?()
  }
}
