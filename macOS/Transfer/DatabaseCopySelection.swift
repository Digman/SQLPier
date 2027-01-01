import Foundation

enum CopyMode: String, CaseIterable { case full, schema, data }
enum CopyExisting: String, CaseIterable { case keep, skip, rebuild }
enum CopyConflict: String, CaseIterable { case skip, update, stop }

/// Exact server names retain their original UTF-8 bytes. The complement form
/// represents an entire database without enumerating every browser page.
final class CopyMapping {
  let source: String
  var target: String
  private(set) var all = false
  private var changes = [Data: String]()
  private var overrides = [Data: (String, CopyConflict)]()
  private(set) var total: Int?

  /// 只用同一版本的完整目录校正选择；搜索结果和未加载的分页不能删除用户选择。
  func reconcile(_ names: [String]) -> Bool {
    total = names.count
    guard !changes.isEmpty || !overrides.isEmpty else { return false }
    let live = Set(names.map { Data($0.utf8) })
    let previous = changes.count
    changes = changes.filter { live.contains($0.key) }
    overrides = overrides.filter { live.contains($0.key) }
    return !all && previous != changes.count
  }

  init(_ source: String) {
    self.source = source
    target = source
  }

  var included: Bool { all ? total != changes.count : !changes.isEmpty }
  var partial: Bool { included && (all ? !changes.isEmpty : changes.count != total) }
  var selectedCount: Int? { all ? total.map { max(0, $0 - changes.count) } : changes.count }

  func contains(_ name: String) -> Bool { all != (changes[Data(name.utf8)] != nil) }

  func set(_ name: String, _ selected: Bool) {
    changes[Data(name.utf8)] = selected == all ? nil : name
  }

  func selectAll(_ enabled: Bool) {
    all = enabled
    changes.removeAll()
  }

  func invert() { all.toggle() }

  func policy(_ name: String) -> CopyConflict? { overrides[Data(name.utf8)]?.1 }

  func setPolicy(_ policy: CopyConflict?, for name: String) {
    overrides[Data(name.utf8)] = policy.map { (name, $0) }
  }

  func request(merge: Bool) throws -> Object {
    guard included, CatalogDirectory.validName(target), !target.hasSuffix(" "),
      !target.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { throw PierError(L("copy.invalid")) }
    var fields: Object = ["from": source, "to": target]
    fields[all ? "except" : "tables"] = changes.values.sorted {
      $0.utf8.lexicographicallyPrecedes($1.utf8)
    }
    if merge {
      var conflicts = [String: String]()
      for (name, policy) in overrides.values where contains(name) {
        guard conflicts.updateValue(policy.rawValue, forKey: name) == nil else {
          throw PierError(L("copy.ambiguous"))
        }
      }
      fields["conflicts"] = conflicts
    }
    return fields
  }
}

struct CopyOptions {
  var mode = CopyMode.full
  var existing = CopyExisting.keep
  var conflict = CopyConflict.skip
  var create = false

  var merging: Bool { mode != .schema && existing == .keep }

  func spec(source: Object, target: Object, mappings: [CopyMapping]) throws -> Object {
    guard !source.lite, !target.lite, !target.flag("readonly") else { throw PierError(L("copy.readonly")) }
    let selected = mappings.filter(\.included)
    guard !selected.isEmpty else { throw PierError(L("copy.empty")) }
    let targets = Set(selected.map { Data($0.target.utf8) })
    guard targets.count == selected.count,
      source.executionID != target.executionID || !selected.contains(where: { targets.contains(Data($0.source.utf8)) })
    else { throw PierError(L("copy.overlap")) }
    func endpoint(_ profile: Object) -> Object {
      ["id": profile.executionID, "revision": profile.num("revision")]
    }
    return ["source": endpoint(source), "target": endpoint(target),
      "mappings": try selected.map { try $0.request(merge: merging) },
      "mode": mode.rawValue, "existing": existing.rawValue,
      "create": create && mode != .data, "conflict": conflict.rawValue]
  }
}

/// Load the selected database only. A cache hit or an incomplete name scan
/// never authorizes a table selection. Close a late subscription on cancellation.
final class CopyCatalog {
  private let directory: CatalogDirectory
  private var names = [String]()
  private var version: Int?
  var completion: ((Result<[String], Error>) -> Void)?

  init(source: Object, database: String, send: @escaping CatalogReader.Sender = RPC.catalog) {
    directory = CatalogDirectory(source, database: database, refresh: true, send: send)
    directory.onError = { [weak self] in self?.finish(.failure($0)) }
    directory.onProgress = { [weak self] in self?.read() }
  }

  func start() { directory.start() }

  func close() {
    completion = nil
    directory.close()
  }

  private func finish(_ result: Result<[String], Error>) {
    let callback = completion
    close()
    callback?(result)
  }

  private func read() {
    directory.read(query: "", starts: [names.count, 0, 0], anchor: "", limit: 500) { [weak self] page in
      guard let self else { return }
      if let issue = page.error { finish(.failure(PierError(issue))); return }
      guard page.finished else { return }
      let tables = page.groups[0]
      guard page.verified, page.namesReady, tables.start == names.count,
        version == nil || version == page.version
      else { finish(.failure(PierError(L("schema.incomplete")))); return }
      version = page.version
      names.append(contentsOf: tables.names)
      if names.count == tables.total {
        finish(.success(names))
      } else {
        read()
      }
    }
  }
}
