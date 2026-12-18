import Foundation

/// Fair FIFO access to the one desktop slot, without a resident process (R05, decision D1).
///
/// - A waiter holds a ticket file in `queue/` with an exclusive flock. A ticket whose flock can be
///   taken belongs to a dead process and is removed; the kernel frees locks on any exit, so no
///   pid-reuse check is needed.
/// - Ticket creation and stale-ticket removal both happen under `queue.lock`, so nobody can see a
///   ticket between its creation and its flock.
/// - Only the lowest live ticket may try `slot.lock`. The slot also takes the upstream
///   skydive-mac-cli lock, so the two CLIs never drive Skydive at the same time.
/// - Waiters sleep on kqueue for the queue directory (1 s safety re-check), not a busy loop.
public final class SlotQueue {
  let paths: Paths
  public init(paths: Paths) { self.paths = paths }

  public final class Slot {
    var slotFD: Int32
    var upstreamFD: Int32
    let paths: Paths
    public let waitedMs: Int
    public let startPosition: Int
    public var ticket: UInt64 = 0
    init(slotFD: Int32, upstreamFD: Int32, paths: Paths, waitedMs: Int, startPosition: Int) {
      self.slotFD = slotFD
      self.upstreamFD = upstreamFD
      self.paths = paths
      self.waitedMs = waitedMs
      self.startPosition = startPosition
    }
    /// Records who holds the slot, for `sky status`.
    public func describe(job: String) {
      let text = "{\"pid\":\(getpid()),\"job\":\"\(job)\"}\n"
      _ = ftruncate(slotFD, 0)
      _ = text.withCString { pwrite(slotFD, $0, strlen($0), 0) }
    }
    public func release() {
      guard slotFD >= 0 else { return }
      _ = ftruncate(slotFD, 0)
      close(upstreamFD)
      close(slotFD)
      slotFD = -1
      upstreamFD = -1
      SlotQueue.poke(paths)
    }
    deinit { release() }
  }

  // MARK: - Acquire

  /// Waits in line for the slot. `onPosition` gets the number of holders and waiters ahead.
  public func acquire(noWait: Bool, timeout: Double, onPosition: (Int) -> Void) throws -> Slot {
    try paths.ensure()
    let started = now()
    let ticket = try takeTicket()
    var removed = false
    func drop() {
      if !removed {
        removeTicket(ticket)
        removed = true
      }
    }
    defer { drop() }
    var lastReported = -1
    var firstPosition = -1
    while true {
      if interrupted { throw Failure(.cancelled, "Cancelled while waiting in the queue. Nothing was sent.") }
      let ahead = liveTickets().prefix { $0 < ticket.name }.count
      var blocked = ahead
      if ahead == 0 {
        let slot = openLockFile(paths.slotLock)
        guard slot >= 0 else { throw Failure(.appUnavailable, "Cannot open the slot lock.") }
        if flock(slot, LOCK_EX | LOCK_NB) == 0 {
          let upstream = openLockFile(Paths.upstreamLock)
          if upstream >= 0 && flock(upstream, LOCK_EX | LOCK_NB) == 0 {
            drop()
            let position = firstPosition < 0 ? 0 : firstPosition
            let held = Slot(
              slotFD: slot, upstreamFD: upstream, paths: paths,
              waitedMs: Int((now() - started) * 1000), startPosition: position)
            held.ticket = UInt64(ticket.name.prefix(16)) ?? 0
            return held
          }
          if upstream >= 0 { close(upstream) }
        }
        close(slot)
        blocked = 1  // a holder (sky or skydive-mac-cli) is driving
      }
      if firstPosition < 0 { firstPosition = blocked }
      if noWait {
        throw Failure(.busy, "Skydive is in use by another session (\(blocked) ahead). Nothing was sent.")
      }
      if blocked != lastReported {
        onPosition(blocked)
        lastReported = blocked
      }
      let remaining = started + timeout - now()
      if remaining <= 0 {
        throw Failure(
          .queueTimeout,
          "Waited \(Int(timeout)) s for Skydive; \(blocked) still ahead. Nothing was sent.")
      }
      FileWatch.wait(paths: [paths.queue.path, paths.slotLock.path], timeout: min(1.0, remaining))
    }
  }

  // MARK: - Status

  public struct Snapshot: Sendable {
    public let waiting: Int
    public let slotBusy: Bool
    public let holder: String?
  }

