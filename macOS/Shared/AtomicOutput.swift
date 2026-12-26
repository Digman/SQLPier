import Darwin
import Foundation

/// Bind the parent directory and selected destination before background work.
/// New files use an exclusive rename. Existing files are checked immediately
/// before replacement, which is not a transactional compare-and-swap.
final class AtomicOutput {
  struct Identity: Equatable, Sendable {
    let device: dev_t, inode: ino_t, length: off_t
    let modified: Int, msec: Int, changed: Int, csec: Int

    init?(_ directory: Int32, _ name: String) throws {
      var attrs = stat()
      guard fstatat(directory, name, &attrs, AT_SYMLINK_NOFOLLOW) == 0 else {
        if errno == ENOENT { return nil }
        throw AtomicOutput.ioError()
      }
      guard attrs.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
        throw PierError(L("file.destinationChanged"))
      }
      device = attrs.st_dev
      inode = attrs.st_ino
      length = attrs.st_size
      modified = attrs.st_mtimespec.tv_sec
      msec = attrs.st_mtimespec.tv_nsec
      changed = attrs.st_ctimespec.tv_sec
      csec = attrs.st_ctimespec.tv_nsec
    }
  }

  private static func ioError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
  }

  private let parent: Int32
  private let directory: String
  private let name: String
  private let previous: Identity?

  init(_ url: URL) throws {
    let leaf = url.lastPathComponent
    guard url.isFileURL, !url.path.utf8.contains(0), !leaf.isEmpty, !leaf.contains("/"),
      leaf != ".", leaf != "..", !url.hasDirectoryPath
    else { throw PierError(L("ui.export_failed")) }
    let path = url.deletingLastPathComponent().path
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw Self.ioError() }
    do {
      previous = try Identity(fd, leaf)
    } catch {
      close(fd)
      throw error
    }
    parent = fd
    directory = path
    name = leaf
  }

  deinit { close(parent) }

  private func matches(_ fd: Int32, in dir: Int32, _ path: String, follow: Bool = false) -> Bool {
    var held = stat()
    var current = stat()
    return fstat(fd, &held) == 0
      && fstatat(dir, path, &current, follow ? 0 : AT_SYMLINK_NOFOLLOW) == 0
      && held.st_dev == current.st_dev && held.st_ino == current.st_ino
  }

  private func checkTarget() throws {
    guard matches(parent, in: AT_FDCWD, directory, follow: true),
      try Identity(parent, name) == previous
    else { throw PierError(L("file.destinationChanged")) }
  }

  /// Stage on the same volume in a private directory. Bind cleanup to the
  /// handles we own, including when a path has changed during an export.
  /// 可选校验只读打开待发布文件。校验抛错时放弃本次发布，保留原文件。
  func save(progress: Progress, verify: ((FileHandle) throws -> Void)? = nil,
            write: (FileHandle) throws -> Void) throws {
    if progress.isCancelled { throw CancellationError() }
    try checkTarget()
    let folder = ".sqlpier-" + UUID().uuidString
    guard mkdirat(parent, folder, 0o700) == 0 else { throw Self.ioError() }
    var created = stat()
    guard fstatat(parent, folder, &created, AT_SYMLINK_NOFOLLOW) == 0,
      created.st_mode & S_IFMT == S_IFDIR else { throw PierError(L("file.destinationChanged")) }
    let work = openat(parent, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard work >= 0 else {
      let error = Self.ioError()
      // 无法取得句柄时，只尝试移除同一父目录下、身份未变且仍然为空的临时目录。
      var current = stat()
      if fstatat(parent, folder, &current, AT_SYMLINK_NOFOLLOW) == 0,
        current.st_dev == created.st_dev, current.st_ino == created.st_ino {
        unlinkat(parent, folder, AT_REMOVEDIR)
      }
      throw error
    }
    var opened = stat()
    guard fstat(work, &opened) == 0, opened.st_dev == created.st_dev, opened.st_ino == created.st_ino else {
      close(work)
      throw PierError(L("file.destinationChanged"))
    }
    defer {
      if matches(work, in: parent, folder) {
        unlinkat(parent, folder, AT_REMOVEDIR)
      }
      close(work)
    }
    let fileName = "data"
    let fd = openat(work, fileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Self.ioError() }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var published = false
    defer {
      if !published, matches(fd, in: work, fileName) { unlinkat(work, fileName, 0) }
      try? file.close()
    }
    try write(file)
    try file.synchronize()
    if let verify {
      let source = openat(work, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard source >= 0 else { throw Self.ioError() }
      let input = FileHandle(fileDescriptor: source, closeOnDealloc: true)
      guard matches(fd, in: work, fileName), matches(source, in: work, fileName) else {
        throw PierError(L("file.destinationChanged"))
      }
      try verify(input)
    }
    guard matches(work, in: parent, folder), matches(fd, in: work, fileName) else {
      throw PierError(L("file.destinationChanged"))
    }
    try checkTarget()
    if progress.isCancelled { throw CancellationError() }
    let flags = previous == nil ? UInt32(RENAME_EXCL) : 0
    guard renameatx_np(work, fileName, parent, name, flags) == 0 else {
      if errno == EEXIST { throw PierError(L("file.destinationChanged")) }
      throw Self.ioError()
    }
    published = true
  }
}
