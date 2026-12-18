import Foundation

/// Where replies come from. `TitleStore` reads Skydive; `FakeReplies` serves tests.
public protocol ReplySource: AnyObject {
  var firstRow: Int64 { get }
  func poll(marker: String) throws -> ReplyPoll
  func waitForChange(timeout: Double)
}
extension TitleStore: ReplySource {}

public final class FakeReplies: ReplySource {
  let home: URL
  public let firstRow: Int64 = 0
  public init(home: URL) { self.home = home }
  public func poll(marker: String) throws -> ReplyPoll {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
    for n in names where n.hasPrefix("fake-title-") {
      guard let t = try? String(contentsOf: home.appendingPathComponent(n), encoding: .utf8), t.hasSuffix(" " + marker),
        let space = t.firstIndex(of: " "), let due = Int(t[..<space])
      else { continue }
      if Int(Date().timeIntervalSince1970 * 1000) < due { return .working(row: 1, state: "working") }
      // The task is over: let the fake desktop log its end and free itself.
      _ = FakeDesktop(home: home, workMs: 0).idleState()
      return .done(row: 1, title: String(t[t.index(after: space)...]))
    }
    return .none
  }
  public func waitForChange(timeout: Double) { FileWatch.wait(paths: [home.path], timeout: timeout) }
}

public struct RunOptions: Sendable {
  public var task: String
  public var format: AnswerFormat = .text
  public var timeout: Double = 120
  public var queueTimeout: Double = 600
  public var noWait = false
  public var detach = false
  public var launch = true
  public var keepOpen = false
  public init(task: String) { self.task = task }
}

/// The outcome of one command, rendered by the front as text or the JSON envelope (R03).
public struct Outcome {
  public var kind: Kind = .ok
  public var message: String?
  public var answer: Answer?
  public var reply: TitleReply?
  public var job: Job?
  public var queueWaitedMs: Int?
  public var queuePosition: Int?
  public var queueTicket: UInt64?
  public var extra: [String: Any] = [:]
  public init() {}
}

public final class Runner {
  let paths: Paths
  let log: Log
  let journal: Journal
  let makeDesktop: () -> Desktop
  let makeReplies: (Int64?) throws -> ReplySource
  public let fake: Bool

  public init(paths: Paths, log: Log) {
    self.paths = paths
    self.log = log
    journal = Journal(paths: paths)
    let env = ProcessInfo.processInfo.environment
    // Fakes need both switches, so a stray variable can never fake a real run.
    if env["SKY_TEST_FAKE"] == "1", env["SKY_HOME"] != nil {
      fake = true
      let home = paths.root
      let ms = Int(env["SKY_TEST_WORK_MS"] ?? "200") ?? 200
      makeDesktop = { FakeDesktop(home: home, workMs: ms) }
      makeReplies = { _ in FakeReplies(home: home) }
    } else {
      fake = false
      makeDesktop = { AXDesktop(log: log) }
      makeReplies = { try TitleStore(resumeFrom: $0) }
    }
  }

  // MARK: run

