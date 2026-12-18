import Foundation
import SQLite3
import SkyKit

// Plain assertion runner (Command Line Tools ship no XCTest). Exit 1 on any failure.
var failures = 0, passed = 0
func check(_ cond: @autoclosure () throws -> Bool, _ name: String, line: Int = #line) {
  do {
    if try cond() { passed += 1 } else { failures += 1; print("FAIL \(name) (line \(line))") }
  } catch { failures += 1; print("FAIL \(name): threw \(error) (line \(line))") }
}
func throwsKind(_ kind: Kind, _ body: () throws -> Void) -> Bool {
  do { try body(); return false } catch let f as Failure { return f.kind == kind } catch { return false }
}

let tmpBase: String = {
  var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
  return realpath(NSTemporaryDirectory(), &buf) != nil ? String(cString: buf) : NSTemporaryDirectory()
}()  // SQLite's NOFOLLOW open rejects the /var symlink
let tmp = URL(fileURLWithPath: tmpBase).appendingPathComponent("sky-tests-\(getpid())")
try? FileManager.default.removeItem(at: tmp)
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

// MARK: TitleRequest

do {
  let r = TitleRequest(format: .text, marker: "ABCDEF0123")
  check(r.instructions("Say hi").contains("“OK <answer> ABCDEF0123”"), "instructions carry marker")
  check(r.parse("OK hello world ABCDEF0123") == TitleReply(answer: "hello world", blocked: false), "parse OK")
  check(r.parse("NO cannot see it ABCDEF0123")?.blocked == true, "parse NO")
  check(r.parse("OK hello ZZZZZZZZZZ") == nil, "other marker rejected")
  check(r.parse("OK <answer> ABCDEF0123") == nil, "placeholder rejected")
  check(r.parse("OK cut off… ABCDEF0123") == nil, "truncated rejected")
  check(r.parse("LINES [\"a\",\"b\"] ABCDEF0123")?.lines == true, "LINES form")
  check(TitleRequest.newMarker().count == 10, "marker length")
  check(TitleRequest.newMarker() != TitleRequest.newMarker(), "markers differ")
}

// MARK: Answer

do {
  check(try Answer("{\"id\":12345678901234567890}", format: .json).text == "{\"id\":12345678901234567890}", "big int kept")
  check(throwsKind(.invalidResponse) { _ = try Answer("{\"a\":1,\"a\":2}", format: .json) }, "duplicate key rejected")
  check(try Answer("[\"x\",\"y\"]", format: .lines).text == "x\ny", "lines joined")
  check(throwsKind(.invalidResponse) { _ = try Answer("{\"a\":", format: .json) }, "broken json rejected")
}

// MARK: TitleStore on a synthetic Skydive schema-4 store

