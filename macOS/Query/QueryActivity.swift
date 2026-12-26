import AppKit

/// 一次停止意图绑定一次提交。取消回执只表示已受理，最终状态由原任务的 page 确认。
final class QueryStop {
  var job: String?
  var waiting = false
  var failure: String?
}

extension QueryPane {
  var stoppingQuery: Bool { stopRequest != nil }
  var stopNotice: String? {
    if let previewStop { return L(previewStop.waiting ? "query.waitingStop" : "query.stopping") }
    guard let request = stopRequest, running else { return nil }
    if statusUnknown { return L("query.stopUnknown") }
    if let failure = request.failure { return failure }
    if !request.waiting { return L("query.stopping") }
    return L(request.job == nil ? "query.waitingJob" : "query.waitingStop")
  }

  func stop() {
    guard canStop else { return }
    if filterRead != nil { cancelFilterRead(); return }
    if let action = gridEditing.operation { action.stop(); return }
    if let rowCheck {
      pendingCancel = true
      rowCheck.cancel()
      workspace?.updateRun()
      return
    }
    if previewLoading && mode == "classic.table_data" { stopTableRead(); return }
    let request = QueryStop()
    stopRequest = request
    showStopProgress()
    if !pendingStart { sendStopIfNeeded() }
    indicateWait(for: request)
  }

  func indicateWait(for request: QueryStop) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak request] in
      guard let self, let request, self.stopRequest === request || self.previewStop === request,
        request.failure == nil else { return }
      request.waiting = true
      self.showStopProgress()
    }
  }

  func showStopProgress() {
    if let text = stopNotice, previewStop == nil {
      summary.stringValue = text
      summary.toolTip = text
      summary.textColor = statusUnknown || stopRequest?.failure != nil ? .systemOrange : Design.muted
    }
    updateTabIcon()
    workspace?.updateRun()
  }

  func sendStopIfNeeded() {
    guard running, !pendingStart, !job.isEmpty, let request = stopRequest, request.job == nil else { return }
    let token = job
    request.job = token
    if request.waiting { showStopProgress() }
    #if SQLPIER_UI_TESTS
      let send = sendCancellation
    #else
      let send = RPC.send
    #endif
    send(["op": "cancel", "job": token]) { [weak self, weak request] reply in
      guard let self, let request, self.stopRequest === request, self.job == token,
        self.running, !self.closedSession else { return }
      switch reply {
      case .success(let value) where value as? Bool == true: break
      case .success:
        request.failure = L("query.stopFailed", ["reason": L("ui.invalid_result")])
      case .failure(let error):
        request.failure = L("query.stopFailed", ["reason": error.localizedDescription])
      }
      self.showStopProgress()
      // 有长轮询时由任务终态唤醒；没有在途读时立即回读，并使旧的延迟轮询失效。
      if !self.pageLoading { self.reloadPage() }
    }
  }
}
