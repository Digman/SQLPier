import Foundation

/// One submission per instance. Only a matching receipt may recover a missing
/// acknowledgement. A missing receipt says nothing about the server outcome.
final class StartDelivery {
  typealias Sender = (Object, @escaping (Result<Any, Error>) -> Void) -> Void
  enum Outcome {
    case accepted(job: String, lease: String)
    case refused(PierError)
    case unknown
  }

  private let send: Sender
  private let lookup: Object
  private let respond: (Outcome) -> Void
  private var initial: Object?
  private var ticket = 0
  private(set) var missing = false
  private(set) var logicalPages = false

  init(_ request: Object, send: @escaping Sender = RPC.send, respond: @escaping (Outcome) -> Void) {
    initial = request
    lookup = [
      "op": "receipt", "id": request.str("id"), "session": request.str("session"),
      "lease": request.str("lease"), "requestID": request.str("requestID"),
    ]
    self.send = send
    self.respond = respond
  }

  func submit() {
    guard let request = initial else { return }
    initial = nil
    issue(request, first: true)
  }

  func check() {
    guard missing else { return }
    missing = false
    issue(lookup, first: false)
  }

  private func issue(_ request: Object, first: Bool) {
    ticket += 1
    let current = ticket
    send(request) { [weak self] result in
      guard let self, self.ticket == current else { return }
      self.ticket += 1
      if case .success(let reply as Object) = result {
        let job = reply.str("job")
        let lease = reply.str("lease")
        let expected = self.lookup.str("lease")
        if !job.isEmpty, !lease.isEmpty, expected.isEmpty || expected == lease {
          self.logicalPages = reply.num("resultPage") == 1
          self.respond(.accepted(job: job, lease: lease))
          return
        }
      }
      if first {
        if case .failure(let error as PierError) = result, error.serverReply {
          self.respond(.refused(error))
        } else {
          self.issue(self.lookup, first: false)
        }
      } else {
        self.missing = true
        self.respond(.unknown)
      }
    }
  }
}
