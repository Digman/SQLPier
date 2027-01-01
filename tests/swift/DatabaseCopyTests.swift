import XCTest

@testable import SQLPier

final class DatabaseCopyTests: XCTestCase {
  let source: Object = ["id": "saved", "workspaceID": "one", "revision": 7, "readonly": true]
  let target: Object = ["id": "saved", "workspaceID": "two", "revision": 5]

  func testComplementSelectionAndPolicyPreserveExactNames() throws {
    let mapping = CopyMapping("alpha")
    let split = "a\u{301}", combined = "\u{e1}"
    mapping.selectAll(true)
    XCTAssertTrue(mapping.included)
    XCTAssertNil(mapping.selectedCount)
    XCTAssertFalse(mapping.reconcile([split, combined, "third"]))
    mapping.set(split, false)
    XCTAssertFalse(mapping.contains(split))
    XCTAssertTrue(mapping.contains(combined))
    XCTAssertTrue(mapping.partial)
    XCTAssertEqual(mapping.selectedCount, 2)
    mapping.setPolicy(.update, for: combined)
    mapping.setPolicy(.stop, for: split)
    let fields = try mapping.request(merge: true)
    XCTAssertNil(fields["tables"])
    XCTAssertEqual(fields["except"] as? [String], [split])
    XCTAssertEqual(fields["conflicts"] as? [String: String], [combined: "update"])
    mapping.invert()
    XCTAssertEqual(mapping.selectedCount, 1)
    XCTAssertEqual(try mapping.request(merge: true)["tables"] as? [String], [split])
    XCTAssertNil(try mapping.request(merge: false)["conflicts"])
    mapping.selectAll(true)
    XCTAssertThrowsError(try mapping.request(merge: true))
    mapping.setPolicy(nil, for: combined)
    XCTAssertNil(mapping.policy(combined))
    XCTAssertEqual(try mapping.request(merge: true)["conflicts"] as? [String: String], [split: "stop"])
    mapping.selectAll(false)
    XCTAssertFalse(mapping.included)
    XCTAssertThrowsError(try mapping.request(merge: true))
  }

  func testRefreshReconcilesSelectionsOnlyAgainstTheFullDirectory() throws {
    let mapping = CopyMapping("orders")
    let names = (0...500).map { "t\($0)" } + ["e\u{301}", "é"]
    mapping.selectAll(true)
    XCTAssertFalse(mapping.reconcile(names))
    mapping.set("e\u{301}", false)
    mapping.setPolicy(.update, for: "e\u{301}")
    mapping.setPolicy(.stop, for: "é")
    XCTAssertFalse(mapping.reconcile(["t500", "é"]))
    XCTAssertEqual(mapping.selectedCount, 2)
    XCTAssertNil(mapping.policy("e\u{301}"))
    XCTAssertEqual(try mapping.request(merge: true)["except"] as? [String], [])
    XCTAssertEqual(try mapping.request(merge: true)["conflicts"] as? [String: String], ["é": "stop"])
    mapping.set("t500", false)
    mapping.invert()
    XCTAssertTrue(mapping.reconcile(["renamed", "é"]))
    XCTAssertFalse(mapping.included)
    XCTAssertEqual(mapping.selectedCount, 0)
  }

