import Foundation
import SkyKit

let help = """
  sky \(skyVersion) · run desktop tasks through ChatGPT Skydive, safely from many sessions

  Usage
    sky run [options] "task"     Queue, send once, print the answer      (also: sky "task")
    sky run [options] -          Read the task from stdin
    sky wait <job> [--timeout S] Attach to a sent job; never resends
    sky status [<job>]           Queue, slot holder, Skydive readiness; or one job
    sky jobs [--limit N]         Recent jobs, newest first (kept 7 days)
    sky check                    Readiness only; never launches or touches the UI
    sky setup                    Ask macOS to allow the app running sky (Touch ID), then check

  Run options
    --format text|lines|json     Shape of the answer (default text)
    --timeout S                  Reply deadline after sending (default 120, or SKY_TIMEOUT)
    --queue-timeout S            Max wait for your turn (default 600)
    --no-wait                    Fail at once (exit 75) if another session or task is active
    --detach                     Return the job id right after sending (exit 2, kind pending)
    --no-launch                  Don't open Skydive if it isn't running
    --keep-open                  Leave the composer open afterwards

  Output
    --json                       One JSON envelope on stdout (ok, kind, answer, job, queue)
    --quiet                      No progress on stderr      --timing  progress with ms

  Many sessions may call sky at once: they wait in a fair queue, one task drives Skydive at a
  time, and the human's own Skydive task counts as busy. A sent task is never resent; after a
  timeout or Ctrl-C use `sky wait <job>`. Exit: 0 ok · 2 pending/unconfirmed · 4 blocked ·
  64 usage · 69 unavailable · 75 busy/queue timeout · 77 permission · 130 cancelled.
  """

// MARK: - Arguments

struct Args {
  var command = "run"
  var positional: [String] = []
  var json = false, quiet = false, timing = false
  var run = RunOptions(task: "")
  var limit = 20
}

func parse(_ argv: [String]) throws -> Args {
  var a = Args()
  if let t = ProcessInfo.processInfo.environment["SKY_TIMEOUT"], let v = Double(t), v > 0 { a.run.timeout = v }
  var it = argv.makeIterator()
  let commands = ["run", "wait", "status", "jobs", "check", "setup", "help", "version"]
  var sawCommand = false
  func number(_ flag: String) throws -> Double {
    guard let s = it.next(), let v = Double(s), v > 0, v <= 86_400 else {
      throw Failure(.usage, "\(flag) needs a number of seconds between 0 and 86400.")
    }
    return v
  }
  while let arg = it.next() {
    switch arg {
    case "--json": a.json = true
    case "--quiet", "-q": a.quiet = true
    case "--timing": a.timing = true
    case "--format":
      guard let v = it.next(), let f = AnswerFormat(rawValue: v) else {
        throw Failure(.usage, "--format is text, lines or json.")
      }
      a.run.format = f
    case "--timeout": a.run.timeout = try number(arg)
    case "--queue-timeout": a.run.queueTimeout = try number(arg)
    case "--no-wait": a.run.noWait = true
    case "--detach": a.run.detach = true
    case "--no-launch": a.run.launch = false
    case "--keep-open": a.run.keepOpen = true
    case "--limit":
      guard let v = it.next(), let n = Int(v), n > 0 else { throw Failure(.usage, "--limit needs a positive number.") }
      a.limit = n
    case "-h", "--help": a.command = "help"; sawCommand = true
    case "--version", "-V": a.command = "version"; sawCommand = true
    case "--":
      while let rest = it.next() { a.positional.append(rest) }
    default:
      if arg.hasPrefix("-") && arg != "-" { throw Failure(.usage, "Unknown option \(arg). See sky --help.") }
      if !sawCommand && a.positional.isEmpty && commands.contains(arg) {
        a.command = arg
        sawCommand = true
      } else {
        a.positional.append(arg)
      }
    }
  }
  if a.command == "run" {
    guard a.positional.count == 1 else {
      throw Failure(.usage, a.positional.isEmpty ? "Give one quoted task, or - for stdin. See sky --help." : "Quote the task as one argument.")
    }
    a.run.task = try readTask(a.positional[0])
  }
  return a
}

func readTask(_ arg: String) throws -> String {
  var task = arg
  if arg == "-" {
    var data = Data()
    while data.count <= 65_536, let part = try FileHandle.standardInput.read(upToCount: 65_537 - data.count), !part.isEmpty {
      data.append(part)
    }
    guard data.count <= 65_536, let text = String(data: data, encoding: .utf8) else {
      throw Failure(.usage, "Expected UTF-8 input up to 64 KiB.")
    }
    task = text
  }
  task = task.trimmingCharacters(in: .whitespacesAndNewlines)
  // A line break in the task must never become a separate Return.
  task = task.components(separatedBy: .newlines).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
  guard !task.isEmpty else { throw Failure(.usage, "The task is empty.") }
  guard task.rangeOfCharacter(from: .controlCharacters) == nil else {
    throw Failure(.usage, "Unsupported control character in the task.")
  }
  return task
}

// MARK: - Output

func jobFields(_ j: Job) -> [String: Any] {
  var f: [String: Any] = [
    "id": j.id, "state": j.effectiveState, "submitted": j.submitted, "marker": j.marker,
    "created": ISO8601DateFormatter().string(from: j.created),
  ]
  if let r = j.taskRow { f["task_row"] = r }
  return f
}

