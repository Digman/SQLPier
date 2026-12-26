import Darwin
import Foundation

enum IPRegionFailure: Error {
  case incompatible, missing, rateLimited, changed
}

/// 同时绑定将要替换的文件和实际读取的旧库。检查与用户确认之间可能经过一次外部更新。
struct IPRegionTarget: Equatable, Sendable {
  let destination: URL
  let installed: URL
  private let identity: AtomicOutput.Identity?

  init(_ destination: URL) throws {
    self.destination = destination
    installed = IPRegionFile.installed(at: destination)
    identity = try AtomicOutput.Identity(AT_FDCWD, installed.path)
  }

  func check() throws {
    guard (try? Self(destination)) == self else { throw IPRegionFailure.changed }
  }
}

/// 两个地址族必须来自同一份目录响应。版本比较使用完整对象 ID，不依赖仓库最近提交。
struct IPRegionVersion: Codable, Equatable, Sendable {
  let ipv4: IPRegionFile
  let ipv6: IPRegionFile
  static let original = Self(ipv4: .ipv4, ipv6: .ipv6)
  var files: [IPRegionFile] { [ipv4, ipv6] }
  var byteCount: Int { ipv4.size + ipv6.size }
  var label: String {
    matches(.original) ? "6a53f6ac" : "IPv4 \(ipv4.blob.prefix(8))  ·  IPv6 \(ipv6.blob.prefix(8))"
  }
  var sizeLabel: String { String(format: "%.1f MiB", Double(byteCount) / 1_048_576) }

  func matches(_ other: Self) -> Bool {
    ipv4.blob == other.ipv4.blob && ipv6.blob == other.ipv6.blob
      && ipv4.size == other.ipv4.size && ipv6.size == other.ipv6.size
  }

  static func directory(_ data: Data) throws -> Self {
    struct Entry: Decodable {
      let name: String, type: String, sha: String, size: Int
      let target: String?, submodule_git_url: String?
    }
    let entries = try JSONDecoder().decode([Entry].self, from: data)
    func file(_ pinned: IPRegionFile) throws -> IPRegionFile {
      let matches = entries.filter { $0.name == "ip2region_v\(pinned.version).xdb" }
      guard matches.count == 1, let item = matches.first, item.type == "file",
        item.target == nil, item.submodule_git_url == nil else { throw PierError(L("ip.invalid")) }
      if item.sha == pinned.blob {
        guard item.size == pinned.size else { throw PierError(L("ip.invalid")) }
        return pinned
      }
      return IPRegionFile(version: pinned.version, size: item.size, blob: item.sha, sha256: "")
    }
    let version = try Self(ipv4: file(.ipv4), ipv6: file(.ipv6))
    try version.validate(local: false)
    return version
  }

  func validate(local: Bool) throws {
    func hex(_ value: String, length: Int) -> Bool {
      value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    for (file, pinned) in zip(files, IPRegionFile.files) {
      guard file.version == pinned.version, (524_545...100 * 1024 * 1024).contains(file.size),
        hex(file.blob, length: 40), file.blob != pinned.blob || file == pinned,
        (!local && file.sha256.isEmpty) || hex(file.sha256, length: 64)
      else { throw PierError(L("ip.invalid")) }
    }
  }

  // 旧版保持原始双 XDB 布局。新版把元数据与两个分段放在同一文件，避免多文件切换。
  private static let magic = Data("SPIP1\n".utf8)
  static let headerSize = 512
  func header() throws -> Data {
    try validate(local: true)
    var data = Self.magic + (try JSONEncoder().encode(self))
    guard data.count <= Self.headerSize else { throw PierError(L("ip.invalid")) }
    data.append(Data(repeating: 32, count: Self.headerSize - data.count))
    return data
  }

  static func read(_ input: FileHandle, size: Int) throws -> (Self, Int) {
    try input.seek(toOffset: 0)
    let data = try input.read(upToCount: headerSize) ?? Data()
    if data.starts(with: magic) {
      let version = try JSONDecoder().decode(Self.self, from: data.dropFirst(magic.count))
      try version.validate(local: true)
      guard version.byteCount + headerSize == size else { throw PierError(L("ip.invalid")) }
      return (version, headerSize)
    }
    guard size == original.byteCount else { throw PierError(L("ip.invalid")) }
    try input.seek(toOffset: 0)
    return (.original, 0)
  }
}