  public func run(_ options: RunOptions) -> Outcome {
    var out = Outcome()
    let request = TitleRequest(format: options.format)
    let instructions = request.instructions(options.task)
    guard AXDesktop.prefix.utf8.count + instructions.utf8.count <= 8192 else {
      out.kind = .usage
      out.message = "Shorten the task: the limit is 8192 UTF-8 bytes including reply instructions."
      return out
    }
    journal.prune()
    var job = Job(
      id: Journal.newID(), pid: getpid(), created: Date(), updated: Date(), state: .queued,
      task: options.task, format: options.format.rawValue, marker: request.marker, submitted: false)
    let desktop = makeDesktop()
    func fail(_ f: Failure) -> Outcome {
      job.kind = f.kind.rawValue
      job.message = f.message
      if !job.submitted { job.state = .failed }
      try? journal.save(&job)
      out.kind = f.kind
      out.message = f.message
      out.job = job
      return out
    }
    do {
      // Fail fast on conditions no amount of waiting fixes (locked screen, no permission).
      try desktop.checkPermissions(prompt: false)
      try journal.save(&job)

      // 1. Wait our turn.
      let queue = SlotQueue(paths: paths)
      let slot = try queue.acquire(noWait: options.noWait, timeout: options.queueTimeout) { ahead in
        self.log.stage("queued: \(ahead) ahead of you (job \(job.id))")
      }
      defer { slot.release() }
      slot.describe(job: job.id)
      out.queueWaitedMs = slot.waitedMs
      out.queuePosition = slot.startPosition
      out.queueTicket = slot.ticket
      job.state = .slot
      try journal.save(&job)

      // 2. Skydive itself must be idle: another task, the human or a draft also hold it (S06, S07, S11).
      try desktop.resolve(launch: options.launch)
      let idleDeadline = now() + max(1, options.queueTimeout - Double(slot.waitedMs) / 1000)
      var said = ""
      while true {
        let s = desktop.idleState()
        if s == .idle { break }
        if case .unavailable(let why) = s { throw Failure(.appUnavailable, why) }
        if options.noWait { throw Failure(s == .draft ? .draftPresent : .busy, "Skydive is busy (\(s)). Nothing was sent.") }
        let note = s == .draft ? "Skydive’s composer has a draft; waiting for it to clear" : "Skydive is working; waiting for it to finish"
        if note != said {
          log.stage(note)
          said = note
        }
        if now() > idleDeadline {
          throw Failure(s == .draft ? .draftPresent : .queueTimeout, "\(note) timed out. Nothing was sent.")
        }
        pauseFor(0.5)
        try checkInterrupt()
      }

      // 3. Open the reply source before placing, so its first row predates our task.
      let replies = try makeReplies(nil)
      job.firstRow = replies.firstRow
      job.state = .placing
      try journal.save(&job)
      log.stage("placing the task")
      try desktop.prepare(instructions)

      // 4. Journal, then Return exactly once.
      job.state = .posting
      try journal.save(&job)
      let confirmed: Bool
      do {
        confirmed = try desktop.submit()
      } catch {
        if desktop.sent { job.submitted = true }
        throw error
      }
      job.submitted = true
      job.state = .posted
      try journal.save(&job)
      log.stage(confirmed ? "sent; Skydive is working" : "sent; draft did not clear yet, watching the store")
      if options.detach {
        out.kind = .pending
        out.message = "Sent. Follow with: sky wait \(job.id)"
        out.job = job
        return out
      }

      // 5. Wait for our marked title.
      let result = try waitForReply(&job, request: request, replies: replies, timeout: options.timeout, desktop: desktop)
      desktop.finish(completed: result.kind == .ok || result.kind == .blocked, keepOpen: options.keepOpen)
      var r = result
      r.queueWaitedMs = out.queueWaitedMs
      r.queuePosition = out.queuePosition
      r.queueTicket = out.queueTicket
      return r
    } catch let f as Failure {
      if !desktop.sent { desktop.finish(completed: false, keepOpen: options.keepOpen) }
      return fail(interrupted ? Failure(.cancelled, job.submitted ? "Cancelled after sending. Follow with: sky wait \(job.id)" : "Cancelled. Nothing was sent.") : f)
    } catch {
      return fail(Failure(.appUnavailable, "\(error)"))
    }
  }

  /// Shared by `run` and `wait`: polls by marker, never sends anything.
  func waitForReply(_ job: inout Job, request: TitleRequest, replies: ReplySource, timeout: Double, desktop: Desktop?) throws -> Outcome {
    var out = Outcome()
    let deadline = now() + timeout
    var doneAt: Double?
    while true {
      try checkInterrupt()
      if let desktop, desktop.terminated {
        throw Failure(.unconfirmed, "Skydive exited. Inspect the task before retrying (job \(job.id)).")
      }
      switch try replies.poll(marker: request.marker) {
      case .none:
        break
      case .working(let row, _):
        if job.taskRow != row || job.state != .working {
          job.taskRow = row
          job.state = .working
          try journal.save(&job)
        }
      case .done(let row, let title):
        job.taskRow = row
        if let reply = request.parse(title) {
          job.state = .done
          job.answer = reply.answer
          job.blocked = reply.blocked
          job.lines = reply.lines
          if reply.blocked {
            job.kind = Kind.blocked.rawValue
            out.kind = .blocked
            out.message = reply.answer
          } else {
            let answer = try Answer(reply.answer, format: reply.lines ? .lines : request.format)
            job.kind = Kind.ok.rawValue
            out.answer = answer
          }
          try journal.save(&job)
          out.reply = reply
          out.job = job
          return out
        }
        // A done state can land before its final title; give it a moment.
        if doneAt == nil { doneAt = now() }
        if let doneAt, now() - doneAt > 2 {
          job.state = .done
          job.kind = Kind.replyMissing.rawValue
          try journal.save(&job)
          out.kind = .replyMissing
          out.message = "Skydive finished, but without a marked title. Inspect the outcome; do not resend blindly."
          out.job = job
          return out
        }
      }
      let remaining = deadline - now()
      if remaining <= 0 {
        try journal.save(&job)
        out.kind = .pending
        out.message = "Still waiting after \(Int(timeout)) s; the task may still be running. Follow with: sky wait \(job.id)"
        out.job = job
        return out
      }
      replies.waitForChange(timeout: min(doneAt == nil ? 1.0 : 0.2, remaining))
    }
  }

