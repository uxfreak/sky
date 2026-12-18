import Foundation
import SQLite3

// Reply contract and store reader adapted from skydive-mac-cli (MIT, © 2026 PallavAg).
// Changes: replies are matched by marker instead of the exact prompt text (scenario S12),
// waiting uses kqueue on the WAL, and the reader can resume from a journalled first row.

public enum AnswerFormat: String, Sendable {
  case text, lines, json

  var instructions: String {
    switch self {
    case .text: return ""
    case .json:
      return " Return the complete result as one compact JSON object or array. No Markdown, duplicate keys or commentary."
    case .lines:
      return " Encode the result as a compact JSON array of strings, one string per line in order. The caller adds the line breaks."
    }
  }
}

public struct TitleReply: Equatable, Sendable {
  public let answer: String
  public let blocked: Bool
  public var lines = false
  public init(answer: String, blocked: Bool, lines: Bool = false) {
    self.answer = answer
    self.blocked = blocked
    self.lines = lines
  }
}

/// The marker ties a title to one request. It does not prove the answer is true.
public struct TitleRequest: Sendable {
  public static let maxBytes = 65_536
  public let marker: String
  public let format: AnswerFormat

  public init(format: AnswerFormat = .text, marker: String? = nil) {
    self.format = format
    self.marker = marker ?? Self.newMarker()
  }

  /// 10 uppercase hex characters: unique per request, unlikely to appear in an answer.
  public static func newMarker() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10))
  }

  public func instructions(_ task: String) -> String {
    let multiline =
      format == .text
      ? " For line breaks replace <answer> with LINES followed by a JSON array of strings." : ""
    return task + format.instructions
      + " Finish silently by setting this task's title to “OK <answer> \(marker)” or “NO <reason> \(marker)” if blocked. Replace the placeholder with the complete result."
      + multiline + " No on-screen or typed reply."
  }

  public func parse(_ title: String) -> TitleReply? {
    let suffix = " " + marker
    let bareLines = format == .text && title.hasPrefix("LINES ")
    let nestedLines = format == .text && title.hasPrefix("OK LINES [")
    guard title.hasSuffix(suffix), bareLines || title.hasPrefix("OK ") || title.hasPrefix("NO "),
      title.utf8.count <= Self.maxBytes,
      title.rangeOfCharacter(from: .newlines) == nil, !title.contains("\t"), clean(title) == title
    else { return nil }
    let text = String(title.dropFirst(bareLines ? 6 : nestedLines ? 9 : 3).dropLast(suffix.count))
    guard !text.isEmpty, text == clean(text), !text.hasSuffix("…"), !text.hasSuffix("..."),
      !text.contains(marker), !text.contains("<answer>"), !text.contains("<reason>")
    else { return nil }
    return TitleReply(answer: text, blocked: title.hasPrefix("NO "), lines: bareLines || nestedLines)
  }
}

public enum ReplyPoll: Equatable, Sendable {
  case none
  case working(row: Int64, state: String)
  case done(row: Int64, title: String)
}

/// Skydive 26.1214 stores typed tasks in schema 4. Read-only; never writes, never picks
/// "the latest" title: only a new row (id > firstRow) whose request contains our marker.
public final class TitleStore {
  struct Identity: Equatable {
    let url: URL
    let device: dev_t
    let inode: ino_t
  }
  public static let schemaVersion: Int64 = 4
  let identity: Identity
  let root: URL
  let db: OpaquePointer
  public private(set) var firstRow: Int64 = 0
  var match: (id: Int64, submission: String)?

  static func unavailable(_ why: String) -> Failure {
    Failure(.storeChanged, "Cannot use Skydive’s local task store (\(why)). Nothing was sent.")
  }
  static let changed = Failure(
    .unconfirmed, "The task record changed unexpectedly. Inspect Skydive before retrying.")

