import Foundation

struct CatalogWindow {
  let start: Int, total: Int, names: [String]
  let pin: (name: String, row: Int)?

  init(_ data: Object, limit: Int) throws {
    guard let start = data["start"] as? Int, let total = data["total"] as? Int,
      let names = data["names"] as? [String], start >= 0, total >= start,
      names.count == min(total - start, limit), names.allSatisfy(CatalogDirectory.validName)
    else { throw PierError(L("ui.invalid_result")) }
    self.start = start
    self.total = total
    self.names = names
    if let pin = data["pin"] as? Object {
      guard let row = pin["row"] as? Int, (0..<total).contains(row),
        !(start..<start + names.count).contains(row), CatalogDirectory.validName(pin.str("name"))
      else { throw PierError(L("ui.invalid_result")) }
      self.pin = (pin.str("name"), row)
    } else {
      pin = nil
    }
  }
}

/// Each group contains only a window of names. A complete name stream can be
/// searched even while types are still being resolved in the background.
struct CatalogPage {
  static let kinds = ["table", "view", "pending"]
  let version: Int, count: Int
  let cached: Bool, namesReady: Bool, verified: Bool, finished: Bool
  let error: String?
  let groups: [CatalogWindow]

  init(_ response: Any, limit: Int) throws {
    guard let data = response as? Object, let version = data["version"] as? Int, version >= 0,
      let count = data["count"] as? Int, (0...2_000_000).contains(count),
      let cached = data["cached"] as? Bool, let namesReady = data["namesReady"] as? Bool,
      let verified = data["verified"] as? Bool, let finished = data["finished"] as? Bool,
      let windows = data["groups"] as? [Object], windows.count == Self.kinds.count
    else { throw PierError(L("ui.invalid_result")) }
    groups = try windows.map { try CatalogWindow($0, limit: limit) }
    guard groups.allSatisfy({ $0.total <= count }),
      groups.reduce(0, { $0 + $1.total }) <= count,
      !(cached && namesReady), !verified || (namesReady && groups[2].total == 0)
    else { throw PierError(L("ui.invalid_result")) }
    self.version = version
    self.count = count
    self.cached = cached
    self.namesReady = namesReady
    self.verified = verified
    self.finished = finished
    error = (data["error"] as? String).map(displayError)
  }
}

/// One desktop subscription. All callbacks are serialized on the main run
/// loop. No timer polls an idle directory. Release a late admission even when
/// the workspace was closed before catalogOpen returned.
final class CatalogDirectory {
  typealias Sender = CatalogReader.Sender
  typealias Lookup = (Result<String?, Error>) -> Void
  let database: String
  private let send: Sender
  private let request: Object
  private var token = ""
  private var closed = false, waiting = false, opening = false
  private var version = 0, readID = 0
  private struct Probe {
    let name: String, key: Data
    var automatic: Bool
    var callbacks: [Lookup]
  }
  private var queue = [Probe]()
  private var probing = false
  private var resolved = [Data: String]()
  private var confirmedWindow = [Data: String]()
  private(set) var stopped = false, busy = true, ready = false
  private(set) var page: CatalogPage?
  var onProgress: (() -> Void)?
  var onView: ((String) -> Void)?
  var onError: ((Error) -> Void)?
  // Release may begin on an RPC failure before the workspace itself closes.
  var onClosing: (() -> Void)?
  var onClose: ((Error?) -> Void)?

  init(_ profile: Object, database: String, refresh: Bool, send: @escaping Sender = RPC.catalog) {
    self.database = database
    self.send = send
    var fields: Object = [
      "op": "catalogOpen", "database": database, "id": profile.executionID,
      "revision": profile.num("revision"), "refresh": refresh,
    ]
    if !refresh, SQL.sameName(profile.str("database"), database),
      let ticket = profile["catalogTicket"] as? String, UUID(uuidString: ticket) != nil
    {
      fields["catalogTicket"] = ticket
    }
    request = fields
  }

