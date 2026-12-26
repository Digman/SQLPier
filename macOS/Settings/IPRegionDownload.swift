import Foundation

/// 检查只读一次官方目录，下载只使用同一响应中的不可变对象 ID，不跟随外部链接。
final class IPRegionDownload: Sendable {
  let progress: Progress
  let version: IPRegionVersion
  private static let repository = "https://api.github.com/repos/lionsoul2014/ip2region/"

  init(version: IPRegionVersion = .original) {
    self.version = version
    progress = Progress(totalUnitCount: Int64(version.byteCount))
  }

  static func request(for file: IPRegionFile? = nil) -> URLRequest {
    let path = file.map { "git/blobs/" + $0.blob } ?? "contents/data"
    var request = URLRequest(url: URL(string: repository + path)!, cachePolicy: .reloadIgnoringLocalCacheData)
    request.setValue(file == nil ? "application/vnd.github+json" : "application/vnd.github.raw+json",
      forHTTPHeaderField: "Accept")
    request.setValue("OfflineDataClient/1.0", forHTTPHeaderField: "User-Agent")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return request
  }

  static func configuration() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForRequest = 45
    config.timeoutIntervalForResource = 1800
    return config
  }

  static func latest(configuration: URLSessionConfiguration = IPRegionDownload.configuration()) async throws -> IPRegionVersion {
    let limit = 1 << 20
    let transfer = XDBTransfer(request(), limit: limit, progress: Progress(totalUnitCount: -1))
    let input = try await transfer.fetch(configuration)
    defer { try? input.close() }
    try Task.checkCancellation()
    let data = try input.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else { throw PierError(L("ip.invalid")) }
    return try IPRegionVersion.directory(data)
  }

  /// 只有通过校验的两份数据才一起发布。提交开始后停止接受取消，返回已校验的同一只读句柄。
  func install(at destination: URL, checked: IPRegionTarget? = nil,
    configuration: URLSessionConfiguration = IPRegionDownload.configuration(),
    beginCommit: @MainActor @Sendable () throws -> Void = {}) async throws -> IPRegionStore {
    try version.validate(local: false)
    let target = try checked ?? IPRegionTarget(destination)
    guard target.destination == destination else { throw IPRegionFailure.changed }
    try target.check()
    let directory = destination.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let attributes = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard attributes.isDirectory == true, attributes.isSymbolicLink != true else { throw PierError(L("ip.invalid")) }
    let output = try AtomicOutput(destination)
    try target.check()
    var inputs = [FileHandle](), files = [IPRegionFile]()
    defer { for input in inputs { try? input.close() } }
    for spec in version.files {
      try Task.checkCancellation()
      if progress.isCancelled { throw CancellationError() }
      let transfer = XDBTransfer(Self.request(for: spec), limit: spec.size, progress: progress)
      let input = try await transfer.fetch(configuration)
      inputs.append(input)
      guard try input.seekToEnd() == UInt64(spec.size) else { throw PierError(L("ip.invalid")) }
      try input.seek(toOffset: 0)
      progress.completedUnitCount = Int64(spec.version == 4 ? spec.size : version.byteCount)
      let checked = try spec.verified(input, progress: progress)
      files.append(checked.file)
      if !IPRegionFile.files.contains(spec) {
        try spec.checkLayout(input, index: checked.index, progress: progress)
      }
      try input.seek(toOffset: 0)
    }
    let verified = IPRegionVersion(ipv4: files[0], ipv6: files[1])
    let header = verified.matches(.original) ? Data() : try verified.header()
    try Task.checkCancellation()
    if progress.isCancelled { throw CancellationError() }
    try target.check()
    try await beginCommit()
    let commit = Progress(totalUnitCount: 1)
    var store: IPRegionStore?
    try output.save(progress: commit, verify: { input in
      store = try IPRegionStore(staged: input, destination: destination, expected: verified, progress: commit)
      try target.check()
    }) { handle in
      try handle.write(contentsOf: header)
      for input in inputs {
        while let chunk = try input.read(upToCount: 256 << 10), !chunk.isEmpty {
          try handle.write(contentsOf: chunk)
        }
      }
    }
    guard let store else { throw PierError(L("ip.invalid")) }
    return store
  }
}

/// 每个代理只启动一个任务。URLSession 的串行代理队列交付回调，完成后释放会话。
private final class XDBTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let request: URLRequest
  private let limit: Int
  private let progress: Progress
  private let completed: Int64
  private var input: FileHandle?
  private var continuation: CheckedContinuation<FileHandle, Error>?

  init(_ request: URLRequest, limit: Int, progress: Progress) {
    self.request = request
    self.limit = limit
    self.progress = progress
    completed = progress.completedUnitCount
  }

  func fetch(_ configuration: URLSessionConfiguration) async throws -> FileHandle {
    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    defer {
      progress.cancellationHandler = nil
      session.invalidateAndCancel()
    }
    let task = session.downloadTask(with: request)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { reply in
        continuation = reply
        progress.cancellationHandler = { task.cancel() }
        if progress.isCancelled { task.cancel() } else { task.resume() }
      }
    } onCancel: { self.progress.cancel() }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
      ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    guard totalBytesWritten <= limit, totalBytesExpectedToWrite <= limit, !progress.isCancelled
    else { downloadTask.cancel(); return }
    progress.completedUnitCount = completed + totalBytesWritten
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
      http.url == request.url, let size = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      size > 0, size <= limit else { return }
    input = try? FileHandle(forReadingFrom: location)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let continuation else { return }
    self.continuation = nil
    if let error { continuation.resume(throwing: error) }
    else if let input { continuation.resume(returning: input) }
    else if let http = task.response as? HTTPURLResponse, [403, 429].contains(http.statusCode) {
      continuation.resume(throwing: IPRegionFailure.rateLimited)
    } else { continuation.resume(throwing: PierError(L("ip.invalid"))) }
  }
}