  func testMultipleDatabasesUseWorkspaceBindings() throws {
    let a = CopyMapping("a"), b = CopyMapping("b"), c = CopyMapping("c")
    a.selectAll(true)
    b.set("one", true)
    b.set("two", true)
    b.setPolicy(.update, for: "two")
    let options = CopyOptions(mode: .data, create: true)
    let frame = try options.spec(source: source, target: target, mappings: [a, b, c])
    XCTAssertEqual((frame["source"] as? Object)?.str("id"), "one")
    XCTAssertEqual((frame["target"] as? Object)?.num("revision"), 5)
    XCTAssertFalse(frame.flag("create"))
    XCTAssertEqual(frame.str("conflict"), "skip")
    let selected = try XCTUnwrap(frame["mappings"] as? [Object])
    XCTAssertEqual(selected.count, 2)
    XCTAssertEqual(selected[1]["tables"] as? [String], ["one", "two"])
    XCTAssertEqual(selected[1]["conflicts"] as? [String: String], ["two": "update"])
    XCTAssertThrowsError(try options.spec(source: source, target: source, mappings: [a]))
    XCTAssertThrowsError(try options.spec(source: source, target: ["id": "demo"], mappings: [a]))
    XCTAssertThrowsError(try options.spec(source: target, target: target, mappings: [a]))
    XCTAssertThrowsError(try options.spec(source: source, target: target, mappings: [c]))
    b.target = "a"
    XCTAssertThrowsError(try options.spec(source: source, target: target, mappings: [a, b]))
    a.target = "other"
    XCTAssertNoThrow(try options.spec(source: target, target: target, mappings: [a]))
    b.target = "bad\n"
    XCTAssertThrowsError(try options.spec(source: source, target: target, mappings: [b]))
  }

  private let token = UUID().uuidString
  private var requests = [Object]()
  private var replies = [(Result<Any, Error>) -> Void]()
  private func capture(_ frame: Object, reply: @escaping (Result<Any, Error>) -> Void) {
    requests.append(frame)
    replies.append(reply)
  }
  private var ops: [String] { requests.map { $0.str("op") } }

  private func page(_ phase: String, action: String = "merge", offset: Int = 0, total: Int = 1) -> Object {
    let items: [Object] = (offset..<min(offset + 200, total)).map { n in
      ["from": "src", "to": "dest", "table": "t\(n)", "action": action, "conflict": "skip",
        "createDatabase": false, "report": ["done": phase == "finished"]]
    }
    return ["phase": phase, "total": total, "offset": offset, "items": items,
      "actionable": action != "skip" && total > 0, "destructive": action == "rebuild"]
  }

  private func preview() -> DatabaseCopyJob {
    let job = DatabaseCopyJob(send: capture)
    job.preview([:])
    job.preview([:])
    replies.removeFirst()(.success(["job": token]))
    return job
  }

  func testOnlyStartAfterAllPagesAndDestructiveConfirmation() {
    let job = preview()
    replies.removeFirst()(.success(page("ready", action: "rebuild", total: 201)))
    XCTAssertFalse(job.canStart)
    XCTAssertEqual(requests.last?.num("offset"), 200)
    replies.removeFirst()(.success(page("ready", action: "rebuild", offset: 200, total: 201)))
    XCTAssertEqual(job.items.last?.str("table"), "t200")
    XCTAssertTrue(job.canStart)
    job.start(rebuild: false)
    XCTAssertTrue(job.canStart)
    job.start(rebuild: true)
    job.start(rebuild: true)
    XCTAssertEqual(ops, ["copyPlan", "copyStatus", "copyStatus", "copyStart"])
    XCTAssertEqual(requests.last?.flag("confirmed"), true)
    replies.removeFirst()(.failure(PierError("copy.changed", serverReply: true)))
    XCTAssertEqual(job.phase, .failed)
    XCTAssertFalse(job.canStart)
    job.close()
    XCTAssertEqual(ops.last, "copyRelease")
  }

  func testMissingWriteReplyChecksReceiptOnceWithoutReplay() {
    let job = preview()
    replies.removeFirst()(.success(page("ready")))
    job.start(rebuild: false)
    let accepted = job.requestID
    XCTAssertNotNil(UUID(uuidString: accepted))
    replies.removeFirst()(.failure(PierError("offline")))
    XCTAssertEqual(job.phase, .missing)
    job.start(rebuild: false)
    job.checkReceipt()
    job.checkReceipt()
    XCTAssertEqual(requests.last?.str("requestID"), accepted)
    XCTAssertEqual(requests.last?.str("job"), token)
    replies.removeFirst()(.success(page("finished")))
    XCTAssertEqual(job.phase, .finished)
    XCTAssertFalse(job.canStart)
    job.close()
    XCTAssertEqual(ops, ["copyPlan", "copyStatus", "copyStart", "copyReceipt", "copyRelease"])
  }

