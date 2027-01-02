import XCTest

@testable import SQLPier

final class CatalogTests: XCTestCase {
  func testColumnHintsKeepOtherTablesAndExactSpellings() {
    var hints = CatalogColumns()
    let a = "Café", b = "Cafe\u{301}"
    hints.prefetched = [a, "id", "unopened"]
    hints.replace([a, "id"], for: a)
    hints.replace([b, "id"], for: b)
    XCTAssertEqual(hints.names.map { Data($0.utf8) }, [a, "id", "unopened", b].map { Data($0.utf8) })
    hints.invalidate(a)
    XCTAssertEqual(hints.names.map { Data($0.utf8) }, ["unopened", b, "id"].map { Data($0.utf8) })
    hints.invalidate("unknown")
    XCTAssertEqual(hints.names, [b, "id"])
    hints.replace(["new"], for: b)
    hints.rename(b, to: "moved")
    XCTAssertEqual(hints.names, ["new"])
    hints.invalidate("moved")
    XCTAssertTrue(hints.names.isEmpty)
  }

  func testCatalogScopesAreIndependent() {
    let a = Node("shop", "database")
    let b = Node("销售归档", "database")
    let t = Node("SHOP_orders", "table")
    let v = Node("v_销售", "view")
    for scope in CatalogSearchScope.allCases {
      let result = CatalogHits(databases: [a, b], groups: [[t], [v]], query: "sHoP", scope: scope)
      XCTAssertEqual(result.databases, scope == .objects ? [] : [a])
      XCTAssertEqual(result.objectCount, scope == .databases ? 0 : 1)
    }
    let both = CatalogHits(databases: [a, b], groups: [[t], [v]], query: "销售", scope: .combined)
    XCTAssertEqual(both.databases, [b])
    XCTAssertEqual(both.groups, [[], [v]])
    let manual = CatalogHits(databases: [b], groups: [], query: "归档", scope: .combined)
    XCTAssertEqual(manual.databases, [b])
    XCTAssertTrue(manual.groups.isEmpty)
  }

  func testNameIdentityDoesNotCollapseUnicodeSpellings() throws {
    let a = "Café"
    let b = "Cafe\u{301}"
    XCTAssertEqual(a, b)
    XCTAssertFalse(SQL.sameName(a, b))
    XCTAssertFalse(SQL.sameName(nil, a))
    let list = try XCTUnwrap(DatabaseScope.parse(DatabaseScope.input([a, b, a])))
    XCTAssertEqual(list.map { Data($0.utf8) }, [Data(a.utf8), Data(b.utf8)])
  }
  func testBrowserScope() throws {
    XCTAssertEqual(DatabaseScope.parse(""), [])
    XCTAssertEqual(DatabaseScope.parse("  north ; south;north;  ; 归档  "), ["north", "south", "归档"])
    XCTAssertNil(DatabaseScope.parse(" ; ;"))
    XCTAssertNil(DatabaseScope.parse("`broken"))
    XCTAssertNil(DatabaseScope.parse("`name`x"))
    let list = ["北区", "two;fields", " weird ", "this`name"]
    XCTAssertEqual(DatabaseScope.parse(DatabaseScope.input(list)), list)
    let old: Object = ["database": "a;b"]
    XCTAssertEqual(DatabaseScope.names(old), ["a;b"])
    XCTAssertFalse(DatabaseScope.accepts("b", for: old))
    XCTAssertTrue(DatabaseScope.accepts("b", for: ["database": "a", "databases": ["a", "b"]]))
    XCTAssertTrue(DatabaseScope.accepts("b", for: ["database": ""]))
    XCTAssertEqual(DatabaseScope.names(["sqlite": "path"]), ["main"])
    XCTAssertFalse(CatalogPolicy.prefetch("Auto", lite: false, count: 50001))
    XCTAssertFalse(CatalogPolicy.prefetch("Auto", lite: true, count: 5))
    XCTAssertFalse(CatalogPolicy.prefetch("Manual", lite: false, count: 5))
    XCTAssertTrue(CatalogPolicy.prefetch("Auto", lite: false, count: 5))
    XCTAssertTrue(CatalogPolicy.objects(lite: true).contains("NOT GLOB 'sqlite_*'"))
    XCTAssertFalse(CatalogPolicy.objects(lite: false).contains("COLUMN"))
    XCTAssertFalse(CatalogPolicy.objects(lite: false).contains("OFFSET"))
  }

