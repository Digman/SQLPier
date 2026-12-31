import XCTest
@testable import SQLPier

final class MCPActivityTests: XCTestCase {
  typealias Row = MCPActivityRow

  func testAuditCursorKeepsDisplayedTimeRangeAcrossMidnight() throws {
    let audit = MCPAudit()
    audit.period.selectItem(at: QueryHistoryFilter.Period.today.rawValue)
    let day = Calendar.current.startOfDay(for: Date())
    let tomorrow = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: day))
    func request(_ now: Date) -> Object {
      audit.request(search: "", status: nil, names: [:], now: now)
    }
    let first = request(tomorrow.addingTimeInterval(-1))
    XCTAssertEqual(first.strictInt("since"), Int(day.timeIntervalSince1970))
    let reply: Object = ["rows": [["id": 51]], "nextBefore": 51, "degraded": false]
    _ = try audit.finish(.success(reply))
    // A refresh started after midnight may be discarded when the user selects a row.
    XCTAssertEqual(request(tomorrow).strictInt("since"), Int(tomorrow.timeIntervalSince1970))
    audit.discard()
    audit.next.performClick(nil)
    let following = request(tomorrow)
    XCTAssertEqual(following.strictInt("before"), 51)
    XCTAssertEqual(following.strictInt("since"), first.strictInt("since"))
    _ = try audit.finish(.success(reply))
    audit.reset()
    let refreshed = request(tomorrow)
    XCTAssertNil(refreshed["before"])
    XCTAssertEqual(refreshed.strictInt("since"), Int(tomorrow.timeIntervalSince1970))
  }

  func testAgeAndDurationDoNotSubstituteForEachOther() {
    var value: Object = ["action": "run_query", "done": true, "error": false, "age": 109]
    let legacy = Row(value, audit: false)
    XCTAssertEqual(legacy.status, .success)
    XCTAssertEqual(legacy.text(.duration, names: [:]), "—")
    XCTAssertEqual(legacy.number(.started), -109)
    XCTAssertNil(legacy.time)
    value["elapsedMs"] = 15
    let completed = Row(value, audit: false)
    XCTAssertEqual(completed.text(.duration, names: [:]), "15 ms")
    XCTAssertEqual(completed.age, 109)
    value["done"] = false
    value["elapsedMs"] = 0
    let running = Row(value, audit: false)
    XCTAssertEqual(running.status, .running)
    XCTAssertEqual(running.text(.duration, names: [:]), "< 1 ms")
    value["elapsedMs"] = true
    XCTAssertNil(Row(value, audit: false).elapsed)
    XCTAssertEqual(Row([:], audit: false).status, .unknown)
  }

  func testLostOperationReceiptIsNotAConfirmedFailure() {
    for action in ["execute_sql", "kill_query"] {
      var row: Object = ["action": action, "done": true, "error": true]
      let failed = Row(row, audit: false)
      XCTAssertEqual(failed.status, .failed)
      row["outcomeUnknown"] = true
      let unknown = Row(row, audit: false)
      XCTAssertEqual(unknown.status, .unknown)
      XCTAssertEqual(unknown.operation, failed.operation)
    }
  }

  func testAuditOutcomeIsNotInferredFromNearbyTasks() {
    for (code, outcome) in [("committed", Row.Status.committed), ("rolled_back", .rolledBack),
                            ("unknown", .unknown), ("rejected", .rejected)] {
      let event = Row(["action": "transaction_" + code, "ok": code == "committed", "time": 123], audit: true)
      XCTAssertEqual(event.status, outcome)
      XCTAssertEqual(event.time, 123)
      XCTAssertNil(event.age)
      XCTAssertNil(event.elapsed)
      let task = Row(["action": "execute_sql", "transaction": code == "rejected" ? "not_started" : code,
                      "done": true, "error": code != "committed"], audit: false)
      XCTAssertEqual(task.status, outcome)
    }
    XCTAssertEqual(Row(["action": "preview_transaction", "ok": true], audit: true).status, .preview)
    XCTAssertEqual(Row(["action": "preview_kill_query", "ok": false], audit: true).status, .failed)
    XCTAssertEqual(Row(["action": "new_tool", "ok": true], audit: true).operation, "new_tool")
  }

  func testPersistentAuditDistinguishesZeroUnknownAndAccepted() {
    let accepted = Row(["action": "start_query", "ok": true, "status": "accepted", "client": "daffabb9",
                        "source": "http", "elapsedMs": 0, "affectedRows": NSNull()], audit: true)
    XCTAssertEqual(accepted.status, .accepted)
    XCTAssertEqual(accepted.text(.duration, names: [:]), "< 1 ms")
    XCTAssertEqual(accepted.text(.source, names: [:]), "HTTP")
    XCTAssertEqual(Row(["source": "cli"], audit: true).text(.source, names: [:]), "CLI")
    XCTAssertEqual(accepted.text(.client, names: [:]), "daffabb9")
    XCTAssertEqual(accepted.text(.affected, names: [:]), "—")
    let rolled = Row(["status": "rolled_back", "ok": false, "affectedRows": 0], audit: true)
    XCTAssertEqual(rolled.status, .rolledBack)
    XCTAssertEqual(rolled.text(.affected, names: [:]), "0")
    XCTAssertEqual(rolled.text(.client, names: [:]), "—")
    for state in ["unknown", "future_status"] {
      let row = Row(["status": state, "ok": true, "affectedRows": false], audit: true)
      XCTAssertEqual(row.status, .unknown)
      XCTAssertNil(row.number(.affected))
    }
  }

  func testNamesDistinguishDuplicateFavoritesWithoutUsingHostOrCredentials() {
    let names = Row.connectionNames([
      ["id": "11111111-one", "name": "Users", "host": "private.invalid", "user": "admin"],
      ["id": "22222222-two", "name": "Users"], ["id": "3", "name": "Reports"],
    ])
    XCTAssertEqual(names["11111111-one"], "Users · 11111111")
    XCTAssertEqual(names["22222222-two"], "Users · 22222222")
    XCTAssertEqual(names["3"], "Reports")
    let missing = Row(["connection": "removed"], audit: true)
    XCTAssertEqual(missing.text(.connection, names: names), "removed")
  }
}