  func testLostPreviewStatusStopsBeforeRelease() {
    let job = preview()
    replies.removeFirst()(.failure(PierError("offline")))
    guard ops.last == "copyCancel" else { return XCTFail("Lost the live preview") }
    XCTAssertTrue(job.busy)
    job.stop()
    replies.removeFirst()(.success(true))
    XCTAssertEqual(ops.last, "copyStatus")
    replies.removeFirst()(.success(page("cancelled", total: 0)))
    XCTAssertEqual(ops.last, "copyRelease")
    replies.removeFirst()(.success(true))
    XCTAssertEqual(job.phase, .failed)
    XCTAssertTrue(job.error.contains("offline"))
    XCTAssertFalse(job.busy)
    job.close()
    XCTAssertEqual(ops, ["copyPlan", "copyStatus", "copyCancel", "copyStatus", "copyRelease"])
    XCTAssertTrue(requests.dropFirst().allSatisfy { $0.str("job") == token })
  }

  func testUncertainWriteOrInvalidPreviewNeverEnablesStart() {
    let bad = preview()
    var incomplete = page("ready", action: "rebuild")
    incomplete["destructive"] = false
    replies.removeFirst()(.success(incomplete))
    XCTAssertEqual(ops.last, "copyCancel")
    replies.removeFirst()(.success(true))
    replies.removeFirst()(.success(page("cancelled")))
    replies.removeFirst()(.success(true))
    XCTAssertEqual(bad.phase, .failed)
    XCTAssertFalse(bad.canStart)
    let job = preview()
    replies.removeFirst()(.success(page("ready")))
    job.start(rebuild: false)
    replies.removeFirst()(.success(["job": token]))
    replies.removeFirst()(.success(page("unknown")))
    XCTAssertEqual(job.phase, .unknown)
    job.start(rebuild: false)
    job.checkReceipt()
    XCTAssertEqual(ops.filter { $0 == "copyStart" }.count, 1)
    XCTAssertFalse(ops.contains("copyReceipt"))
  }

  func testUnconfirmedPreviewCleanupKeepsOriginalJob() {
    let job = preview()
    job.stop()
    replies.removeFirst()(.failure(PierError("status lost")))
    XCTAssertEqual(ops, ["copyPlan", "copyStatus", "copyCancel"])
    replies.removeFirst()(.failure(PierError("cancel lost")))
    XCTAssertEqual(job.phase, .cleanupPending)
    XCTAssertTrue(job.error.contains(token))
    for response: Result<Any, Error> in [.failure(PierError("copy.busy")), .failure(PierError("release lost")), .success(false)] {
      job.retryCleanup()
      job.retryCleanup()
      replies.removeFirst()(.success(true))
      replies.removeFirst()(.success(page("cancelled")))
      XCTAssertEqual(ops.last, "copyRelease")
      replies.removeFirst()(response)
      XCTAssertEqual(job.phase, .cleanupPending)
      XCTAssertTrue(job.error.contains(token))
      job.start(rebuild: false)
      XCTAssertFalse(job.canStart)
    }
    job.retryCleanup()
    replies.removeFirst()(.success(true))
    replies.removeFirst()(.success(page("cancelled")))
    replies.removeFirst()(.success(true))
    XCTAssertEqual(job.phase, .failed)
    XCTAssertFalse(ops.contains("copyStart"))
    XCTAssertEqual(ops.filter { $0 == "copyPlan" }.count, 1)
    XCTAssertTrue(requests.dropFirst().allSatisfy { $0.str("job") == token })
  }