  func testBorrowedReaderReleasesOnlyMetadata() {
    for lease in ["expected", "changed"] {
      var calls = [String]()
      let reader = CatalogReader(
        profile: ["id": "a"], database: "db", sql: "SHOW COLUMNS FROM x",
        borrowing: ("session", "expected")
      ) { request, reply in
        let op = request.str("op")
        calls.append(op)
        switch op {
        case "start":
          XCTAssertFalse(request.flag("transient"))
          XCTAssertFalse(request.flag("confirmed"))
          XCTAssertEqual(request.str("lease"), "expected")
          XCTAssertEqual(request.str("session"), "session")
          reply(.success(["job": "meta", "lease": lease]))
        case "page": reply(.success(["done": true, "pages": 1, "rows": [["a"]]]))
        case "cancel", "release":
          XCTAssertEqual(request.str("job"), "meta")
          reply(.success(true))
        default: XCTFail(op)
        }
      }
      var done = false
      reader.start { rows, last, error in
        XCTAssertEqual(error == nil, lease == "expected")
        XCTAssertEqual(rows.isEmpty, lease != "expected")
        done = last
      }
      XCTAssertTrue(done)
      XCTAssertEqual(reader.lostLease, lease != "expected")
      XCTAssertEqual(
        calls,
        lease == "expected"
          ? ["start", "page", "release"] : ["start", "cancel", "page", "release"])
    }
  }

  func testBorrowedTerminalLossSurvivesCancelledDelivery() {
    for cancel in [false, true] {
      var actions = [String]()
      var deliverPage: ((Result<Any, Error>) -> Void)?
      let reader = CatalogReader(
        profile: ["id": "fixture"], database: "db", sql: "SELECT 1", borrowing: ("tab", "lease")
      ) { frame, reply in
        let op = frame.str("op")
        actions.append(op)
        switch op {
        case "start": reply(.success(["job": "read", "lease": "lease"]))
        case "page":
          XCTAssertTrue(frame.flag("typed"))
          deliverPage = reply
        case "cancel", "release": reply(.success(true))
        default: XCTFail(op)
        }
      }
      var lost = false
      reader.onFinish = { [weak reader] _ in lost = reader?.lostLease == true }
      var delivered = false
      reader.start { rows, done, error in
        XCTAssertTrue(rows.isEmpty && done && error != nil)
        delivered = true
      }
      if cancel { reader.cancel() }
      deliverPage?(.success(["done": true, "sessionLost": true, "error": "offline"]))
      XCTAssertTrue(lost)
      XCTAssertEqual(delivered, !cancel)
      XCTAssertEqual(actions, cancel ? ["start", "page", "cancel", "release"] : ["start", "page", "release"])
    }
  }

  func testReaderOrdersPagesAndReleases() {
    let done = expectation(description: "stream complete")
    var actions = [String]()
    var output = [String]()
    var finished = [Bool]()
    let reader = CatalogReader(profile: ["id": "one"], database: "root", sql: "SELECT 1") {
      req, callback in
      let op = req.str("op")
      actions.append(op)
      switch op {
      case "start":
        XCTAssertTrue(req.flag("transient"))
        XCTAssertFalse(req.flag("confirmed"))
        callback(.success(["job": "abc", "lease": ""]))
      case "page":
        let start = req.num("page")
        if start == 0 {
          callback(.success(["rows": [["A"]], "nextPage": 1, "pages": 1, "done": false]))
        } else {
          XCTAssertEqual(start, 1)
          callback(.success(["rows": [["B"], ["C"]], "nextPage": 3, "pages": 3, "done": true]))
        }
      case "release":
        XCTAssertEqual(req.str("job"), "abc")
        callback(.success(true))
      default: XCTFail(op)
      }
    }
    reader.start { rows, last, error in
      XCTAssertNil(error)
      output += rows.map { cellText($0[0]) }
      finished.append(last)
      if last { done.fulfill() }
    }
    wait(for: [done], timeout: 3)
    XCTAssertEqual(output, ["A", "B", "C"])
    XCTAssertEqual(finished, [false, true])
    XCTAssertEqual(actions, ["start", "page", "page", "release"])
  }

  func testCancelBeforeReplyClosesOnlyLegacyLease() {
    var resume: ((Result<Any, Error>) -> Void)?
    var actions = [String]()
    var sid = ""
    let reader = CatalogReader(profile: ["id": "one"], database: "root", sql: "SELECT 1") {
      req, callback in
      let op = req.str("op")
      actions.append(op)
      switch op {
      case "start":
        sid = req.str("session")
        resume = callback
      case "page": callback(.success(["done": true, "pages": 1, "rows": [["stale"]]]))
      case "cancel": callback(.success(true))
      case "close":
        XCTAssertFalse(sid.isEmpty)
        XCTAssertEqual(req.str("session"), sid)
        XCTAssertEqual(req.str("lease"), "old")
        callback(.success(true))
      default: XCTFail(op)
      }
    }
    reader.start { _, _, _ in XCTFail("Delivered stale data") }
    reader.cancel()
    reader.cancel()
    resume?(.success(["job": "abc", "lease": "old"]))
    XCTAssertEqual(actions, ["start", "cancel", "page", "close"])
  }
}