  public static var location: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/com.openai.sky.dive/Tasks")
  }
  public var walPath: String { identity.url.path + "-wal" }

  static func identify(_ root: URL) throws -> Identity {
    func check(_ url: URL, _ kind: mode_t) throws -> stat {
      var info = stat()
      guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == kind, info.st_uid == getuid()
      else { throw unavailable("missing \(url.lastPathComponent)") }
      return info
    }
    _ = try check(root, S_IFDIR)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    let profiles = names.filter { $0.utf8.count == 64 && $0.allSatisfy(\.isHexDigit) }
    guard profiles.count == 1 else { throw unavailable("\(profiles.count) profiles") }
    let folder = root.appendingPathComponent(profiles[0])
    _ = try check(folder, S_IFDIR)
    let file = folder.appendingPathComponent("primary.sqlite3")
    let info = try check(file, S_IFREG)
    // Require the app's live WAL and shared memory; never create sidecars ourselves.
    for suffix in ["-wal", "-shm"] {
      _ = try check(folder.appendingPathComponent("primary.sqlite3" + suffix), S_IFREG)
    }
    return Identity(url: file, device: info.st_dev, inode: info.st_ino)
  }

  /// `resumeFrom` reuses a journalled first row (for `sky wait`); otherwise the current max id.
  public init(root: URL = TitleStore.location, resumeFrom: Int64? = nil) throws {
    self.root = root
    identity = try Self.identify(root)
    var connection: OpaquePointer?
    let rc = sqlite3_open_v2(
      identity.url.path, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
    guard rc == SQLITE_OK, let connection else {
      sqlite3_close(connection)
      throw Self.unavailable("open failed")
    }
    db = connection
    sqlite3_busy_timeout(db, 100)
    guard sqlite3_db_readonly(db, "main") == 1,
      sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;", nil, nil, nil) == SQLITE_OK
    else { throw Self.unavailable("not read-only") }
    let version = try scalar("PRAGMA user_version")
    guard version == Self.schemaVersion else {
      throw Self.unavailable("schema \(version), expected \(Self.schemaVersion)")
    }
    guard try scalar("SELECT count(*) FROM sqlite_schema WHERE name='tasks' AND type='table'") == 1
    else { throw Self.unavailable("no tasks table") }
    firstRow = try resumeFrom ?? scalar("SELECT coalesce(max(id),0) FROM tasks")
    sqlite3_finalize(try prepare(Self.query))  // columns and JSON support exist
  }
  deinit { sqlite3_close(db) }

  private func prepare(_ sql: String) throws -> OpaquePointer {
    var s: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else {
      throw Self.unavailable("query rejected")
    }
    return s
  }
  private func scalar(_ sql: String) throws -> Int64 {
    let stmt = try prepare(sql)
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) == SQLITE_INTEGER
    else { throw Self.unavailable("unexpected value") }
    return sqlite3_column_int64(stmt, 0)
  }

  public func verify() throws {
    guard (try? Self.identify(root)) == identity, try scalar("PRAGMA user_version") == Self.schemaVersion
    else { throw Self.changed }
  }

  static let query = """
    SELECT id, json_extract(CAST(record AS TEXT), '$.submission_id'),
           json_extract(CAST(record AS TEXT), '$.state'),
           json_extract(CAST(record AS TEXT), '$.title')
    FROM tasks WHERE id > ?1
      AND json_extract(CAST(record AS TEXT), '$.source') = 'typed'
      AND instr(json_extract(CAST(record AS TEXT), '$.request'), ?2) > 0
    LIMIT 2
    """

  /// One read transaction per call, so new WAL commits are visible.
  public func poll(marker: String) throws -> ReplyPoll {
    try verify()
    let stmt = try prepare(Self.query)
    defer { sqlite3_finalize(stmt) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    guard sqlite3_bind_int64(stmt, 1, firstRow) == SQLITE_OK,
      sqlite3_bind_text(stmt, 2, marker, -1, transient) == SQLITE_OK
    else { throw Self.changed }
    let rc = sqlite3_step(stmt)
    if rc == SQLITE_DONE && match == nil { return .none }
    guard rc == SQLITE_ROW else { throw Self.changed }
    func text(_ n: Int32, max: Int) -> String? {
      guard sqlite3_column_type(stmt, n) == SQLITE_TEXT, let bytes = sqlite3_column_text(stmt, n)
      else { return nil }
      let count = Int(sqlite3_column_bytes(stmt, n))
      guard count <= max else { return nil }
      return String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8)
    }
    let id = sqlite3_column_int64(stmt, 0)
    guard let submission = text(1, max: 4096), !submission.isEmpty, let state = text(2, max: 256)
    else { throw Self.changed }
    let oversized = sqlite3_column_bytes(stmt, 3) > TitleRequest.maxBytes
    let title = text(3, max: TitleRequest.maxBytes)
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw Self.changed }  // marker must be unique
    if let match, match.id != id || match.submission != submission { throw Self.changed }
    match = (id, submission)
    guard state == "done" else { return .working(row: id, state: state) }
    if oversized {
      throw Failure(.invalidResponse, "Skydive finished, but the title exceeded 64 KiB. Check the result.")
    }
    return .done(row: id, title: title ?? "")
  }

  /// Sleeps until Skydive commits to its WAL, or `timeout` passes.
  public func waitForChange(timeout: Double) {
    FileWatch.wait(paths: [walPath, identity.url.path], timeout: timeout)
  }
}

/// Validates and shapes a raw answer for `--format`.
public struct Answer: Sendable {
  public let text: String
  public let lines: [String]?
  public let json: String?

  static let invalid = Failure(
    .invalidResponse, "The answer was not valid for the requested format. Inspect it before retrying.")

  public init(_ raw: String, format: AnswerFormat) throws {
    guard !raw.isEmpty, raw == clean(raw) else { throw Self.invalid }
    switch format {
    case .text:
      text = raw
      lines = nil
      json = nil
    case .lines:
      let compact = try Self.compactJSON(raw)
      guard let array = try? JSONDecoder().decode([String].self, from: Data(compact.utf8)),
        array.allSatisfy({ $0.rangeOfCharacter(from: .newlines) == nil && clean("x" + $0 + "x") == "x" + $0 + "x" })
      else { throw Self.invalid }
      lines = array
      text = array.joined(separator: "\n")
      json = nil
    case .json:
      text = try Self.compactJSON(raw)
      json = text
      lines = nil
    }
  }

  /// SQLite's strict JSON parser in memory; rejects duplicate keys and keeps big integers exact.
  static func compactJSON(_ value: String) throws -> String {
    guard value.first == "{" || value.first == "[", value.utf8.count <= 1_048_576 else { throw invalid }
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(":memory:", &db) == SQLITE_OK else { throw invalid }
    let sql = """
      SELECT json(?1) WHERE json_valid(?1) AND NOT EXISTS (
        SELECT 1 FROM json_tree(?1) WHERE typeof(key)='text'
        GROUP BY parent, key HAVING count(*)>1)
      """
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
      sqlite3_bind_text(statement, 1, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
      sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0)
    else { throw invalid }
    let result = String(cString: bytes)
    guard result == clean(result) else { throw invalid }
    return result
  }
}