  func testCancelBeforeAdmissionAndLateDetails() {
    let job = DatabaseCopyJob(send: capture)
    job.preview([:])
    job.stop()
    job.stop()
    replies.removeFirst()(.success(["job": token]))
    XCTAssertEqual(ops, ["copyPlan", "copyCancel", "copyStatus"])
    replies.removeFirst()(.success(true))
    replies.removeFirst()(.success(page("cancelled", total: 0)))
    XCTAssertEqual(job.phase, .cancelled)
    let next = preview()
    replies.removeFirst()(.success(page("ready", total: 2)))
    var shown = [String]()
    next.detail(0) { shown.append($0) }
    next.detail(1) { shown.append($0) }
    replies.removeLast()(.success(["sql": "second"]))
    replies.removeFirst()(.success(["sql": "stale"]))
    XCTAssertEqual(shown, ["second"])
  }

  func testFailedCancelCanStopAgainWithoutResubmittingWrites() {
    let job = preview()
    replies.removeFirst()(.success(page("ready")))
    job.start(rebuild: false)
    job.stop()
    replies.removeLast()(.failure(PierError("unavailable")))
    XCTAssertFalse(job.cancelling)
    XCTAssertTrue(job.busy)
    job.stop()
    replies.removeLast()(.success(true))
    replies.removeFirst()(.success(["job": token]))
    replies.removeFirst()(.success(page("cancelled")))
    XCTAssertEqual(job.phase, .cancelled)
    XCTAssertEqual(ops.filter { $0 == "copyCancel" }.count, 2)
    XCTAssertEqual(ops.filter { $0 == "copyStart" }.count, 1)
  }

  func testLateCancelFailureAfterLostStartReplyAllowsAnotherStop() {
    let job = preview()
    replies.removeFirst()(.success(page("ready")))
    job.start(rebuild: false)
    job.stop()
    replies.removeFirst()(.failure(PierError("lost start")))
    XCTAssertEqual(job.phase, .missing)
    let message = job.error
    replies.removeFirst()(.failure(PierError("lost stop")))
    XCTAssertFalse(job.cancelling)
    XCTAssertEqual(job.error, message)
    job.checkReceipt()
    replies.removeFirst()(.success(page("running")))
    XCTAssertTrue(job.busy)
    job.stop()
    replies.removeFirst()(.success(true))
    XCTAssertEqual(ops, ["copyPlan", "copyStatus", "copyStart", "copyCancel", "copyReceipt", "copyCancel"])
  }

  func testCatalogReadsAllPagesAndClosesLateAdmission() {
    let catalog = CopyCatalog(source: source, database: "db", send: capture)
    var loaded = [String]()
    catalog.completion = { loaded = (try? $0.get()) ?? [] }
    catalog.start()
    replies.removeFirst()(.success(["catalog": "first"]))
    for offset in [0, 500] {
      XCTAssertEqual(ops.last, "catalogPage")
      XCTAssertEqual(requests.last?["starts"] as? [Int], [offset, 0, 0])
      let tables: Object = ["names": (offset..<min(offset + 500, 501)).map { "t\($0)" },
        "start": offset, "total": 501]
      let view: Object = ["names": ["view"], "start": 0, "total": 1]
      let empty: Object = ["names": [String](), "start": 0, "total": 0]
      replies.removeFirst()(.success(["groups": [tables, view, empty], "version": 2, "count": 502,
        "finished": true, "cached": false, "namesReady": true, "verified": true]))
    }
    XCTAssertEqual(loaded.count, 501)
    XCTAssertEqual(loaded.last, "t500")
    XCTAssertEqual(ops.last, "catalogRelease")
    replies.removeFirst()(.success(true))
    let late = CopyCatalog(source: source, database: "db", send: capture)
    late.completion = { _ in XCTFail() }
    late.start()
    late.close()
    replies.removeFirst()(.success(["catalog": "late"]))
    XCTAssertEqual(ops.last, "catalogRelease")
    XCTAssertEqual(requests.last?.str("catalog"), "late")
  }
}
