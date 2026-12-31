import Darwin
import Foundation

/// The link always points into this app. Creating a command is a user action,
/// never a side effect of opening Settings or launching a new build.
struct CLIShortcut {
  enum State { case available, installed, occupied, unavailable }

  let home: URL
  let helper: URL

  var link: URL { home.appendingPathComponent(".local/bin/sqlpier") }

  var state: State { inspect(install: false) }

  func install() -> State { inspect(install: true) }

  private func inspect(install: Bool) -> State {
    guard FileManager.default.isExecutableFile(atPath: helper.path) else { return .unavailable }
    let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
    var directory = open(home.path, flags)
    guard directory >= 0 else { return .unavailable }
    defer { close(directory) }

    // Anchor every operation to the opened directory. A redirected .local
    // or bin must not move an installation outside the user's chosen tree.
    for part in [".local", "bin"] {
      if install, mkdirat(directory, part, 0o755) != 0, errno != EEXIST { return .unavailable }
      let child = openat(directory, part, flags | O_NOFOLLOW)
      guard child >= 0 else { return !install && errno == ENOENT ? .available : .unavailable }
      close(directory)
      directory = child
    }

    // symlinkat never replaces a concurrent file. Check the resulting target
    // even when another installer won the race or an old link is dangling.
    if install, symlinkat(helper.path, directory, "sqlpier") != 0, errno != EEXIST {
      return .unavailable
    }
    var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
    let count = bytes.withUnsafeMutableBytes {
      readlinkat(directory, "sqlpier", $0.baseAddress!.assumingMemoryBound(to: CChar.self), $0.count)
    }
    if count < 0 {
      switch errno {
      case ENOENT where !install: return .available
      case EINVAL: return .occupied
      default: return .unavailable
      }
    }
    return bytes.prefix(count).elementsEqual(helper.path.utf8) ? .installed : .occupied
  }
}
