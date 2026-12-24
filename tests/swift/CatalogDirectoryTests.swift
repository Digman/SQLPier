import XCTest

@testable import SQLPier

final class CatalogDirectoryTests: XCTestCase {
  private typealias Reply = (Result<Any, Error>) -> Void
  private final class Transport {
    var calls = [Object]()
    var pending = [Reply]()
    var deferRelease = false
    func send(_ request: Object, _ reply: @escaping Reply) {
      calls.append(request)
      switch request.str("op") {
      case "catalogOpen": reply(.success(["catalog": "token"]))
      case "catalogCancel": reply(.success(true))
      case "catalogRelease" where !deferRelease: reply(.success(true))
      default: pending.append(reply)
      }
    }
    var ops: [String] { calls.map { $0.str("op") } }
    func open() -> CatalogDirectory {
      let dir = CatalogDirectory(
        ["id": "a", "revision": 9], database: "db", refresh: false,
        send: send)
      dir.start()
      return dir
    }
  }

  private func page(_ value: String, _ sequence: Int = 1, finished: Bool = true) -> Object {
    let empty: Object = ["names": [String](), "start": 0, "total": 0]
    let first: Object = ["names": [value], "start": 0, "total": 1]
    return [
      "groups": [first, empty, empty], "version": sequence, "count": 1,
      "finished": finished, "cached": false, "namesReady": finished, "verified": finished,
    ]
  }

  func testLoadingModesAndLimits() {
    XCTAssertEqual(loadingModes, ["Auto", "Manual"])
    XCTAssertEqual(CatalogPolicy.mode("Auto"), "Auto")
    XCTAssertEqual(CatalogPolicy.mode("Manual"), "Manual")
    XCTAssertTrue(CatalogPolicy.prefetch("Auto", lite: false, count: 64))
    XCTAssertFalse(CatalogPolicy.prefetch("Auto", lite: false, count: 65))
    XCTAssertFalse(CatalogPolicy.prefetch("Manual", lite: false, count: 1))
    XCTAssertFalse(CatalogDirectory.validName("ab\0x"))
    XCTAssertTrue(CatalogDirectory.validName(String(repeating: "名", count: 64)))
    XCTAssertFalse(CatalogDirectory.validName(String(repeating: "名", count: 65)))
    var failed = false
    let directory = CatalogDirectory([:], database: "demo", refresh: false) { request, reply in
      XCTAssertEqual(request.str("op"), "catalogOpen")
      reply(.success(["catalog": ""]))
    }
    directory.onError = { _ in failed = true }
    directory.start()
    XCTAssertTrue(failed)
    XCTAssertFalse(directory.busy)
    var malformed = page("a")
    malformed["count"] = 0
    XCTAssertThrowsError(try CatalogPage(malformed, limit: 10))
    malformed = page("a")
    malformed["groups"] = []
    XCTAssertThrowsError(try CatalogPage(malformed, limit: 10))
  }

  func testObsoleteRepliesAndIdleAreSilent() {
    let fake = Transport()
    let dir = fake.open()
    XCTAssertEqual(fake.calls[0].str("database"), "db")
    XCTAssertEqual(fake.calls[0].num("revision"), 9)
    let first = [0, 0, 0]
    dir.read(query: "late", starts: first, anchor: "") { _ in XCTFail("Obsolete page") }
    dir.read(query: "current", starts: first, anchor: "") { page in
      XCTAssertEqual(page.groups[0].names, ["current"])
    }
    fake.pending[1](.success(page("current", 3)))
    fake.pending[0](.success(page("late", 1)))
    XCTAssertEqual(dir.page?.version, 3)
    XCTAssertFalse(dir.busy)
    XCTAssertEqual(fake.ops, ["catalogOpen", "catalogPage", "catalogPage"])
    dir.close()
    dir.close()
    XCTAssertEqual(fake.ops.filter { $0 == "catalogRelease" }.count, 1)
  }