  static func validName(_ name: String) -> Bool {
    !name.isEmpty && !name.utf8.contains(0) && name.unicodeScalars.count <= 64
  }

  func start() {
    guard !opening && !closed && !stopped && !ready else { return }
    opening = true
    send(request) { [self] result in
      opening = false
      do {
        guard let opened = try result.get() as? Object, !opened.str("catalog").isEmpty
        else { throw PierError(L("ui.invalid_result")) }
        token = opened.str("catalog")
        if closed {
          release()
        } else {
          ready = true
          onProgress?()
        }
      } catch {
        if closed {
          onClose?(error)
          onClose = nil
        } else {
          fail(error)
        }
      }
    }
  }

  private func fail(_ error: Error) {
    guard !closed else { return }
    let notify = onError
    close()
    notify?(error)
  }

  func read(
    query: String, starts: [Int], anchor: String, selected: String = "",
    limit: Int = CatalogPolicy.batch,
    _ apply: @escaping (CatalogPage) -> Void
  ) {
    guard ready && !closed else { return }
    readID += 1
    let id = readID
    send([
      "op": "catalogPage", "catalog": token, "query": query, "starts": starts,
      "limit": limit, "anchor": anchor, "selected": selected,
    ]) { [weak self] response in
      guard let self, !self.closed, self.readID == id else { return }
      do {
        let next = try CatalogPage(response.get(), limit: limit)
        guard next.version >= self.version else { throw PierError(L("ui.invalid_result")) }
        if next.verified && self.page?.verified != true {
          self.resolved.removeAll(keepingCapacity: true)
        }
        self.confirmedWindow.removeAll(keepingCapacity: true)
        if next.verified {
          for (i, group) in next.groups.prefix(2).enumerated() {
            let kind = CatalogPage.kinds[i]
            for name in group.names { self.confirmedWindow[Data(name.utf8)] = kind }
            if let pin = group.pin { self.confirmedWindow[Data(pin.name.utf8)] = kind }
          }
        }
        self.page = next
        self.version = next.version
        self.busy = !next.finished && !self.stopped
        apply(next)
        self.watch()
      } catch { self.fail(error) }
    }
  }