  // MARK: wait / status / jobs

  public func wait(id: String, timeout: Double) -> Outcome {
    var out = Outcome()
    do {
      var job = try journal.load(id)
      out.job = job
      switch job.state {
      case .done:
        return replay(job)
      case .failed:
        out.kind = Kind(rawValue: job.kind ?? "") ?? .unconfirmed
        out.message = job.message ?? "Job failed."
        return out
      case .queued, .slot, .placing, .posting:
        if isProcessAlive(job.pid) {
          // Its owner is still working on it; follow the journal until it posts.
          let until = now() + timeout
          while now() < until, let j = try? journal.load(id), [.queued, .slot, .placing, .posting].contains(j.state), isProcessAlive(j.pid) {
            try checkInterrupt()
            FileWatch.wait(paths: [paths.jobs.path], timeout: 1)
          }
          job = try journal.load(id)
          if job.state == .done || job.state == .failed { return wait(id: id, timeout: 0) }
          if [.queued, .slot, .placing].contains(job.state) {
            out.kind = .pending
            out.message = "Job \(id) is still \(job.state.rawValue)."
            out.job = job
            return out
          }
        } else if job.state != .posting {
          out.kind = .cancelled
          out.message = "Job \(id) was abandoned before anything was sent."
          return out
        }
      case .posted, .working:
        break
      }
      guard let format = AnswerFormat(rawValue: job.format) else { throw Failure(.unconfirmed, "Unknown format in job.") }
      let request = TitleRequest(format: format, marker: job.marker)
      let replies = try makeReplies(job.firstRow ?? 0)
      return try waitForReply(&job, request: request, replies: replies, timeout: timeout, desktop: nil)
    } catch let f as Failure {
      out.kind = f.kind
      out.message = f.message
      return out
    } catch {
      out.kind = .unconfirmed
      out.message = "\(error)"
      return out
    }
  }

  func replay(_ job: Job) -> Outcome {
    var out = Outcome()
    out.job = job
    if job.kind == Kind.replyMissing.rawValue {
      out.kind = .replyMissing
      out.message = "Skydive finished without a marked title."
    } else if job.blocked == true {
      out.kind = .blocked
      out.message = job.answer
    } else if let a = job.answer, let f = AnswerFormat(rawValue: job.format) {
      out.answer = try? Answer(a, format: job.lines == true ? .lines : f)
    }
    return out
  }

  public func jobs(limit: Int) -> [Job] { journal.list(limit: limit) }

  public func status() -> [String: Any] {
    let snap = SlotQueue(paths: paths).snapshot()
    var s: [String: Any] = ["waiting": snap.waiting, "slot_busy": snap.slotBusy]
    if let h = snap.holder { s["holder"] = h }
    let desktop = makeDesktop()
    do {
      try desktop.checkPermissions(prompt: false)
      s["permissions"] = "ok"
      try desktop.resolve(launch: false)
      let st = desktop.idleState()
      s["skydive"] = st == .idle ? "idle" : "\(st)"
    } catch let f as Failure {
      s["permissions"] = f.kind == .permission ? "missing" : "ok"
      s["skydive"] = f.kind == .permission ? "unknown" : f.message
      s["problem"] = f.kind.rawValue
    } catch {}
    if !fake {
      do {
        _ = try TitleStore()
        s["store"] = "schema \(TitleStore.schemaVersion) ok"
      } catch let f as Failure { s["store"] = f.message } catch {}
    }
    return s
  }
}
