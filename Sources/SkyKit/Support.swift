import Foundation

public let skyVersion = "0.1.0"

/// One closed set of outcome kinds. Each maps to one exit code (R03).
public enum Kind: String, CaseIterable, Sendable {
  case ok
  case pending, replyMissing = "reply_missing", unconfirmed, invalidResponse = "invalid_response"
  case blocked
  case usage
  case appUnavailable = "app_unavailable", desktop, storeChanged = "store_changed"
  case busy, queueTimeout = "queue_timeout", draftPresent = "draft_present"
  case permission
  case cancelled
  case notFound = "not_found"

  public var exitCode: Int32 {
    switch self {
    case .ok: return 0
    case .pending, .replyMissing, .unconfirmed, .invalidResponse: return 2
    case .blocked: return 4
    case .usage, .notFound: return 64
    case .appUnavailable, .desktop, .storeChanged: return 69
    case .busy, .queueTimeout, .draftPresent: return 75
    case .permission: return 77
    case .cancelled: return 130
    }
  }
}

public struct Failure: Error, CustomStringConvertible, Sendable {
  public let kind: Kind
  public let message: String
  public init(_ kind: Kind, _ message: String) {
    self.kind = kind
    self.message = message
  }
  public var description: String { message }
}

// MARK: - Time and waiting

public func now() -> Double { ProcessInfo.processInfo.systemUptime }

/// Pauses while letting AppKit callbacks run (app launch completion, activation state).
public func pauseFor(_ seconds: Double) {
  RunLoop.current.run(until: Date(timeIntervalSinceNow: max(0, seconds)))
}

/// Set by SIGINT/SIGTERM. Long waits check it; cleanup waits ignore it.
nonisolated(unsafe) public var interrupted = false

public func checkInterrupt() throws {
  if interrupted { throw Failure(.cancelled, "Cancelled.") }
}

@discardableResult
public func waitFor(
  _ seconds: Double, every interval: Double = 0.025, cleanup: Bool = false, _ done: () -> Bool
) -> Bool {
  let deadline = now() + seconds
  repeat {
    if !cleanup && interrupted { return false }
    if done() { return true }
    pauseFor(interval)
  } while now() < deadline
  return done()
}

// MARK: - Text hygiene

/// Strips control and bidi-override characters so agent or web text can't drive a terminal.
public func clean(_ text: String) -> String {
  let canonical = text.replacingOccurrences(of: "\r\n", with: "\n")
    .replacingOccurrences(of: "\r", with: "\n")
  return String(
    String.UnicodeScalarView(
      canonical.unicodeScalars.filter { u in
        u == "\n" || u == "\t"
          || (u.value >= 32 && !(127...159).contains(u.value)
            && !(0x202A...0x202E).contains(u.value) && !(0x2066...0x2069).contains(u.value))
      })
  ).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Progress log (stderr only; stdout carries results)

public final class Log: @unchecked Sendable {
  public var enabled: Bool
  public var timing: Bool
  let start = now()
  public init(enabled: Bool, timing: Bool = false) {
    self.enabled = enabled
    self.timing = timing
  }
  public var elapsedMs: Int { Int((now() - start) * 1000) }
  public func stage(_ text: String) {
    guard enabled || timing else { return }
    let line = timing ? "\(elapsedMs) ms  \(text)\n" : "sky: \(text)\n"
    FileHandle.standardError.write(Data(line.utf8))
  }
  public func warn(_ text: String) {
    FileHandle.standardError.write(Data("sky: \(text)\n".utf8))
  }
}

func isProcessAlive(_ pid: Int32) -> Bool {
  pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
}
