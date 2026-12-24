import Darwin
import Foundation
import Security

/// A credential address is derived only from the installed application's own
/// favorites. A user-supplied file is never a source of Keychain lookups.
struct AceCredential: Hashable {
  let service: String
  let account: String

  func read() throws -> String? {
    #if SQLPIER_UI_TESTS
      if previewFolder != nil { throw CancellationError() }
    #endif
    let query: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service,
      kSecAttrAccount: account, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
    ]
    var raw: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &raw)
    if status == errSecItemNotFound { return nil }
    if status == errSecUserCanceled { throw CancellationError() }
    guard status == errSecSuccess, let data = raw as? Data,
      let text = String(data: data, encoding: .utf8)
    else { throw PierError(L("transfer.denied")) }
    return text
  }
}

enum AceFileError: LocalizedError, Equatable {
  case denied, missing, wrongFile, invalid
  case unreadable(Int32)

  static func openFailure(_ code: Int32) -> Self {
    switch code {
    case EPERM, EACCES: return .denied
    case ENOENT, ENOTDIR: return .missing
    case ELOOP: return .wrongFile
    default: return .unreadable(code)
    }
  }

  func message(installed: Bool) -> String {
    switch self {
    case .denied: return L("transfer.accessDenied")
    case .missing: return L(installed ? "transfer.missingAce" : "transfer.notInstalled")
    case .wrongFile: return L("transfer.wrongAceFile")
    case .invalid: return L("transfer.invalidAce")
    case .unreadable(let code): return L("transfer.readAceError", ["n": String(code)])
    }
  }

  var errorDescription: String? { message(installed: true) }
}

struct ConnectionSource {
  let document: String
  let title: String
  var credentials = [Int: AceCredential]()
  var skipped = [String]()
  var aceEndpoints: [Data]?
  var isInstalledAce = false
  var originalURL: URL?
  var isAce: Bool { aceEndpoints != nil }

  static var aceURL: URL {
    #if SQLPIER_UI_TESTS
      if let folder = previewFolder {
        // Foundation normalizes /private/var to /var, while F_GETPATH always
        // reports the physical directory for the private test fixture.
        guard let real = realpath(folder, nil) else { preconditionFailure() }
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
          .appendingPathComponent("Favorites.plist")
      }
    #endif
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(
        "Library/Containers/com.sequel-ace.sequel-ace/Data/Library/Application Support/Sequel Ace/Data/Favorites.plist"
      )
  }

  static func load(_ source: URL, installedAce: Bool = false) throws -> Self {
    if installedAce && source.path != aceURL.path { throw AceFileError.wrongFile }
    let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
      let code = errno
      if installedAce { throw AceFileError.openFailure(code) }
      throw PierError(L("transfer.invalid"))
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      if installedAce { throw AceFileError.wrongFile }
      throw PierError(L("transfer.invalid"))
    }
    if installedAce {
      // Check the opened descriptor, including redirects through a parent directory.
      var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
      guard info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o022 == 0,
        fcntl(fd, F_GETPATH, &path) == 0,
        path.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }) == aceURL.path
      else { throw AceFileError.wrongFile }
    }
    let plist = installedAce || source.pathExtension.lowercased() == "plist"
    let cap = plist ? 12 << 20 : 4 << 20
    let bytes: Data
    do {
      guard info.st_size <= cap, let data = try handle.read(upToCount: cap + 1), data.count <= cap
      else { throw PierError(L("transfer.invalid")) }
      bytes = data
    } catch {
      if installedAce { throw AceFileError.invalid }
      throw error
    }
    if plist {
      guard installedAce else {
        return try ace(bytes, title: source.lastPathComponent, local: false)
      }
      var parsed: Self
      do { parsed = try ace(bytes, title: "Sequel Ace", local: true) } catch {
        throw AceFileError.invalid
      }
      parsed.originalURL = source
      return parsed
    }
    guard let document = String(data: bytes, encoding: .utf8) else {
      throw PierError(L("transfer.invalid"))
    }
    return Self(document: document, title: source.lastPathComponent)
  }

  static func ace(_ data: Data, title: String, local: Bool) throws -> Self {
    guard
      let payload = try? PropertyListSerialization.propertyList(from: data, format: nil) as? Object
    else { throw PierError(L("transfer.invalid")) }
    let original = (payload["Favorites Root"] as? Object)?["Children"] as? [Object]
    let exported = payload["SPConnectionFavorites"] as? [Object]
    guard let roots = local ? original : (exported ?? original) else {
      throw PierError(L("transfer.invalid"))
    }
    var parser = AceReader(local: local)
    try parser.visit(roots, parent: "", depth: 0)
    let object: Object = [
      "format": "sqlpier.connections/1", "folders": parser.folders, "connections": parser.rows,
    ]
    let encoded = try JSONSerialization.data(
      withJSONObject: object, options: [.withoutEscapingSlashes])
    guard encoded.count <= 4 << 20 else { throw PierError(L("transfer.invalid")) }
    let endpoints = try parser.rows.map { row in
      try JSONSerialization.data(
        withJSONObject: [
          row.str("host").lowercased(), row.num("port"), row.str("user"), row.str("database"),
          row.flag("tls"), row.str("ca"), row.str("ssh"),
        ] as [Any])
    }
    return Self(
      document: String(decoding: encoded, as: UTF8.self), title: title,
      credentials: parser.credentials.filter { parser.addressCounts[$0.value] == 1 },
      skipped: parser.skipped,
      aceEndpoints: endpoints, isInstalledAce: local)
  }

  /// An export can narrow the selection but cannot supply any Keychain address.
  /// Require a single endpoint on both sides, even if the names happen to match.
  func matchedCredentials(from installed: Self) -> [Int: AceCredential] {
    guard installed.isInstalledAce, let source = aceEndpoints, let local = installed.aceEndpoints
    else { return [:] }
    func unique(_ keys: [Data]) -> [Data: Int] {
      Dictionary(zip(keys, keys.indices), uniquingKeysWith: { _, _ in -1 })
    }
    let targets = unique(local)
    var matched = [Int: AceCredential]()
    for (address, index) in unique(source) where index >= 0 {
      if let i = targets[address], i >= 0, let credential = installed.credentials[i] {
        matched[index] = credential
      }
    }
    return matched
  }
}