  func testWaitDoesNotSupersedeInputOrIssueDuplicateWatches() {
    let fake = Transport()
    let dir = fake.open()
    var events = 0
    dir.onProgress = { events += 1 }
    for i in 0...1 {
      dir.read(query: "term\(i)", starts: [0, 0, 0], anchor: "") { _ in }
      fake.pending.last?(.success(page("a", i + 1, finished: false)))
    }
    XCTAssertEqual(fake.ops.filter { $0 == "catalogWait" }.count, 1)
    fake.pending[1](.success(["version": 3, "finished": false]))
    XCTAssertEqual(events, 1)
    dir.read(query: "term2", starts: [0, 0, 0], anchor: "") { _ in XCTFail("Late page") }
    dir.stop()
    fake.pending.last?(.success(page("a", 3)))
    XCTAssertEqual(dir.page?.version, 2)
    XCTAssertTrue(dir.stopped)
    XCTAssertFalse(dir.busy)
    dir.close()
    XCTAssertEqual(Array(fake.ops.suffix(2)), ["catalogCancel", "catalogRelease"])
  }

  func testPageAndWaitErrorsReleaseOnlyOnceAndIgnoreLateCallbacks() {
    for failed in ["catalogPage", "catalogWait"] {
      let fake = Transport()
      fake.deferRelease = true
      let dir = fake.open()
      var errors = 0, closing = 0, released = 0
      dir.onError = { _ in errors += 1 }
      dir.onClosing = { closing += 1 }
      dir.onClose = { error in
        XCTAssertEqual(error != nil, failed == "catalogWait")
        released += 1
      }
      dir.onProgress = { XCTFail("A late wait woke a failed subscription") }
      dir.read(query: "", starts: [0, 0, 0], anchor: "") { _ in }
      fake.pending[0](.success(page("a", finished: false)))
      dir.read(query: "term", starts: [0, 0, 0], anchor: "") { _ in XCTFail("Late page") }
      dir.lookup("pending") { _ in XCTFail("Late probe") }
      dir.lookup("queued") { _ in XCTFail("Queued probe") }
      XCTAssertEqual(Array(fake.ops.suffix(3)), ["catalogWait", "catalogPage", "catalogExact"])
      let lost = failed == "catalogWait" ? 1 : 2
      fake.pending[lost](.failure(PierError("Catalog unavailable")))
      XCTAssertEqual(fake.ops.last, "catalogRelease")
      XCTAssertEqual(errors, 1)
      XCTAssertEqual(closing, 1)
      XCTAssertEqual(released, 0)
      XCTAssertFalse(dir.busy)
      XCTAssertFalse(dir.ready)
      if lost == 1 {
        fake.pending[2](.success(page("term", 2, finished: false)))
      } else {
        fake.pending[1](.success(["version": 2, "finished": false]))
      }
      fake.pending[3](.success(["name": "pending", "kind": "table"]))
      dir.close()
      dir.close()
      XCTAssertEqual(closing, 1)
      XCTAssertEqual(dir.page?.version, 1)
      XCTAssertEqual(fake.ops.filter { $0 == "catalogWait" }.count, 1)
      XCTAssertEqual(fake.ops.filter { $0 == "catalogRelease" }.count, 1)
      XCTAssertEqual(fake.ops.filter { $0 == "catalogExact" }.count, 1)
      fake.pending[4](failed == "catalogWait" ? .failure(PierError("Release lost")) : .success(true))
      XCTAssertEqual(released, 1)
    }
  }

  func testStopDuringOpenReleasesLateSubscriptionAndBalancesClose() {
    var replies = [Reply]()
    var calls = [String]()
    let dir = CatalogDirectory(["id": "a"], database: "shop", refresh: false) { request, reply in
      calls.append(request.str("op"))
      replies.append(reply)
    }
    var active = 0
    dir.onClosing = { active += 1 }
    dir.onClose = { error in
      XCTAssertNil(error)
      active -= 1
    }
    dir.onProgress = { XCTFail("A stopped open must not start a page read") }
    dir.start()
    dir.stop()
    dir.stop()
    XCTAssertEqual(active, 1)
    replies[0](.success(["catalog": "late"]))
    dir.close()
    XCTAssertEqual(calls, ["catalogOpen", "catalogRelease"])
    XCTAssertEqual(active, 1)
    replies[1](.success(true))
    XCTAssertEqual(active, 0)
  }

