import CryptoKit
import Darwin
import Foundation

struct IPRegion {
  let area: String
  let isp: String

  init?(_ record: String) {
    let fields = record.split(separator: "|", omittingEmptySubsequences: false)
    guard fields.count == 5, !record.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
    var names = [Substring]()
    for name in fields.prefix(3) where name != "0" && !name.isEmpty && names.last != name {
      names.append(name)
    }
    guard !names.isEmpty else { return nil }
    area = names.first == "Reserved" ? L("ip.reserved") : names.joined(separator: " · ")
    isp = fields[3] == "0" || names.last == fields[3] ? "" : String(fields[3])
  }
}

/// 每份 XDB 的 Git 对象标识来自官方目录；内置版本另有预先固定的 SHA-256。
struct IPRegionFile: Codable, Equatable, Sendable {
  let version: Int
  let size: Int
  let blob: String
  let sha256: String

  static let ipv4 = Self(version: 4, size: 11_124_956,
    blob: "0a83942b83ee09a0d9abb632ef63775a417ccbfd",
    sha256: "6521281ff8f6a9c03559cf8b140fc7d7e884e1d56fb439cc3e32dc533c8aea4e")
  static let ipv6 = Self(version: 6, size: 37_283_723,
    blob: "a65bdc5ab95f9eb03b58e61462a52a47bea2eaaa",
    sha256: "ff19d609aed160428dc1070af2a9bcd1ddefbb2e74704086f6da701e4ef586f4")
  static let files = [ipv4, ipv6]
  static let byteCount = ipv4.size + ipv6.size
  static let location: URL = {
    let root: URL
    if let custom = ProcessInfo.processInfo.environment["SQLPIER_HOME"], custom.hasPrefix("/") {
      root = URL(fileURLWithPath: custom, isDirectory: true)
    } else {
      root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/SQLPier")
    }
    return root.appendingPathComponent("IPRegion/ip2region.xdb", isDirectory: false)
  }()

  /// 新版使用稳定文件名。仅在新文件不存在时回退到旧版本，不改写旧文件。
  static func installed(at destination: URL = location) -> URL {
    let legacy = destination.deletingLastPathComponent().appendingPathComponent("ip2region-6a53f6ac.xdb")
    var info = stat()
    if lstat(destination.path, &info) != 0, errno == ENOENT,
      lstat(legacy.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { return legacy }
    return destination
  }

  /// 下载时核对 Git 对象标识；本地 SHA-256 用于后续重开时检测损坏，不代表上游签名。
  func verified(_ input: FileHandle, progress: Progress) throws -> (file: Self, index: Int) {
    let invalid = PierError(L("ip.invalid"))
    var digest = SHA256(), object = Insecure.SHA1()
    object.update(data: Data("blob \(size)\0".utf8))
    let header = try input.readBlock(20)
    let start = header.little32(8), end = header.little32(12)
    let stride = version == 4 ? 14 : 38
    guard header.little16(0) == 3, header.little16(16) == version, header.little16(18) == 4,
      start >= Self.dataStart, start <= end, end + stride == size, (end - start).isMultiple(of: stride)
    else { throw IPRegionFailure.incompatible }
    digest.update(data: header)
    object.update(data: header)
    var remaining = size - header.count
    while remaining > 0 {
      if progress.isCancelled || Task.isCancelled { throw CancellationError() }
      let chunk = try input.readBlock(min(256 << 10, remaining))
      digest.update(data: chunk)
      object.update(data: chunk)
      remaining -= chunk.count
    }
    let checksum = digest.finalize().map { String(format: "%02x", $0) }.joined()
    guard sha256.isEmpty || checksum == sha256,
      object.finalize().map({ String(format: "%02x", $0) }).joined() == blob else { throw invalid }
    return (Self(version: version, size: size, blob: blob, sha256: checksum), start)
  }

  private static let dataStart = 256 + 65536 * 8

  /// 新库发布前检查向量、段边界及记录格式；旧版和重开时已有 SHA-256，不重复全量解析。
  func checkLayout(_ input: FileHandle, index: Int, progress: Progress) throws {
    let width = version == 4 ? 4 : 16, stride = width * 2 + 6
    try input.seek(toOffset: 256)
    let vectors = try input.readBlock(Self.dataStart - 256)
    var populated = false
    for i in Swift.stride(from: 0, to: vectors.count, by: 8) {
      let low = vectors.little32(i), high = vectors.little32(i + 4)
      if low == 0 && high == 0 { continue }
      guard low >= index, low <= size - stride, low <= high, high <= size,
        (low - index).isMultiple(of: stride), (high - index).isMultiple(of: stride)
      else { throw IPRegionFailure.incompatible }
      populated = true
    }
    guard populated else { throw IPRegionFailure.incompatible }
    let records = try input.readBlock(index - Self.dataStart)
    // IPv4 按小端存储，IPv6 按网络字节序存储。二分查找要求各段有序且互不重叠。
    var previous = [UInt8]()
    var remaining = size - index
    while remaining > 0 {
      if progress.isCancelled || Task.isCancelled { throw CancellationError() }
      let block = try input.readBlock(min(remaining, stride * 4096))
      for row in Swift.stride(from: 0, to: block.count, by: stride) {
        var order = 0, next = previous.isEmpty ? 1 : 0
        if previous.isEmpty { previous = Array(repeating: 0, count: width) }
        for i in 0..<width {
          let pos = row + (version == 4 ? 3 - i : i)
          let low = block[pos], high = block[pos + width]
          if order == 0 { order = Int(high) - Int(low) }
          if next == 0 { next = Int(low) - Int(previous[i]) }
          previous[i] = high
        }
        guard order >= 0, next > 0 else { throw IPRegionFailure.incompatible }
        let count = block.little16(row + stride - 6)
        let offset = block.little32(row + stride - 4) - Self.dataStart
        guard count > 0, offset >= 0, offset + count <= records.count else { throw IPRegionFailure.incompatible }
        let bytes = records[offset..<(offset + count)]
        guard bytes.lazy.filter({ $0 == 124 }).count == 4, String(bytes: bytes, encoding: .utf8) != nil
        else { throw IPRegionFailure.incompatible }
      }
      remaining -= block.count
    }
  }

  /// 按前两个字节定位向量，随后只读二分查找命中的小块。所有偏移均相对当前库。
  func lookup(_ ip: [UInt8], in file: FileHandle, base: Int, index: Int) throws -> IPRegion? {
    let width = version == 4 ? 4 : 16, stride = width * 2 + 6
    guard ip.count == width else { return nil }
    func read(_ offset: Int, _ count: Int) throws -> Data {
      try file.seek(toOffset: UInt64(base + offset))
      return try file.readBlock(count)
    }
    let vector = try read(256 + (Int(ip[0]) * 256 + Int(ip[1])) * 8, 8)
    let start = vector.little32(0), end = vector.little32(4)
    guard start >= index, start <= end, end <= size,
      (start - index).isMultiple(of: stride), (end - index).isMultiple(of: stride) else { return nil }
    // 最后一个向量的结束位置可以恰好是文件末尾。
    var low = 0, high = (min(end, size - stride) - start) / stride
    while low <= high {
      let mid = (low + high) / 2
      let row = try read(start + mid * stride, stride)
      func compare(_ offset: Int) -> Int {
        for i in ip.indices {
          let other = row[offset + (version == 4 ? 3 - i : i)]
          if ip[i] != other { return Int(ip[i]) - Int(other) }
        }
        return 0
      }
      if compare(0) < 0 { high = mid - 1 }
      else if compare(width) > 0 { low = mid + 1 }
      else {
        let length = row.little16(width * 2), offset = row.little32(width * 2 + 2)
        guard length > 0, offset >= Self.dataStart, offset + length <= index,
          let record = String(exactBytes: try read(offset, length)) else { return nil }
        return IPRegion(record)
      }
    }
    return nil
  }
}

private extension Data {
  func little16(_ i: Int) -> Int { Int(self[i]) | Int(self[i + 1]) << 8 }
  func little32(_ i: Int) -> Int { little16(i) | little16(i + 2) << 16 }
}

private extension FileHandle {
  func readBlock(_ count: Int) throws -> Data {
    guard let data = try read(upToCount: count), data.count == count else { throw PierError(L("ip.invalid")) }
    return data
  }
}

/// 每个开关周期共享一个已验证的只读文件。校验和查找只从后台调用，锁保护游标和有限缓存。
final class IPRegionStore: @unchecked Sendable {
  private let lock = NSLock()
  private let url: URL
  private var file: FileHandle?
  private var indexes = [Int]()
  private var version = IPRegionVersion.original
  private var offset = 0
  private var modified = Date.distantPast
  private var cache = [[UInt8]: IPRegion]()
  private var unavailable = false

