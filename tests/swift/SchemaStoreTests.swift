import Foundation
import XCTest

@testable import SQLPier

final class SchemaStoreTests: XCTestCase {
  private let fields: Object = ["columns": ["Field", "Type", "Collation", "Null", "Key", "Default", "Extra", "Privileges", "Comment"],
    "rows": [["number", "int", NSNull(), "NO", "PRI", NSNull(), "", "select", "金额"]] as Cells]

  private func key(_ name: String = "t", id: String = "workspace:1", session: String = "a", refresh: Int = 2,
    revision: Int = 1, view: Bool = false) -> SchemaStore.Key {
    let table = TableShape(database: "db", table: name, lite: id == "demo", view: view)
    return SchemaStore.Key(InfoTarget(connection: id, revision: revision, refresh: refresh, shape: table), session: session)
  }

  private func put(_ store: SchemaStore, _ key: SchemaStore.Key, _ part: SchemaPart, _ value: Object) {
    store.read(key, part, serialized: false, cache: true, valid: { true }, start: { $0(.success(value)) }) {
      if case .failure = $0 { XCTFail("读取失败") }
    }
  }

  func testBudgetEvictionAndPressure() {
    let store = SchemaStore()
    for i in 0..<1000 {
      put(store, key("t\(i)"), .fields, fields)
      XCTAssertLessThanOrEqual(store.count, 32)
      XCTAssertLessThanOrEqual(store.bytes, 4 << 20)
    }
    XCTAssertEqual(store.count, 32)
    XCTAssertNotNil(store.cached(key("t968"), .fields))
    put(store, key(), .fields, fields)
    XCTAssertNil(store.cached(key("t969"), .fields))
    XCTAssertNotNil(store.cached(key("t968"), .fields))
    let wide: Object = ["columns": ["TABLE_COMMENT"], "rows": [[String(repeating: "x", count: 212 << 10)]]]
    for i in 0..<40 { put(store, key("w\(i)"), .comment, wide) }
    XCTAssertLessThanOrEqual(store.bytes, 4 << 20)
    XCTAssertGreaterThan(store.bytes, 3 << 20)
    XCTAssertLessThan(store.count, 32)
    let large: Object = ["columns": ["TABLE_COMMENT"], "rows": [[String(repeating: "y", count: 256 << 10)]]]
    put(store, key(), .comment, large)
    XCTAssertNil(store.cached(key(), .comment))
    store.purge()
    XCTAssertEqual(store.count, 0)
    XCTAssertEqual(store.bytes, 0)
  }

  func testStrictIdentityLayoutAgeAndIncompleteResponses() {
    var clock = 0.0
    let store = SchemaStore(clock: { clock })
    put(store, key("é"), .fields, fields)
    XCTAssertNil(store.cached(key("e\u{301}"), .fields))
    XCTAssertNil(store.cached(key("é", view: true), .fields))
    XCTAssertNil(store.cached(key("é", revision: 2), .fields))
    XCTAssertNil(store.cached(key("é", refresh: 3), .fields))
    XCTAssertNil(store.cached(key("é", id: "quick:1"), .fields))
    XCTAssertNotEqual(key(id: "demo"), key(id: "demo", session: "b"))
    clock = 59
    let projected = store.cached(key("é", session: "b"), .columns)
    XCTAssertEqual(projected?.columns, ["Field", "Type", "Null", "Key", "Default", "Extra"])
    XCTAssertEqual(projected?.rows.first?[3] as? String, "PRI")
    XCTAssertTrue(projected?.rows.first?[4] is NSNull)
    clock = 60
    XCTAssertNil(store.cached(key("é"), .fields))
    XCTAssertEqual(store.bytes, 0)
    put(store, key(), .columns, projected!)
    XCTAssertNil(store.cached(key(), .fields))
    var partial = fields
    partial["truncated"] = true
    put(store, key(), .fields, partial)
    XCTAssertNil(store.cached(key(), .fields))
    put(store, key(), .ddl, ["columns": ["Table", "Create Table"], "rows": [["other", "CREATE TABLE other (id int)"]]])
    XCTAssertNil(store.cached(key(), .ddl))
    put(store, key(), .ddl, ["columns": ["Table", "Create Table"], "rows": [["t", "CREATE TABLE t (id int) COMMENT='test'"]]])
    XCTAssertEqual(store.cached(key(), .comment)?.rows[0][0] as? String, "test")
  }

