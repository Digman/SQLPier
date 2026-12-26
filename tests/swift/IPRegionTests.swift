import CryptoKit
import Foundation
import XCTest

@testable import SQLPier

/// 两个大小不同的合成 XDB，无网络依赖，能识别分段偏移或缓存切换错误。
private enum UpdateFixture {
  static func data(_ v: Int, mode: String) -> Data {
    let badFormat = mode == "format" && v == 6
    let record = Data((badFormat ? "changed|schema" : "Test|Zone|City-\(v)|Provider|XX").utf8)
    let start = 256 + 65536 * 8, step = v == 4 ? 14 : 38
    let index = start + record.count + (v == 6 ? 33 : 0)
    let unordered = mode == "unordered" && v == 6
    var bytes = Data(count: index + (unordered ? 2 : 1) * step)
    func put(_ n: Int, _ offset: Int, _ length: Int = 4) {
      for i in 0..<length { bytes[offset + i] = UInt8(truncatingIfNeeded: n >> (8 * i)) }
    }
    put(mode == "v2" ? 2 : 3, 0, 2)
    put(index, 8); put(index, 12); put(v, 16, 2); put(4, 18, 2)
    let vector = 256 + (1 * 256 + 2) * 8
    put(index, vector); put(index, vector + 4)
    bytes.replaceSubrange(start..<(start + record.count), with: record)
    let width = v == 4 ? 4 : 16
    for i in 0..<width { bytes[index + width + i] = 255 }
    put(record.count, index + step - 6, 2); put(start, index + step - 4)
    if mode == "reversed" && v == 4 {
      put(2, index); put(1, index + width)
    }
    if unordered {
      put(index + step, 12); put(index + step, vector + 4)
      bytes[index] = 2
      bytes.replaceSubrange(index + step..<bytes.count, with: bytes[index..<(index + step)])
      bytes[index + step] = 1
    }
    return bytes
  }

  static func entry(_ v: Int, mode: String) -> Object {
    let bytes = data(v, mode: mode)
    let blob = Insecure.SHA1.hash(data: Data("blob \(bytes.count)\0".utf8) + bytes)
    return ["name": "ip2region_v\(v).xdb", "type": "file", "size": bytes.count,
      "sha": blob.map { String(format: "%02x", $0) }.joined(), "download_url": "https://invalid.invalid/test"]
  }
}

