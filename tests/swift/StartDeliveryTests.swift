import XCTest

@testable import SQLPier

final class StartDeliveryTests: XCTestCase {
  private let request: Object = [
    "op": "start", "id": "db", "session": "tab", "lease": "lease", "confirmed": true,
    "sql": "BEGIN", "requestID": UUID().uuidString,
  ]

  func testPolicyRejectionKeepsLegacyFallbackAndNeverEchoesSQL() {
    for reason in ["", "future_reason", "function"] {
      let response: Object = [
        "ok": false, "code": "read_policy", "error": "private SQL", "position": 15, "reason": reason,
      ]
      XCTAssertThrowsError(try RPC.checkedReply(response)) { error in
        guard let failure = error as? PierError else { return XCTFail("Missing policy error") }
        XCTAssertTrue(failure.policy && failure.serverReply)
        XCTAssertFalse(failure.message.contains("private SQL"))
        if reason != "function" {
          XCTAssertEqual(failure.message, L("error.policy"))
        } else if L("error.policy.function") != "error.policy.function" {
          XCTAssertTrue(failure.message.contains("15"))
        }
      }
    }
  }

  func testTransportClassifiesRefusalAndUnknownOutcome() {
    for (code, refused) in [("busy", true), ("outcome_unknown", false)] {
      XCTAssertThrowsError(try RPC.checkedReply(["ok": false, "code": code, "error": "fixture"])) {
        XCTAssertEqual(($0 as? PierError)?.serverReply, refused)
      }
    }
    let reason = "后台连接中断，未收到完整响应"
    let error = RPC.transportError(Data("Error: \(reason)\n".utf8))
    XCTAssertEqual(error.message, reason)
    XCTAssertFalse(error.serverReply)
    XCTAssertEqual(serviceKeys[error.message], "server.frame")
    XCTAssertEqual(serviceKeys["后台响应超过大小限制"], "server.replyLarge")
  }

  func testOnlyDefinitiveLeaseRefusalsInvalidateASession() {
    for error in ["Session expired. Verify prior changes and open a new query tab.",
                  "Session changed. Open a new query tab."] {
      XCTAssertTrue(PierError(error, serverReply: true).invalidLease)
      XCTAssertFalse(PierError(error).invalidLease)
    }
    for error in ["结果已过期，请重新执行", "服务未运行", "Request receipt unavailable",
                  "Database changed. Verify the current database and open a new tab."] {
      XCTAssertFalse(PierError(error, serverReply: true).invalidLease)
    }
  }

  func testFailureAfterSendOnlyReadsReceipt() throws {
    var sent = [Object]()
    var replies = [(Result<Any, Error>) -> Void]()
    var recovered = false
    var unknown = 0
    let delivery = StartDelivery(
      try RPC.Prepared(request),
      send: {
        sent.append($0)
        replies.append($1)
      },
      respond: { result in
        switch result {
        case .accepted(let job, let lease):
          XCTAssertEqual(job, "token")
          XCTAssertEqual(lease, "lease")
          recovered = true
        case .unknown: unknown += 1
        case .refused: XCTFail("Lost acknowledgement is not a rejection")
        }
      }
    )
    delivery.submit()
    delivery.submit()
    XCTAssertEqual(sent.count, 1)
    replies[0](.failure(PierError("dropped")))
    XCTAssertEqual(sent.map { $0.str("op") }, ["start", "receipt"])
    XCTAssertNil(sent[1]["sql"])
    XCTAssertNil(sent[1]["confirmed"])
    for name in ["id", "session", "lease", "requestID"] {
      XCTAssertEqual(sent[1].str(name), request.str(name))
    }
    replies[0](.success(["job": "old", "lease": "lease"]))
    XCTAssertFalse(recovered)
    replies[1](.failure(PierError("old service", serverReply: true)))
    XCTAssertEqual(unknown, 1)
    XCTAssertTrue(delivery.missing)
    delivery.submit()
    delivery.check()
    delivery.check()
    XCTAssertEqual(sent.count, 3)
    replies[2](.success(["job": "wrong", "lease": "other"]))
    XCTAssertFalse(recovered)
    XCTAssertTrue(delivery.missing)
    XCTAssertEqual(unknown, 2)
    delivery.check()
    replies[3](.success(["job": "token", "lease": "lease"]))
    XCTAssertTrue(recovered)
    XCTAssertFalse(delivery.missing)
    delivery.check()
    delivery.submit()
    XCTAssertEqual(sent.map { $0.str("op") }, ["start", "receipt", "receipt", "receipt"])
  }

  func testDefiniteRefusalDoesNotLookUpOrRetry() throws {
    var count = 0
    let delivery = StartDelivery(
      try RPC.Prepared(request),
      send: { _, reply in
        count += 1
        reply(.failure(PierError("rejected", policy: true, serverReply: true)))
      },
      respond: { result in
        guard case .refused(let error) = result else { return XCTFail("Expected rejection") }
        XCTAssertTrue(error.policy)
      }
    )
    delivery.submit()
    delivery.check()
    XCTAssertEqual(count, 1)
  }

  func testMalformedAcknowledgementRecoversFirstLease() throws {
    var first = request
    first["lease"] = ""
    var operations = [String]()
    let delivery = StartDelivery(
      try RPC.Prepared(first),
      send: { message, reply in
        operations.append(message.str("op"))
        if message.str("op") == "start" {
          reply(.success(["job": "orphan"]))
        } else {
          reply(.success(["job": "original", "lease": "new"]))
        }
      },
      respond: { outcome in
        guard case .accepted(let job, let lease) = outcome else { return XCTFail("No recovery") }
        XCTAssertEqual(job, "original")
        XCTAssertEqual(lease, "new")
      }
    )
    delivery.submit()
    XCTAssertEqual(operations, ["start", "receipt"])
  }
}