  public func snapshot() -> Snapshot {
    try? paths.ensure()
    let waiting = liveTickets().count
    var busy = false
    let fd = openLockFile(paths.slotLock)
    if fd >= 0 {
      if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN) } else { busy = true }
      close(fd)
    }
    let up = open(Paths.upstreamLock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    if up >= 0 {
      if flock(up, LOCK_EX | LOCK_NB) == 0 { flock(up, LOCK_UN) } else { busy = true }
      close(up)
    }
    let holder = busy ? (try? String(contentsOf: paths.slotLock, encoding: .utf8))?
      .trimmingCharacters(in: .whitespacesAndNewlines) : nil
    return Snapshot(waiting: waiting, slotBusy: busy, holder: holder?.isEmpty == true ? nil : holder)
  }

  // MARK: - Tickets

  struct Ticket {
    let name: String
    let fd: Int32
  }

  private func withQueueLock<T>(_ body: () throws -> T) throws -> T {
    let fd = openLockFile(paths.queueLock)
    guard fd >= 0 else { throw Failure(.appUnavailable, "Cannot open the queue lock.") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw Failure(.appUnavailable, "Cannot lock the queue.") }
    return try body()
  }

  private func takeTicket() throws -> Ticket {
    try withQueueLock {
      let current = (try? String(contentsOf: paths.seq, encoding: .utf8))
        .flatMap { UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
      let next = current + 1
      let tmp = paths.root.appendingPathComponent(".seq.\(getpid())")
      try Data("\(next)\n".utf8).write(to: tmp)
      guard rename(tmp.path, paths.seq.path) == 0 else {
        throw Failure(.appUnavailable, "Cannot update the queue counter.")
      }
      let name = String(format: "%016llu-%d", next, getpid())
      let fd = open(
        paths.queue.appendingPathComponent(name).path,
        O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        if fd >= 0 { close(fd) }
        throw Failure(.appUnavailable, "Cannot create a queue ticket.")
      }
      return Ticket(name: name, fd: fd)
    }
  }

  private func removeTicket(_ ticket: Ticket) {
    _ = try? withQueueLock {
      unlink(paths.queue.appendingPathComponent(ticket.name).path)
    }
    close(ticket.fd)
    Self.poke(paths)
  }

  /// Live ticket names in order. Removes tickets whose owners have exited.
  func liveTickets() -> [String] {
    (try? withQueueLock { () -> [String] in
      let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.queue.path)) ?? []
      var live: [String] = []
      for name in names.sorted() where !name.hasPrefix(".") {
        let path = paths.queue.appendingPathComponent(name).path
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 { continue }
        // Our own ticket is held by this process via another descriptor: still "taken".
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
          unlink(path)  // owner exited: stale
        } else {
          live.append(name)
        }
        close(fd)
      }
      return live
    }) ?? []
  }

  /// Touches the queue directory so sleeping waiters wake now instead of at their re-check.
  static func poke(_ paths: Paths) {
    let p = paths.queue.appendingPathComponent(".poke-\(getpid())").path
    let fd = open(p, O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
    if fd >= 0 { close(fd) }
    unlink(p)
  }
}

/// Sleeps until one of the paths changes or the timeout passes (kqueue, no polling).
public enum FileWatch {
  public static func wait(paths: [String], timeout: Double) {
    let kq = kqueue()
    guard kq >= 0 else {
      pauseFor(timeout)
      return
    }
    defer { close(kq) }
    var fds: [Int32] = []
    defer { fds.forEach { close($0) } }
    var changes: [kevent] = []
    for path in paths {
      let fd = open(path, O_EVTONLY | O_CLOEXEC)
      guard fd >= 0 else { continue }
      fds.append(fd)
      var ev = kevent()
      ev.ident = UInt(fd)
      ev.filter = Int16(EVFILT_VNODE)
      ev.flags = UInt16(EV_ADD | EV_CLEAR)
      ev.fflags = UInt32(NOTE_WRITE | NOTE_EXTEND | NOTE_DELETE | NOTE_RENAME | NOTE_ATTRIB)
      changes.append(ev)
    }
    var out = kevent()
    // Wake in short slices so Ctrl-C is honoured promptly.
    let deadline = now() + timeout
    while !interrupted {
      let slice = min(0.25, deadline - now())
      if slice <= 0 { return }
      var ts = timespec(tv_sec: Int(slice), tv_nsec: Int((slice - Double(Int(slice))) * 1e9))
      let n = changes.withUnsafeBufferPointer { buf in
        kevent(kq, buf.baseAddress, Int32(buf.count), &out, 1, &ts)
      }
      changes = []  // registered once
      if n != 0 { return }
    }
  }
}