  init(url: URL = IPRegionFile.installed()) { self.url = url }

  struct Details: Equatable, Sendable {
    let version: IPRegionVersion
    let modified: Date
  }

  @discardableResult
  func prepare(progress: Progress) throws -> Details {
    try lock.withLock {
      try openIfNeeded(progress)
      return Details(version: version, modified: modified)
    }
  }

  private func openIfNeeded(_ progress: Progress) throws {
    if file != nil { return }
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else {
      if errno == ENOENT { throw IPRegionFailure.missing }
      throw PierError(L("ip.invalid"))
    }
    try load(FileHandle(fileDescriptor: fd, closeOnDealloc: true), progress: progress)
  }

  /// 发布前从只读暂存句柄构建全新的查询器。改名成功后沿用同一文件，不再依赖路径重开。
  init(staged input: FileHandle, destination: URL, expected: IPRegionVersion, progress: Progress) throws {
    url = destination
    try load(input, progress: progress)
    guard expected == version else { throw PierError(L("ip.invalid")) }
  }

  private func load(_ input: FileHandle, progress: Progress) throws {
    var info = stat()
    guard fstat(input.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG
    else { throw PierError(L("ip.invalid")) }
    (version, offset) = try IPRegionVersion.read(input, size: Int(info.st_size))
    indexes = try version.files.map { try $0.verified(input, progress: progress).index }
    modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
    file = input
  }

  func lookup(_ ip: [UInt8]) throws -> IPRegion? {
    try lock.withLock {
      if unavailable { throw PierError(L("ip.invalid")) }
      if let hit = cache[ip] { return hit }
      do {
        if file == nil { try openIfNeeded(Progress(totalUnitCount: 1)) }
        let v4 = ip.count == 4, slot = v4 ? 0 : 1
        guard let file, let result = try version.files[slot].lookup(ip, in: file,
          base: offset + (v4 ? 0 : version.ipv4.size), index: indexes[slot]) else { return nil }
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        cache[ip] = result
        return result
      } catch {
        unavailable = true
        throw error
      }
    }
  }
}
