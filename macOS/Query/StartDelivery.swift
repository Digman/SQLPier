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

  private let send: Sender?
  private let duringTermination: Bool
  private let lookup: Object
  private let respond: (Outcome) -> Void
  private var initial: RPC.Prepared?
  private var ticket = 0
  private(set) var missing = false

  init(_ packet: RPC.Prepared, send: Sender? = nil, duringTermination: Bool = false,
       respond: @escaping (Outcome) -> Void) {
    self.duringTermination = duringTermination
    initial = packet
    let request = packet.request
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
    issue(request)
  }

  func check() {
    guard missing else { return }
    missing = false
    issue()
  }

  private func issue(_ packet: RPC.Prepared? = nil) {
    let first = packet != nil
    ticket += 1
    let current = ticket
    let reply: (Result<Any, Error>) -> Void = { [weak self] result in
      guard let self, self.ticket == current else { return }
      self.ticket += 1
      if case .success(let reply as Object) = result {
        let job = reply.str("job")
        let lease = reply.str("lease")
        let expected = self.lookup.str("lease")
        if !job.isEmpty, !lease.isEmpty, expected.isEmpty || expected == lease {
          self.respond(.accepted(job: job, lease: lease))
          return
        }
      }
      if first {
        if case .failure(let error as PierError) = result, error.serverReply {
          self.respond(.refused(error))
        } else {
          self.issue()
        }
      } else {
        self.missing = true
        self.respond(.unknown)
      }
    }
    if let packet, send == nil {
      packet.send(duringTermination: duringTermination, reply)
    } else {
      let deliver = send ?? (duringTermination ? RPC.catalog : RPC.send)
      deliver(packet?.request ?? lookup, reply)
    }
  }
}