  func testLateOpenIsReleasedOnceAndNeverReplayed() {
    var ops = [String]()
    var pending: Reply?
    let dir = CatalogDirectory(["id": "a"], database: "shop", refresh: true) { request, reply in
      ops.append(request.str("op"))
      switch request.str("op") {
      case "catalogOpen":
        XCTAssertTrue(request.flag("refresh"))
        pending = reply
      case "catalogRelease":
        XCTAssertEqual(request.str("catalog"), "orphan")
        reply(.success(true))
      default: XCTFail()
      }
    }
    var drained = 0
    dir.onClose = { error in
      XCTAssertNil(error)
      drained += 1
    }
    dir.start()
    dir.close()
    XCTAssertEqual(drained, 0)
    pending?(.success(["catalog": "orphan"]))
    XCTAssertEqual(drained, 1)
    XCTAssertEqual(ops, ["catalogOpen", "catalogRelease"])
  }

  func testLookupCoalescesOnlyByteIdenticalNames() {
    let fake = Transport()
    let dir = fake.open()
    var hits = [String]()
    for name in ["é", "é", "e\u{301}"] {
      dir.lookup(name) { result in
        if let kind = try? result.get() { hits.append(kind) }
      }
    }
    XCTAssertEqual(fake.pending.count, 1)
    fake.pending[0](.success(["name": "é", "kind": "view"]))
    XCTAssertEqual(fake.pending.count, 2)
    fake.pending[1](.success(["name": "é", "kind": "table"]))
    XCTAssertEqual(hits, ["view", "view"])
    XCTAssertEqual(dir.knownKind("é"), "view")
    XCTAssertNil(dir.knownKind("e\u{301}"))
    dir.close()
  }

  func testConfirmedTypesSupersedeCachedAndInFlightLookups() {
    let fake = Transport()
    let dir = fake.open()
    dir.lookup("a") { kind in XCTAssertEqual(try? kind.get(), "table") }
    fake.pending[0](.success(["name": "a", "kind": "table"]))
    XCTAssertEqual(dir.knownKind("a"), "table")
    var answer: String?
    dir.lookup("offscreen") { answer = try? $0.get() }
    dir.read(query: "a", starts: [0, 0, 0], anchor: "") { _ in }
    var typed = page("a")
    var groups = typed["groups"] as! [Object]
    groups.swapAt(0, 1)
    typed["groups"] = groups
    fake.pending[2](.success(typed))
    XCTAssertEqual(dir.knownKind("a"), "view")
    fake.pending[1](.success(["name": "offscreen", "kind": "table"]))
    XCTAssertNil(answer)
    XCTAssertEqual(fake.calls.last?.str("name"), "offscreen")
    fake.pending[3](.success(["name": "offscreen", "kind": "view"]))
    XCTAssertEqual(answer, "view")
    dir.close()
  }

  func testSlowProbeKeepsOnlyLatestSuggestionAndStopDropsResponses() {
    let fake = Transport()
    let dir = fake.open()
    dir.lookup("first", automatic: true) { _ in }
    dir.lookup("discard", automatic: true) { _ in XCTFail() }
    dir.lookup("user") { result in XCTAssertEqual(try? result.get(), "table") }
    dir.lookup("more", automatic: true) { _ in XCTFail() }
    dir.lookup("latest", automatic: true) { _ in XCTFail() }
    XCTAssertEqual(fake.pending.count, 1)
    fake.pending[0](.success(NSNull()))
    XCTAssertEqual(fake.calls.last?.str("name"), "user")
    fake.pending[1](.success(["name": "user", "kind": "table"]))
    XCTAssertEqual(fake.calls.last?.str("name"), "latest")
    dir.stop()
    fake.pending[2](.success(["name": "latest", "kind": "table"]))
    XCTAssertNil(dir.knownKind("latest"))
    XCTAssertEqual(fake.pending.count, 3)
    dir.close()
  }
}