  private func watch() {
    guard !waiting, busy, ready, !stopped, !closed else { return }
    waiting = true
    send(["op": "catalogWait", "catalog": token, "version": version]) { [weak self] response in
      guard let self, !self.closed, !self.stopped else { return }
      self.waiting = false
      do {
        guard let status = try response.get() as? Object, let next = status["version"] as? Int
        else { throw PierError(L("ui.invalid_result")) }
        if next > self.version {
          self.onProgress?()
        } else if !status.flag("finished") && status.flag("retry") {
          self.waiting = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.waiting = false
            self?.watch()
          }
        } else if !status.flag("finished") {
          self.watch()
        }
      } catch { self.fail(error) }
    }
  }

  func complete(_ prefix: String, _ apply: @escaping ([String]) -> Void) {
    guard ready, !closed else {
      apply([])
      return
    }
    send(["op": "catalogComplete", "catalog": token, "prefix": prefix]) { [weak self] response in
      guard let self, !self.closed else { return }
      apply((try? response.get() as? [String]) ?? [])
    }
  }

  /// Auxiliary pickers use independent bounded reads so typing in a sheet
  /// cannot move the object tree or cancel its in-flight search.
  func suggestions(_ query: String, _ apply: @escaping ([Node], [Node]) -> Void) {
    guard ready, !closed else { return }
    send(["op": "catalogPage", "catalog": token, "query": query, "limit": 100]) {
      [weak self] response in
      guard let self, !self.closed, let page = try? CatalogPage(response.get(), limit: 100)
      else { return }
      var groups = [[Node](), [Node]()]
      for (i, window) in page.groups.enumerated() {
        for name in window.names {
          let kind = page.verified ? CatalogPage.kinds[i] : self.knownKind(name) ?? "pending"
          groups[kind == "view" || (kind == "pending" && i == 1) ? 1 : 0].append(Node(name, kind))
        }
      }
      apply(groups[0], groups[1])
    }
  }

  func knownKind(_ name: String) -> String? {
    let key = Data(name.utf8)
    return confirmedWindow[key] ?? resolved[key]
  }

  /// Keep the active request, but discard unused suggestions before any
  /// further network I/O. User actions such as opening a table remain queued.
  func discardSuggestions() {
    let start = probing ? 1 : 0
    if queue.count > start { queue[start...].removeAll(where: \.automatic) }
  }

  /// Never infer a writable table from a name alone. Merge concurrent clicks,
  /// Return and a pending search for the same byte-exact name.
  func lookup(_ name: String, automatic: Bool = false, _ apply: @escaping Lookup) {
    guard ready, !closed, Self.validName(name) else {
      apply(.success(nil))
      return
    }
    if let kind = knownKind(name) {
      apply(.success(kind))
      return
    }
    guard !stopped else {
      apply(.failure(PierError(L("catalog.incomplete"))))
      return
    }
    let key = Data(name.utf8)
    if let index = queue.firstIndex(where: { $0.key == key }) {
      queue[index].callbacks.append(apply)
      if !automatic { queue[index].automatic = false }
      return
    }
    if automatic { discardSuggestions() }
    queue.append(Probe(name: name, key: key, automatic: automatic, callbacks: [apply]))
    nextLookup()
  }

  private func nextLookup() {
    guard !probing, !closed, !stopped, let probe = queue.first else { return }
    let name = probe.name
    if let kind = knownKind(name) {
      finishLookup(.success(kind))
      return
    }
    let verified = page?.verified == true
    probing = true
    send(["op": "catalogExact", "catalog": token, "name": name, "awaitIdentity": true]) {
      [weak self] response in
      guard let self, !self.closed, !self.stopped else { return }
      self.probing = false
      // An earlier server response cannot override the final typed index.
      // If the object is outside the visible page the helper now resolves it
      // locally, without running another SQL statement.
      if !verified && self.page?.verified == true {
        self.nextLookup()
        return
      }
      let result = Result<String?, Error> {
        let value = try response.get()
        if value is NSNull { return nil }
        guard let hit = value as? Object, SQL.sameName(hit.str("name"), name),
          ["table", "view"].contains(hit.str("kind"))
        else { throw PierError(L("ui.invalid_result")) }
        if self.resolved.count >= 256 { self.resolved.removeAll(keepingCapacity: true) }
        self.resolved[probe.key] = hit.str("kind")
        return hit.str("kind")
      }
      if !verified, case .success("view") = result { self.onView?(name) }
      self.finishLookup(result)
    }
  }

  private func finishLookup(_ result: Result<String?, Error>) {
    let callbacks = queue.removeFirst().callbacks
    for callback in callbacks where !closed && !stopped { callback(result) }
    nextLookup()
  }

  func stop() {
    guard !stopped && !closed else { return }
    stopped = true
    guard !token.isEmpty else {
      close()
      return
    }
    busy = false
    readID += 1
    queue.removeAll()
    send(["op": "catalogCancel", "catalog": token]) { [weak self] response in
      if case .failure(let error) = response { self?.fail(error) }
    }
  }

  func close() {
    guard !closed else { return }
    closed = true
    ready = false
    busy = false
    onClosing?()
    onClosing = nil
    onProgress = nil
    onView = nil
    onError = nil
    queue.removeAll()
    if !token.isEmpty {
      release()
    } else if !opening {
      onClose?(nil)
      onClose = nil
    }
  }

  private func release() {
    let completion = onClose
    onClose = nil
    send(["op": "catalogRelease", "catalog": token]) { result in
      if case .failure(let error) = result { completion?(error) } else { completion?(nil) }
    }
  }
}