func emit(_ out: Outcome, json: Bool, log: Log, fake: Bool) -> Int32 {
  if json {
    var o: [String: Any] = ["ok": out.kind == .ok, "kind": out.kind.rawValue, "version": skyVersion, "elapsed_ms": log.elapsedMs]
    o["retryable"] = !(out.job?.submitted ?? false) && [.busy, .queueTimeout, .draftPresent, .cancelled].contains(out.kind)
    if let m = out.message { o[out.kind == .pending ? "note" : "error"] = m }
    if let j = out.job { o["job"] = jobFields(j); o["submitted"] = j.submitted } else { o["submitted"] = false }
    if let w = out.queueWaitedMs { o["queue"] = ["waited_ms": w, "position": out.queuePosition ?? 0, "ticket": out.queueTicket ?? 0] }
    if let a = out.answer { o["answer"] = a.text; if let l = a.lines { o["data"] = l } }
    if out.kind == .blocked { o["answer"] = NSNull(); o["reason"] = out.message ?? "" }
    if fake { o["fake"] = true }
    for (k, v) in out.extra { o[k] = v }
    if var data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]) {
      if let raw = out.answer?.json {  // validated JSON answer goes in verbatim, keeping big ints exact
        data.removeLast()
        data.append(contentsOf: ",\"data\":".utf8)
        data.append(contentsOf: raw.utf8)
        data.append(125)
      }
      data.append(10)
      FileHandle.standardOutput.write(data)
    }
  } else {
    if let a = out.answer, !(a.lines?.isEmpty ?? false) { print(a.text) }
    if out.kind != .ok {
      let id = out.job.map { " [job \($0.id)]" } ?? ""
      FileHandle.standardError.write(Data("sky: \(out.kind.rawValue): \(out.message ?? "")\(id)\n".utf8))
    }
  }
  return out.kind.exitCode
}

func printJSON(_ o: Any) {
  if var d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]) {
    d.append(10)
    FileHandle.standardOutput.write(d)
  }
}

// MARK: - Main

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
var sources: [DispatchSourceSignal] = []
for number in [SIGINT, SIGTERM, SIGHUP] {
  signal(number, SIG_IGN)
  let src = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
  src.setEventHandler { interrupted = true }
  src.resume()
  sources.append(src)
}

let argv = Array(CommandLine.arguments.dropFirst())
let wantsJSON = argv.contains("--json")
do {
  let args = try parse(argv)
  let log = Log(enabled: !args.quiet && isatty(2) == 1 || args.timing, timing: args.timing)
  let paths = Paths()
  let runner = Runner(paths: paths, log: log)
  if runner.fake { log.warn("TEST MODE: fake desktop (SKY_TEST_FAKE=1)") }
  switch args.command {
  case "help":
    print(help)
  case "version":
    print("sky \(skyVersion)")
  case "run":
    exit(emit(runner.run(args.run), json: args.json, log: log, fake: runner.fake))
  case "wait":
    guard args.positional.count == 1 else { throw Failure(.usage, "Usage: sky wait <job>") }
    exit(emit(runner.wait(id: args.positional[0], timeout: args.run.timeout), json: args.json, log: log, fake: runner.fake))
  case "status":
    if let id = args.positional.first {
      let j = try Journal(paths: paths).load(id)
      var rec = jobFields(j).merging(["kind": j.kind ?? NSNull(), "task": j.task]) { a, _ in a }
      if runner.fake { rec["fake"] = true }
      if args.json { printJSON(rec) }
      else { print("\(j.id)  \(j.effectiveState)  submitted=\(j.submitted)  \(j.kind ?? "")\n  \(j.task)") }
    } else {
      var s = runner.status()
      if runner.fake { s["fake"] = true }
      if args.json { printJSON(s) } else {
        for k in s.keys.sorted() { print("\(k): \(s[k]!)") }
      }
    }
  case "jobs":
    let list = runner.jobs(limit: args.limit)
    if args.json { printJSON(list.map(jobFields)) } else {
      if list.isEmpty { print("No jobs in the last 7 days.") }
      for j in list {
        let short = j.task.count > 60 ? String(j.task.prefix(57)) + "…" : j.task
        print("\(j.id)  \(j.effectiveState.padding(toLength: 9, withPad: " ", startingAt: 0))  \(short)")
      }
    }
  case "setup":
    let desktop = AXDesktop(log: log)
    do { try desktop.checkPermissions(prompt: true); print("Accessibility: allowed.") } catch {
      print("macOS is asking to allow the app that runs sky. In System Settings, switch it on and confirm with Touch ID.")
      print("Waiting up to 3 minutes…")
      let ok = waitFor(180, every: 1) { (try? desktop.checkPermissions(prompt: false)) != nil }
      print(ok ? "Accessibility: allowed." : "Still not allowed. If you just switched it on, restart the terminal app, then run sky check.")
      if !ok { exit(77) }
    }
    let s = runner.status()
    print("Skydive: \(s["skydive"] ?? "?") · store: \(s["store"] ?? "?")")
  case "check":
    let s = runner.status()
    let ok = s["permissions"] as? String == "ok" && s["problem"] == nil
    if args.json { printJSON(s.merging(["ok": ok]) { a, _ in a }) } else {
      print(ok ? "Ready (Skydive: \(s["skydive"] ?? "?"))" : "Not ready: \(s["skydive"] ?? s["problem"] ?? "?")")
    }
    exit(ok ? 0 : (s["permissions"] as? String == "missing" ? 77 : 69))
  default:
    throw Failure(.usage, "Unknown command.")
  }
} catch let f as Failure {
  if wantsJSON {
    let o: [String: Any] = ["ok": false, "kind": f.kind.rawValue, "error": f.message, "submitted": false, "retryable": false, "version": skyVersion]
    if let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) {
      FileHandle.standardOutput.write(d + Data([10]))
    }
  } else {
    FileHandle.standardError.write(Data("sky: \(f.message)\n".utf8))
  }
  exit(f.kind.exitCode)
}