private struct AceReader {
  let local: Bool
  var folders = [Object]()
  var rows = [Object]()
  var skipped = [String]()
  var credentials = [Int: AceCredential]()
  var addressCounts = [AceCredential: Int]()
  private var seen = 0
  private var groups = [String: String]()
  init(local: Bool) { self.local = local }

  mutating func visit(_ nodes: [Object], parent: String, depth: Int) throws {
    guard depth <= 32 else { throw PierError(L("transfer.invalid")) }
    for node in nodes {
      seen += 1
      guard seen <= 5000 else { throw PierError(L("transfer.invalid")) }
      if let children = node["Children"] as? [Object] {
        let name = node.str("Name").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw PierError(L("transfer.invalid")) }
        let key = parent + "\u{0}" + name.lowercased()
        let id = groups[key] ?? "folder-" + UUID().uuidString
        if groups[key] == nil {
          folders.append(["id": id, "name": name, "parent": parent])
          groups[key] = id
        }
        try visit(children, parent: id, depth: depth + 1)
      } else {
        do { try add(node, parent: parent) } catch {
          skipped.append(node.str("name") + " · " + error.localizedDescription)
        }
      }
    }
  }

  private mutating func add(_ node: Object, parent: String) throws {
    func text(_ name: String) -> String {
      if let n = node[name] as? NSNumber { return n.stringValue }
      return node.str(name)
    }
    func on(_ name: String) throws -> Bool {
      if node[name] == nil { return false }
      switch text(name).lowercased() {
      case "1", "true", "yes": return true
      case "0", "false", "no": return false
      default: throw PierError(L("transfer.invalidField"))
      }
    }
    let kind = node["type"] == nil ? 0 : Int(text("type"))
    let host = text("host")
    let user = text("user")
    let database = text("database")
    // Include unsupported leaves in the uniqueness check. They may still own
    // the same Keychain entry as an otherwise importable favorite.
    var credential: AceCredential?
    if local, let identifier = Int64(text("id")), !text("name").isEmpty {
      let address = AceCredential(
        service: "Sequel Ace : \(text("name")) (\(identifier))",
        account: "\(user)@\(host)/\(database)")
      addressCounts[address, default: 0] += 1
      credential = address
    }
    let name = text("name").trimmingCharacters(in: .whitespacesAndNewlines)
    let port = text("port").isEmpty ? 3306 : Int(text("port"))
    guard kind == 0 || kind == 2, try !on("useAWSIAMAuth") else {
      throw PierError(L("transfer.unsupported"))
    }
    guard node["timeZoneMode"] == nil || text("timeZoneMode") == "0" else {
      throw PierError(L("transfer.customZone"))
    }
    guard try !on("enableClearTextPlugin") else { throw PierError(L("transfer.plugin")) }
    guard let port, (1...65535).contains(port), !name.isEmpty,
      !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !host.isEmpty, host.range(of: "[^a-zA-Z0-9._:-]", options: .regularExpression) == nil,
      name.rangeOfCharacter(from: .controlCharacters) == nil
    else { throw PierError(L("transfer.invalidField")) }
    let tls = try on("useSSL")
    if tls, try on("sslKeyFileLocationEnabled") || on("sslCertificateFileLocationEnabled") {
      throw PierError(L("transfer.clientTLS"))
    }
    var record: Object = [
      "name": name, "user": user, "host": host, "database": database, "port": port, "tls": tls,
      "mode": text("schemaLoadingMode") == "2" ? "Manual" : "Auto",
      "folder": parent,
    ]
    if tls, try on("sslCACertFileLocationEnabled") {
      let ca = text("sslCACertFileLocation")
      guard !ca.isEmpty else { throw PierError(L("transfer.invalidField")) }
      record["ca"] = (ca as NSString).expandingTildeInPath
    }
    if kind == 2 {
      let sshHost = text("sshHost")
      let sshUser = text("sshUser")
      let target = (sshUser.isEmpty ? "" : sshUser + "@") + sshHost
      guard !tls, !sshHost.isEmpty, ["", "22"].contains(text("sshPort")),
        try !on("sshKeyLocationEnabled"), !target.hasPrefix("-"),
        target.range(of: "[^a-zA-Z0-9._@-]", options: .regularExpression) == nil
      else { throw PierError(L("transfer.sshUnsupported")) }
      record["ssh"] = target
    }
    credentials[rows.count] = credential
    rows.append(record)
  }
}
