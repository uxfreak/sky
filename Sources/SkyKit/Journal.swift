import Foundation

/// A job outlives its process (constraint C6). Written atomically at every state change.
public struct Job: Codable, Sendable {
  public enum State: String, Codable, Sendable {
    case queued, slot, placing
    case posting  // Return is being sent: if the process died here, the task may have been sent
    case posted, working, done, failed
  }
  public var id: String
  public var pid: Int32
  public var created: Date
  public var updated: Date
  public var state: State
  public var task: String
  public var format: String
  public var marker: String
  public var submitted: Bool
  public var firstRow: Int64?
  public var taskRow: Int64?
  public var kind: String?
  public var message: String?
  public var answer: String?
  public var blocked: Bool?
  public var lines: Bool?

  public init(id: String, pid: Int32, created: Date, updated: Date, state: State, task: String,
              format: String, marker: String, submitted: Bool) {
    self.id = id
    self.pid = pid
    self.created = created
    self.updated = updated
    self.state = state
    self.task = task
    self.format = format
    self.marker = marker
    self.submitted = submitted
  }

  /// What a reader should believe now, including when the owning process is gone.
  public var effectiveState: String {
    switch state {
    case .done, .failed: return state.rawValue
    case .posted, .working: return state.rawValue
    case .queued, .slot, .placing:
      return isProcessAlive(pid) ? state.rawValue : "abandoned"
    case .posting: return isProcessAlive(pid) ? state.rawValue : "unknown"
    }
  }
}

public final class Journal {
  let paths: Paths
  public static let retention: TimeInterval = 7 * 24 * 3600
  public init(paths: Paths) { self.paths = paths }

  public static func newID() -> String {
    let t = String(UInt64(Date().timeIntervalSince1970 * 1000), radix: 36)
    let r = String(UInt32.random(in: 0..<(36 * 36 * 36 * 36)), radix: 36)
    return "j" + t + String(repeating: "0", count: 4 - r.count) + r
  }

  func url(_ id: String) -> URL { paths.jobs.appendingPathComponent(id + ".json") }

  static let encoder: JSONEncoder = {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    e.dateEncodingStrategy = .iso8601
    e.keyEncodingStrategy = .convertToSnakeCase
    return e
  }()
  static let decoder: JSONDecoder = {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    d.keyDecodingStrategy = .convertFromSnakeCase
    return d
  }()

  public func save(_ job: inout Job) throws {
    try paths.ensure()
    job.updated = Date()
    let data = try Self.encoder.encode(job)
    let tmp = paths.jobs.appendingPathComponent(".\(job.id).\(getpid()).tmp")
    let fd = open(tmp.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Failure(.appUnavailable, "Cannot write the job journal.") }
    let ok = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == data.count
    // fsync matters most for `posting`: that state must survive a crash.
    let synced = fsync(fd) == 0
    close(fd)
    guard ok, synced, rename(tmp.path, url(job.id).path) == 0 else {
      unlink(tmp.path)
      throw Failure(.appUnavailable, "Cannot write the job journal.")
    }
  }

  public func load(_ id: String) throws -> Job {
    guard id.range(of: "^j[0-9a-z]{6,20}$", options: .regularExpression) != nil else {
      throw Failure(.usage, "Not a job id: \(id)")
    }
    guard let data = try? Data(contentsOf: url(id)) else {
      throw Failure(.notFound, "No job \(id). Jobs are kept for 7 days.")
    }
    do { return try Self.decoder.decode(Job.self, from: data) } catch {
      throw Failure(.appUnavailable, "Job \(id) is unreadable.")
    }
  }

  /// Newest first.
  public func list(limit: Int = 20) -> [Job] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.jobs.path)) ?? []
    let jobs = names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
      .compactMap { try? Self.decoder.decode(Job.self, from: Data(contentsOf: paths.jobs.appendingPathComponent($0))) }
    return Array(jobs.sorted { $0.created > $1.created }.prefix(limit))
  }

  /// Removes finished jobs past retention and stray temp files. Cheap: one directory listing.
  public func prune() {
    let cutoff = Date().addingTimeInterval(-Self.retention)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.jobs.path)) ?? []
    for name in names {
      let u = paths.jobs.appendingPathComponent(name)
      let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
      guard let m = attrs?[.modificationDate] as? Date, m < cutoff else { continue }
      unlink(u.path)
    }
  }
}
