import Foundation

/// Per-user state under ~/Library/Application Support/sky (0700), on the internal disk.
public struct Paths: Sendable {
  public let root: URL
  public var queue: URL { root.appendingPathComponent("queue", isDirectory: true) }
  public var jobs: URL { root.appendingPathComponent("jobs", isDirectory: true) }
  public var queueLock: URL { root.appendingPathComponent("queue.lock") }
  public var seq: URL { root.appendingPathComponent("seq") }
  public var slotLock: URL { root.appendingPathComponent("slot.lock") }
  /// The upstream skydive-mac-cli lock. Holding it keeps that CLI out while sky drives.
  public static var upstreamLock: URL {
    let env = ProcessInfo.processInfo.environment
    if env["SKY_TEST_FAKE"] == "1", let home = env["SKY_HOME"] {  // tests never touch the real lock
      return URL(fileURLWithPath: home).appendingPathComponent("upstream.lock")
    }
    return FileManager.default.temporaryDirectory.appendingPathComponent(
      "skydive-mac-cli-\(getuid()).lock")
  }

  public init(root: URL? = nil) {
    if let root {
      self.root = root
    } else if let custom = ProcessInfo.processInfo.environment["SKY_HOME"], !custom.isEmpty {
      self.root = URL(fileURLWithPath: custom, isDirectory: true)
    } else {
      self.root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/sky", isDirectory: true)
    }
  }

  public func ensure() throws {
    for dir in [root, queue, jobs] {
      if mkdir(dir.path, 0o700) != 0 && errno != EEXIST {
        throw Failure(.appUnavailable, "Cannot create \(dir.path): \(String(cString: strerror(errno))).")
      }
      var info = stat()
      guard lstat(dir.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
        info.st_uid == getuid()
      else {
        throw Failure(.appUnavailable, "\(dir.path) is not a directory owned by you.")
      }
    }
  }
}

/// Opens (creating if needed) a lock file without following links. Returns -1 on failure.
func openLockFile(_ url: URL) -> Int32 {
  open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
}