func makeStore(version: Int) throws -> (URL, OpaquePointer) {
  let root = tmp.appendingPathComponent("Tasks-\(version)-\(UUID().uuidString.prefix(4))")
  let folder = root.appendingPathComponent(String(repeating: "a", count: 64))
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  var db: OpaquePointer?
  sqlite3_open(folder.appendingPathComponent("primary.sqlite3").path, &db)
  sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA user_version=\(version); CREATE TABLE tasks(id INTEGER PRIMARY KEY, record BLOB);", nil, nil, nil)
  return (root, db!)
}
func exec(_ db: OpaquePointer, _ sql: String, _ json: String, _ id: Int? = nil) {
  var s: OpaquePointer?
  sqlite3_prepare_v2(db, sql, -1, &s, nil)
  sqlite3_bind_text(s, 1, json, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
  if let id { sqlite3_bind_int(s, 2, Int32(id)) }
  sqlite3_step(s)
  sqlite3_finalize(s)
}
func insert(_ db: OpaquePointer, _ json: String) { exec(db, "INSERT INTO tasks(record) VALUES (?1)", json) }
func update(_ db: OpaquePointer, _ id: Int, _ json: String) { exec(db, "UPDATE tasks SET record=?1 WHERE id=?2", json, id) }
func rec(_ request: String, _ state: String, _ title: String?, sub: String = "s1") -> String {
  let t = title.map { "\"title\":\"\($0)\"," } ?? ""
  return "{\(t)\"request\":\"\(request)\",\"state\":\"\(state)\",\"source\":\"typed\",\"submission_id\":\"\(sub)\"}"
}

do {
  let (root, db) = try makeStore(version: 4)
  insert(db, rec("Task: old task OLDOLDOLD0", "done", "OK old OLDOLDOLD0"))  // predates us: ignored
  let store = try TitleStore(root: root)
  check(store.firstRow == 1, "first row captured")
  check(try store.poll(marker: "OLDOLDOLD0") == .none, "older rows ignored")
  check(try store.poll(marker: "MARKERAAAA") == .none, "nothing yet")
  // Two callers send identical words with different markers (scenario S12).
  insert(db, rec("Task: same words OK <answer> MARKERAAAA", "working", nil, sub: "a"))
  insert(db, rec("Task: same words OK <answer> MARKERBBBB", "working", nil, sub: "b"))
  check(try store.poll(marker: "MARKERAAAA") == .working(row: 2, state: "working"), "own row found while working")
  update(db, 2, rec("Task: same words OK <answer> MARKERAAAA", "done", "OK forty two MARKERAAAA", sub: "a"))
  check(try store.poll(marker: "MARKERAAAA") == .done(row: 2, title: "OK forty two MARKERAAAA"), "own title read")
  let other = try TitleStore(root: root, resumeFrom: 1)  // like `sky wait`
  check(try other.poll(marker: "MARKERBBBB") == .working(row: 3, state: "working"), "resume finds the other job")
  // A marker that appears twice must fail closed.
  insert(db, rec("Task: dup DUPDUPDUP0", "working", nil, sub: "c"))
  insert(db, rec("Task: dup again DUPDUPDUP0", "working", nil, sub: "d"))
  check(throwsKind(.unconfirmed) { _ = try other.poll(marker: "DUPDUPDUP0") }, "duplicate marker fails closed")
  sqlite3_close(db)
}
do {
  let (root, db) = try makeStore(version: 3)
  check(throwsKind(.storeChanged) { _ = try TitleStore(root: root) }, "schema 3 refused")
  sqlite3_close(db)
}
check(throwsKind(.storeChanged) { _ = try TitleStore(root: tmp.appendingPathComponent("missing")) }, "missing store refused")

// MARK: Journal

do {
  let paths = Paths(root: tmp.appendingPathComponent("home"))
  try paths.ensure()
  let j = Journal(paths: paths)
  var job = Job(id: Journal.newID(), pid: 999_999, created: Date(), updated: Date(), state: .placing,
                task: "t", format: "text", marker: "M", submitted: false)
  try j.save(&job)
  let back = try j.load(job.id)
  check(back.id == job.id && back.state == .placing, "journal round trip")
  check(back.effectiveState == "abandoned", "dead owner before send = abandoned")
  job.state = .posting
  try j.save(&job)
  check(try j.load(job.id).effectiveState == "unknown", "dead owner while posting = unknown")
  check(throwsKind(.usage) { _ = try j.load("../etc") }, "job id validated")
  check(throwsKind(.notFound) { _ = try j.load("jzzzzzzzz") }, "missing job")
  var info = stat()
  check(stat(paths.jobs.path, &info) == 0 && (info.st_mode & 0o777) == 0o700, "jobs dir is 0700")
}

// MARK: Exit codes

check(Kind.ok.exitCode == 0 && Kind.busy.exitCode == 75 && Kind.pending.exitCode == 2 && Kind.permission.exitCode == 77, "exit codes")

try? FileManager.default.removeItem(at: tmp)
print("\(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