/// 自定义 URLProtocol 只从测试夹具返回数据，绝不走网络。
private final class IPFixtureProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    guard let url = request.url, url.host == "api.github.com", url.scheme == "https",
      url.query == nil, request.httpMethod == "GET", request.httpBody == nil,
      request.value(forHTTPHeaderField: "Authorization") == nil,
      request.value(forHTTPHeaderField: "Cookie") == nil
    else { XCTFail("Unexpected request"); client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
    let mode = request.value(forHTTPHeaderField: "X-Fixture") ?? ""
    let base = "/repos/lionsoul2014/ip2region/"
    if ["new", "tamper", "format", "v2", "reversed", "unordered", "broken", "rate", "original"].contains(mode) {
      var data: Data
      if url.path == base + "contents/data" {
        let entries: [Object] = mode == "original" ? IPRegionFile.files.map {
          ["name": "ip2region_v\($0.version).xdb", "size": $0.size, "type": "file", "sha": $0.blob]
        } : [4, 6].map { UpdateFixture.entry($0, mode: mode) }
        data = try! JSONSerialization.data(withJSONObject: Array(entries.reversed()))
      } else if let v = [4, 6].first(where: { url.path == base + "git/blobs/" + UpdateFixture.entry($0, mode: mode).str("sha") }) {
        data = UpdateFixture.data(v, mode: mode)
        if mode == "tamper" && v == 6 { data[20] ^= 1 }
        if mode == "broken" && v == 6 { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
      } else { XCTFail("Unexpected path"); client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
      let response = HTTPURLResponse(url: url, statusCode: mode == "rate" ? 429 : 200, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Length": String(data.count)])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    guard let spec = IPRegionFile.files.first(where: { url.path == base + "git/blobs/" + $0.blob })
    else { XCTFail("Unexpected path"); client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
    if mode == "offline" { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
    if mode == "delay" {
      NotificationCenter.default.post(name: Notification.Name("IPFixture.started"), object: nil)
      return
    }
    let status = mode == "denied" ? 403 : 200
    let size = mode == "real" ? spec.size : 20
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Length": String(size)])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if mode == "real", let path = ProcessInfo.processInfo.environment["SQLPIER_TEST_XDB"] {
      do {
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path).appendingPathComponent("ip2region_v\(spec.version).xdb"))
        defer { try? file.close() }
        while let block = try file.read(upToCount: 256 << 10), !block.isEmpty {
          client?.urlProtocol(self, didLoad: block)
        }
      } catch { client?.urlProtocol(self, didFailWithError: error); return }
    } else { client?.urlProtocol(self, didLoad: Data(count: size)) }
    client?.urlProtocolDidFinishLoading(self)
  }
}

final class IPRegionTests: XCTestCase {
  private func folder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    addTeardownBlock { try FileManager.default.removeItem(at: url) }
    return url
  }

  private func config(_ mode: String) -> URLSessionConfiguration {
    let session = IPRegionDownload.configuration()
    session.protocolClasses = [IPFixtureProtocol.self]
    session.httpAdditionalHeaders = ["X-Fixture": mode]
    return session
  }

  func testNamesAddressClassesAndOriginalValue() throws {
    let store = IPRegionStore(url: try folder().appendingPathComponent("absent"))
    func hover(_ raw: String, _ name: String = "client_ip", enabled: Bool = true) -> CellPreview {
      CellPreview(raw, name: name, zone: .current, prettyJSON: true, regions: enabled ? store : nil)
    }
    for name in ["ip", "client_ip", "audit.last_ip", "loginIP", "registerIp", "source_ip_address", "ipAddress", "ip_addr"] {
      let item = hover("3232235876", name)
      XCTAssertEqual(item.kind, "IPv4", name)
      XCTAssertEqual(item.body, L("ip.private"))
      XCTAssertEqual(item.footnote, "3232235876 → 192.168.1.100")
    }
    for name in ["id", "order_id", "ZIP", "SHIP", "amount", "client_ip_id", "ip_count", "shipping"] {
      XCTAssertEqual(hover("3232235876", name).body, "3232235876", name)
    }
    for name in ["version.client_ip", "version_server_ip", "version.address"] {
      XCTAssertEqual(hover("10.0.0.1", name).body, L("ip.private"), name)
    }
    for name in ["software_version", "version_number", "appVersion", "appVer", "build", "client_ver", "版本号"] {
      XCTAssertEqual(hover("1.2.3.4", name).body, "1.2.3.4", name)
    }
    XCTAssertEqual(hover("1797997900", "create_time").kind, L("preview.seconds"))
    XCTAssertEqual(hover("127.0.0.1", enabled: false).body, "127.0.0.1")
    XCTAssertEqual(hover("127.0.0.1").footnote, "127.0.0.1")
    XCTAssertEqual(hover("::1").body, L("ip.loopback"))
    XCTAssertEqual(hover("::ffff:10.0.0.1").body, L("ip.private"))
    XCTAssertEqual(hover("fe80::1").body, L("ip.linkLocal"))
    XCTAssertEqual(hover("fd12::123").body, L("ip.private"))
    XCTAssertEqual(hover("100.64.0.1").body, L("ip.shared"))
    XCTAssertEqual(hover("224.0.0.1").body, L("ip.multicast"))
    XCTAssertEqual(hover("192.0.2.1").body, L("ip.reserved"))
    XCTAssertEqual(hover("8.8.8.8").body, L("ip.invalid"))
    for invalid in ["4294967296", "-1", "0001", "127.1", "127.0.0.1:80", "a.b.c.d", "localhost", "1.2.3.4\0x", "::1%en0", "[::1]", "1.2.3.4/16"] {
      XCTAssertNil(PreviewIP(invalid, column: "ip", type: ""), invalid)
    }
    XCTAssertEqual(PreviewIP("4294967295", column: "a", type: "INET4")?.bytes, [255, 255, 255, 255])
    XCTAssertEqual(IPRegion("中国|北京市|北京市|0|CN")?.area, "中国 · 北京市")
    XCTAssertEqual(IPRegion("Canada|0|0|0|CA")?.isp, "")
    XCTAssertNil(IPRegion("0|0|0|0|0"))
    XCTAssertNil(IPRegion("bad|format"))
  }

  func testBinaryLookupAndCorruption() throws {
    let root = try folder()
    for v in [4, 6] {
      let record = Data("中国|浙江省|杭州市|示例|CN".utf8)
      let addr = try XCTUnwrap(PreviewIP(v == 4 ? "1.2.3.4" : "102:304::5", column: "ip", type: ""))
      let position = 256 + 65536 * 8, index = position + record.count
      let stride = v == 4 ? 14 : 38
      var bytes = Data(count: index + stride * 2)
      func set(_ offset: Int, _ value: Int, _ n: Int = 4) {
        for i in 0..<n { bytes[offset+i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
      }
      set(0, 3, 2); set(8, index); set(12, index + stride); set(16, v, 2); set(18, 4, 2)
      let vector = 256 + 258 * 8
      set(vector, index); set(vector+4, index+stride)
      bytes.replaceSubrange(position..<index, with: record)
      let encoded = v == 4 ? Array(addr.bytes.reversed()) : addr.bytes
      let row = index + stride
      bytes.replaceSubrange(row..<(row + encoded.count * 2), with: encoded + encoded)
      set(row + stride - 6, record.count, 2); set(row + stride - 4, position)
      let object = Data("blob \(bytes.count)\0".utf8) + bytes
      let spec = IPRegionFile(version: v, size: bytes.count,
        blob: Insecure.SHA1.hash(data: object).map { String(format: "%02x", $0) }.joined(),
        sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
      let url = root.appendingPathComponent("v\(v)")
      func check(_ data: Data, valid: Bool) throws {
        try data.write(to: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let progress = Progress(totalUnitCount: 1)
        if valid { XCTAssertEqual(try spec.verified(file, progress: progress).index, index) }
        else { XCTAssertThrowsError(try spec.verified(file, progress: progress).index) }
        let result = try spec.lookup(addr.bytes, in: file, base: 0, index: index)
        XCTAssertEqual(result?.area, valid ? "中国 · 浙江省 · 杭州市" : nil)
        XCTAssertEqual(result?.isp, valid ? "示例" : nil)
      }
      try check(bytes, valid: true)
      set(row + stride - 4, index + 10)
      try check(bytes, valid: false)
      set(vector, 0)
      try check(bytes, valid: false)
      set(vector, index); set(vector + 4, Int(UInt32.max))
      try check(bytes, valid: false)
    }
  }

  func testCheckComparesBothObjectsAndIgnoresUnrelatedChanges() async throws {
    let pinned = try await IPRegionDownload.latest(configuration: config("original"))
    XCTAssertTrue(pinned.matches(.original))
    let update = try await IPRegionDownload.latest(configuration: config("new"))
    XCTAssertFalse(update.matches(.original))
    XCTAssertFalse(IPRegionVersion(ipv4: pinned.ipv4, ipv6: update.ipv6).matches(.original))
    XCTAssertEqual(IPRegionDownload.request().url?.path, "/repos/lionsoul2014/ip2region/contents/data")
    let v4 = UpdateFixture.entry(4, mode: "new"), v6 = UpdateFixture.entry(6, mode: "new")
    func decode(_ entries: [Object]) throws -> IPRegionVersion {
      try IPRegionVersion.directory(JSONSerialization.data(withJSONObject: entries))
    }
    XCTAssertThrowsError(try decode([v4]))
    XCTAssertThrowsError(try decode([v4, v6, v4]))
    for (key, value) in [("sha", "../unexpected" as Any), ("size", -1), ("size", Int.max),
      ("target", "elsewhere"), ("type", "dir")] {
      var bad = v4
      bad[key] = value
      XCTAssertThrowsError(try decode([bad, v6]))
    }
    do {
      _ = try await IPRegionDownload.latest(configuration: config("rate"))
      XCTFail("Expected rate limit")
    } catch IPRegionFailure.rateLimited {}
  }

  func testManualUpdateReopensBothFamiliesAndDetectsLocalDamage() async throws {
    let root = try folder(), dest = root.appendingPathComponent("ip2region.xdb")
    let legacy = root.appendingPathComponent("ip2region-6a53f6ac.xdb")
    try Data("legacy".utf8).write(to: legacy)
    XCTAssertEqual(IPRegionFile.installed(at: dest), legacy)
    let remote = try await IPRegionDownload.latest(configuration: config("new"))
    let download = IPRegionDownload(version: remote)
    let store = try await download.install(at: dest, configuration: config("new"))
    XCTAssertEqual(IPRegionFile.installed(at: dest), dest)
    XCTAssertEqual(try Data(contentsOf: legacy), Data("legacy".utf8))
    XCTAssertEqual(download.progress.completedUnitCount, Int64(remote.byteCount))
    for reader in [store, IPRegionStore(url: dest)] {
      let details = try reader.prepare(progress: Progress(totalUnitCount: 1))
      XCTAssertTrue(details.version.matches(remote))
      XCTAssertTrue(details.version.files.allSatisfy { $0.sha256.count == 64 })
      XCTAssertEqual(try reader.lookup([1, 2, 3, 4])?.area, "Test · Zone · City-4")
      XCTAssertEqual(try reader.lookup([1, 2] + Array(repeating: 0, count: 14))?.area, "Test · Zone · City-6")
    }
    var bytes = try Data(contentsOf: dest)
    bytes[IPRegionVersion.headerSize + 23] ^= 1
    try bytes.write(to: dest, options: .atomic)
    XCTAssertThrowsError(try IPRegionStore(url: dest).prepare(progress: Progress(totalUnitCount: 1)))
    XCTAssertEqual(try store.lookup([1, 2, 3, 5])?.isp, "Provider")
  }

  func testManualUpdateRejectsTamperingAndIncompatibleRecordsBeforePublication() async throws {
    let root = try folder(), dest = root.appendingPathComponent("ip2region.xdb")
    let original = Data("keep existing file".utf8)
    try original.write(to: dest)
    for mode in ["tamper", "format", "v2", "broken", "reversed", "unordered"] {
      let remote = try await IPRegionDownload.latest(configuration: config(mode))
      do {
        _ = try await IPRegionDownload(version: remote).install(at: dest, configuration: config(mode)) {
          XCTFail("Invalid update reached publication")
        }
        XCTFail("Invalid file was installed")
      } catch IPRegionFailure.incompatible { XCTAssertTrue(["format", "v2", "reversed", "unordered"].contains(mode)) }
      catch is PierError { XCTAssertEqual(mode, "tamper") }
      catch is URLError { XCTAssertEqual(mode, "broken") }
      XCTAssertEqual(try Data(contentsOf: dest), original)
    }
    XCTAssertThrowsError(try AtomicOutput(dest).save(progress: Progress(totalUnitCount: 1), verify: { input in
      XCTAssertEqual(try input.readToEnd(), Data("staged".utf8))
      throw CancellationError()
    }) { try $0.write(contentsOf: Data("staged".utf8)) })
    XCTAssertEqual(try Data(contentsOf: dest), original)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [dest.lastPathComponent])
  }

  func testInvalidLegacyEntryDoesNotBlockAnIndependentInstall() async throws {
    let root = try folder(), dest = root.appendingPathComponent("ip2region.xdb")
    let legacy = root.appendingPathComponent("ip2region-6a53f6ac.xdb")
    let missing = root.appendingPathComponent("absent")
    try FileManager.default.createSymbolicLink(at: legacy, withDestinationURL: missing)
    let target = try IPRegionTarget(dest)
    XCTAssertEqual(target.installed, dest)
    let version = try await IPRegionDownload.latest(configuration: config("new"))
    let store = try await IPRegionDownload(version: version).install(at: dest, checked: target, configuration: config("new"))
    XCTAssertEqual(try store.lookup([1, 2, 3, 4])?.isp, "Provider")
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: legacy.path), missing.path)
    XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    let other = root.appendingPathComponent("other.xdb")
    try FileManager.default.createSymbolicLink(at: other, withDestinationURL: dest)
    XCTAssertThrowsError(try IPRegionTarget(other))
  }

  func testCheckedTargetCannotReplaceNewOrChangedFiles() async throws {
    let root = try folder(), dest = root.appendingPathComponent("ip2region.xdb")
    let remote = try await IPRegionDownload.latest(configuration: config("new"))
    let absent = try IPRegionTarget(dest)
    try Data("created elsewhere".utf8).write(to: dest)
    for target in [absent, try IPRegionTarget(dest)] {
      let replacement = Data("another instance".utf8)
      try replacement.write(to: dest, options: .atomic)
      do {
        _ = try await IPRegionDownload(version: remote).install(at: dest, checked: target, configuration: config("new"))
        XCTFail("Replaced a different file")
      } catch IPRegionFailure.changed {}
      XCTAssertEqual(try Data(contentsOf: dest), replacement)
    }
    let checked = try IPRegionTarget(dest)
    let other = Data("changed during download".utf8)
    do {
      _ = try await IPRegionDownload(version: remote).install(at: dest, checked: checked, configuration: config("new")) {
        try other.write(to: dest, options: .atomic)
      }
      XCTFail("Publication did not check the destination again")
    } catch is PierError {}
    XCTAssertEqual(try Data(contentsOf: dest), other)
  }

  func testInvalidDownloadsKeepPreviousFile() async throws {
    let root = try folder(), dest = root.appendingPathComponent("regions.xdb")
    let previous = Data("previous".utf8)
    try previous.write(to: dest)
    for mode in ["offline", "denied", "short"] {
      let download = IPRegionDownload(), configuration = config(mode)
      XCTAssertNil(configuration.httpCookieStorage)
      XCTAssertNil(configuration.urlCredentialStorage)
      XCTAssertNil(configuration.urlCache)
      do {
        _ = try await download.install(at: dest, configuration: configuration)
        XCTFail("Unverified data published")
      } catch let error as URLError {
        XCTAssertEqual(mode, "offline")
        XCTAssertEqual(error.code, .notConnectedToInternet)
      } catch IPRegionFailure.rateLimited { XCTAssertEqual(mode, "denied") }
      catch is PierError { XCTAssertEqual(mode, "short") }
      XCTAssertEqual(try Data(contentsOf: dest), previous)
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["regions.xdb"])
    }
    let link = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dest)
    XCTAssertThrowsError(try IPRegionStore(url: link).prepare(progress: Progress(totalUnitCount: 1)))
    let request = IPRegionDownload.request(for: .ipv4)
    XCTAssertEqual(request.url?.host, "api.github.com")
    XCTAssertEqual(request.url?.lastPathComponent, IPRegionFile.ipv4.blob)
    XCTAssertNil(request.url?.query)
    XCTAssertNil(request.httpBody)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github.raw+json")
  }

  func testCancelActiveDownload() throws {
    let root = try folder(), dest = root.appendingPathComponent("regions.xdb")
    let started = expectation(forNotification: Notification.Name("IPFixture.started"), object: nil)
    let finished = expectation(description: "Download cancelled")
    let download = IPRegionDownload(), configuration = config("delay")
    let task = Task {
      defer { finished.fulfill() }
      do {
        _ = try await download.install(at: dest, configuration: configuration)
        XCTFail("Unexpected installation")
      } catch let error as URLError { XCTAssertEqual(error.code, .cancelled) }
      catch { XCTAssertTrue(error is CancellationError) }
    }
    wait(for: [started], timeout: 2)
    task.cancel()
    wait(for: [finished], timeout: 2)
    XCTAssertTrue(download.progress.isCancelled)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
  }

  func testOfficialFilesOffline() async throws {
    guard ProcessInfo.processInfo.environment["SQLPIER_TEST_XDB"] != nil else {
      throw XCTSkip("Set SQLPIER_TEST_XDB to the directory containing both pinned XDB files")
    }
    let root = try folder(), dest = root.appendingPathComponent("regions.xdb")
    let download = IPRegionDownload()
    let database = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SQLPIER_TEST_XDB"]!)
    for spec in IPRegionFile.files {
      let source = database.appendingPathComponent("ip2region_v\(spec.version).xdb")
      let input = try FileHandle(forReadingFrom: source)
      defer { try? input.close() }
      let verified = try spec.verified(input, progress: download.progress)
      try spec.checkLayout(input, index: verified.index, progress: download.progress)
    }
    let previous = Data("previous".utf8)
    try previous.write(to: dest)
    do {
      _ = try await IPRegionDownload().install(at: dest, configuration: config("real")) {
        throw CancellationError()
      }
      XCTFail("Cancelled installation published a new file")
    } catch is CancellationError {}
    XCTAssertEqual(try Data(contentsOf: dest), previous)
    let store = try await download.install(at: dest, configuration: config("real"))
    XCTAssertEqual(try dest.resourceValues(forKeys: [.fileSizeKey]).fileSize, IPRegionFile.byteCount)
    XCTAssertEqual(download.progress.completedUnitCount, Int64(IPRegionFile.byteCount))
    let v4 = try XCTUnwrap(PreviewIP("223.5.5.5", column: "ip", type: ""))
    let v6 = try XCTUnwrap(PreviewIP("2402:4e00::", column: "ip", type: ""))
    XCTAssertEqual(try store.lookup(v4.bytes)?.area, "中国 · 浙江省 · 杭州市")
    XCTAssertEqual(try store.lookup(v6.bytes)?.area, "中国 · 广东省 · 深圳市")
    let concurrent = IPRegionStore(url: dest)
    DispatchQueue.concurrentPerform(iterations: 64) { i in
      let address = i.isMultiple(of: 2) ? v4 : v6
      XCTAssertEqual(try? concurrent.lookup(address.bytes)?.isp, i.isMultiple(of: 2) ? "阿里" : "腾讯")
    }
    let start = DispatchTime.now().uptimeNanoseconds
    for i in 0..<1000 {
      _ = try store.lookup([8, 8, UInt8(i / 256), UInt8(i % 256)])
    }
    let warm = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<1000 { _ = try store.lookup(v6.bytes) }
    print("IP lookup µs per address: distinct", Double(warm-start)/1e6, "cached", Double(DispatchTime.now().uptimeNanoseconds-warm)/1e6)
    let card = CellPreview("223.5.5.5", name: "login_ip", zone: .current, prettyJSON: false, regions: store)
    XCTAssertEqual(card.body, "中国 · 浙江省 · 杭州市")
    XCTAssertEqual(card.footnote, "223.5.5.5")
    let output = try FileHandle(forWritingTo: dest)
    try output.truncate(atOffset: UInt64(IPRegionFile.ipv4.size))
    try output.close()
    XCTAssertThrowsError(try IPRegionStore(url: dest).prepare(progress: Progress(totalUnitCount: 1)))
  }
}