  func testOneFlightMultipleConsumersAndInvalidation() {
    let store = SchemaStore(), k = key()
    var replies = [SchemaStore.Reply](), calls = [String]()
    var first = true
    func subscribe(_ tag: String, _ part: SchemaPart = .fields) {
      store.read(k, part, serialized: true, cache: true, valid: { tag != "old" || first }, start: { replies.append($0) }) { answer in
        if case .success(let raw) = answer {
          calls.append(tag)
          XCTAssertEqual((raw as? Object)?.columns.count, part == .columns ? 6 : 9)
        }
      }
    }
    subscribe("old"); subscribe("current"); subscribe("simple", .columns)
    first = false
    XCTAssertEqual(replies.count, 1)
    replies[0](.success(fields))
    XCTAssertEqual(calls, ["current", "simple"])
    store.invalidate(k.connection)
    subscribe("stale")
    store.invalidate(k.connection)
    subscribe("new")
    XCTAssertEqual(replies.count, 2)
    replies[1](.success(fields))
    XCTAssertNil(store.cached(k, .fields))
    XCTAssertEqual(replies.count, 3)
    replies[2](.success(fields))
    XCTAssertEqual(calls, ["current", "simple", "new"])
  }

  func testForcedReadAndOversizeDefinitionNeverBecomeHistory() {
    let store = SchemaStore(), k = key()
    let payload = "CREATE TABLE t (id int) COMMENT='" + String(repeating: "长", count: 100_000) + "'"
    let large: Object = ["columns": ["Table", "Create Table"], "rows": [["t", payload]]]
    var count = 0
    for cache in [true, false] {
      store.read(k, .ddl, serialized: true, cache: cache, valid: { true }, start: { answer in
        count += 1
        answer(.success(large))
      }) { response in
        let object = try? response.get() as? Object
        XCTAssertEqual(object?.rows.first?[1] as? String, payload)
      }
    }
    XCTAssertEqual(count, 2)
    XCTAssertNil(store.cached(k, .ddl))
    put(store, k, .fields, fields)
    var live = false
    store.read(k, .fields, serialized: true, cache: false, valid: { true }, start: { answer in
      live = true
      answer(.failure(CancellationError()))
    }) { result in
      if case .success = result { XCTFail("实时读取不能降级为旧缓存") }
    }
    XCTAssertTrue(live)
  }

  func testForegroundWorkDoesNotWaitForSpeculativeFieldsAndOtherConnections() {
    let store = SchemaStore()
    var order = [String](), first: SchemaStore.Reply?
    func read(_ name: String, connection: String = "one", low: Bool = false) {
      store.read(key(name, id: connection), .fields, serialized: true, cache: true, lowPriority: low,
        valid: { true }, start: { [fields] reply in
          order.append(name)
          if name == "first" { first = reply } else { reply(.success(fields)) }
        }, receive: { _ in })
    }
    read("first"); read("completion", low: true); read("other", connection: "two"); read("user")
    XCTAssertEqual(order, ["first", "other"])
    first?(.success(fields))
    XCTAssertEqual(order, ["first", "other", "user", "completion"])
  }

  func testInvalidationAlsoBlocksLateNonCacheableReply() {
    let store = SchemaStore(), k = key()
    var pending: SchemaStore.Reply?, cancelled = false
    store.read(k, .fields, serialized: true, cache: false, valid: { true }, start: { pending = $0 }) { result in
      if case .failure(let error) = result, error is CancellationError { cancelled = true }
    }
    store.invalidate(k.connection)
    pending?(.success(fields))
    XCTAssertTrue(cancelled)
    XCTAssertNil(store.cached(k, .fields))
  }

  func testThirtyRapidChangesOnlyRunFirstAndLast() {
    let store = SchemaStore()
    var selected = 0, started = [Int](), published = [Int](), completions = [SchemaStore.Reply]()
    for i in 0..<30 {
      selected = i
      store.read(key("t\(i)"), .fields, serialized: true, cache: true, valid: { selected == i }, start: { reply in
        started.append(i)
        completions.append(reply)
      }) { if case .success = $0 { published.append(i) } }
    }
    completions[0](.success(fields))
    XCTAssertEqual(started, [0, 29])
    completions[1](.success(fields))
    XCTAssertEqual(published, [29])
    XCTAssertEqual(store.count, 1)
  }
}