extension CatalogTests {
  func testCleanupAfterLostPage() {
    let end = expectation(description: "close after poll")
    var ops = [String]()
    var pages = 0
    var finished = 0
    let reader = CatalogReader(profile: ["id": "example"], database: "d", sql: "SHOW FULL TABLES") {
      req, result in
      let op = req.str("op")
      ops.append(op)
      switch op {
      case "start": result(.success(["job": "job"]))
      case "page":
        pages += 1
        if pages == 1 {
          result(.failure(PierError("offline")))
        } else {
          result(.success(["done": pages >= 3]))
        }
      case "cancel", "release": result(.success(true))
      default: XCTFail(op)
      }
    }
    reader.onFinish = { err in
      XCTAssertNil(err)
      finished += 1
    }
    reader.start { _, last, error in
      XCTAssertTrue(last)
      XCTAssertNotNil(error)
      XCTAssertEqual(finished, 1)
      XCTAssertEqual(ops, ["start", "page", "cancel", "page", "page", "release"])
      end.fulfill()
    }
    wait(for: [end], timeout: 4)
  }
}

extension CatalogTests {
  func testStuckCancelIsBoundedAndNeverReleasesRunningQuery() {
    let done = expectation(description: "cancel deadline")
    var actions = [String]()
    var paused: ((Result<Any, Error>) -> Void)?
    let reader = CatalogReader(
      profile: ["id": "example"], database: "d", sql: "SHOW FULL TABLES", cleanupTimeout: 0.65
    ) { req, callback in
      let op = req.str("op")
      actions.append(op)
      switch op {
      case "start": callback(.success(["job": "active"]))
      case "page":
        if actions.count == 2 {
          paused = callback
        } else if actions.count == 4 {
          callback(.failure(PierError("offline")))
        } else {
          callback(.success(["done": false, "pages": 0]))
        }
      case "cancel": callback(.failure(PierError("rejected")))
      default: XCTFail("must not release an unconfirmed job")
      }
    }
    reader.onFinish = { error in
      XCTAssertNotNil(error)
      done.fulfill()
    }
    reader.start { _, _, _ in XCTFail("stale delivery") }
    reader.cancel()
    paused?(.success(["done": false, "pages": 0]))
    wait(for: [done], timeout: 2)
    XCTAssertGreaterThanOrEqual(actions.filter { $0 == "page" }.count, 3)
    XCTAssertEqual(actions.filter { $0 == "cancel" }.count, 1)
  }
}

extension CatalogTests {
  func testTimeoutIncludesLastReleaseAndIgnoresItsLateReply() {
    for legacy in [false, true] {
      let expired = expectation(description: "cleanup timeout")
      var pending: ((Result<Any, Error>) -> Void)?
      var actions = [String]()
      var count = 0
      let reader = CatalogReader(
        profile: ["id": "test"], database: "d", sql: "SHOW TABLES", cleanupTimeout: 0.06
      ) { req, reply in
        let op = req.str("op")
        actions.append(op)
        switch op {
        case "start": reply(.success(["job": "ready", "lease": legacy ? "old" : ""]))
        case "page": reply(.success(["done": true, "rows": [["thing"]], "pages": 1]))
        case "release", "close": pending = reply
        default: XCTFail(op)
        }
      }
      reader.onFinish = { error in
        XCTAssertNotNil(error)
        count += 1
        expired.fulfill()
      }
      reader.start { _, _, _ in XCTFail("late release delivered stale rows") }
      reader.cancel()
      wait(for: [expired], timeout: 1)
      pending?(.success(true))
      XCTAssertEqual(count, 1)
      XCTAssertEqual(actions, ["start", "page", legacy ? "close" : "release"])
    }
  }

  func testLateStartAfterCancellationClosesOriginalLeaseOnce() {
    let expired = expectation(description: "start timeout")
    var begin: ((Result<Any, Error>) -> Void)?
    var actions = [String]()
    var count = 0
    let reader = CatalogReader(
      profile: ["id": "test"], database: "d", sql: "SHOW TABLES", cleanupTimeout: 0.06
    ) { req, reply in
      let op = req.str("op")
      actions.append(op)
      switch op {
      case "start": begin = reply
      case "cancel": reply(.success(true))
      case "page": reply(.success(["done": true]))
      case "close":
        XCTAssertEqual(req.str("lease"), "delayed")
        reply(.success(true))
      default: XCTFail(op)
      }
    }
    reader.onFinish = { error in
      XCTAssertNotNil(error)
      count += 1
      expired.fulfill()
    }
    reader.start { _, _, _ in XCTFail("late job delivered after cancel") }
    reader.cancel()
    wait(for: [expired], timeout: 1)
    begin?(.success(["job": "j", "lease": "delayed"]))
    XCTAssertEqual(count, 1)
    XCTAssertEqual(actions, ["start", "cancel", "page", "close"])
  }
}
