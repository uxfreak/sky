import AppKit
import ApplicationServices
import Security

// Accessibility driver adapted from skydive-mac-cli Session.swift and Setup.swift
// (MIT, © 2026 PallavAg). Kept: PID-targeted key events, AXSelectedText placement, draft and
// focus verification before one Return, signature checks. Changed: no global state, an
// idle query that also sees the human's own task (S06), and unconfirmed submits keep polling.

public enum IdleState: Equatable, Sendable {
  case idle
  case working  // a task (CLI or human) or voice is running
  case draft  // the composer holds text someone else typed
  case transitioning
  case unavailable(String)
}

/// What the runner needs from the desktop. `AXDesktop` is real; `FakeDesktop` is for tests.
public protocol Desktop: AnyObject {
  func checkPermissions(prompt: Bool) throws
  /// Finds (and if allowed, launches) Skydive. Returns true if it was launched cold.
  @discardableResult func resolve(launch: Bool) throws -> Bool
  func idleState() -> IdleState
  func prepare(_ instructions: String) throws
  /// Sends Return exactly once. Returns false if the draft didn't visibly clear (may still be sent).
  func submit() throws -> Bool
  var sent: Bool { get }
  var terminated: Bool { get }
  func finish(completed: Bool, keepOpen: Bool)
}

typealias AX = AXUIElement
func attr(_ e: AX, _ key: String) -> CFTypeRef? {
  var v: CFTypeRef?
  AXUIElementCopyAttributeValue(e, ("AX" + key) as CFString, &v)
  return v
}
func str(_ e: AX, _ k: String) -> String { attr(e, k) as? String ?? "" }
func on(_ e: AX, _ k: String) -> Bool { (attr(e, k) as? NSNumber)?.boolValue == true }
func children(_ e: AX) -> [AX] { attr(e, "Children") as? [AX] ?? [] }
func value(_ e: AX) -> String? { attr(e, "Value") as? String }
func find(_ e: AX, depth: Int = 9, matching: (AX) -> Bool) -> AX? {
  if matching(e) { return e }
  if depth > 0 {
    for c in children(e) {
      if let found = find(c, depth: depth - 1, matching: matching) { return found }
    }
  }
  return nil
}

public final class AXDesktop: Desktop {
  static let skyID = "com.openai.sky.dive"
  static let chatID = "com.openai.codex"
  static let prefix = "Task: "

  let log: Log
  var sky: NSRunningApplication?
  var root: AX?
  var opened = false, requested = false, confirmed = false
  public private(set) var sent = false
  var prompt = ""

  public init(log: Log) { self.log = log }

  public var terminated: Bool { sky?.isTerminated ?? true }

  // MARK: Permissions and identity

  public func checkPermissions(prompt: Bool) throws {
    let desktop = CGSessionCopyCurrentDictionary() as? [String: Any]
    guard let desktop, desktop["CGSSessionScreenIsLocked"] as? Bool != true,
      desktop["kCGSSessionOnConsoleKey"] as? Bool != false
    else { throw Failure(.desktop, "Use a local, unlocked macOS desktop session.") }
    if prompt && !AXIsProcessTrusted() {
      let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
      _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
    if prompt && AXIsProcessTrusted() && !CGPreflightPostEventAccess() { _ = CGRequestPostEventAccess() }
    guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
      throw Failure(
        .permission,
        "Allow the app that runs sky (your terminal or agent host) in System Settings → Privacy & Security → Accessibility, then retry."
      )
    }
  }

  static func apps(_ id: String) -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { !$0.isTerminated }
  }
  static func requirement(_ id: String) throws -> SecRequirement {
    var req: SecRequirement?
    let spec = "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"2DC432GLL2\""
    guard SecRequirementCreateWithString(spec as CFString, [], &req) == errSecSuccess, let req else {
      throw Failure(.appUnavailable, "Cannot validate the OpenAI app signature.")
    }
    return req
  }
  static func verify(_ app: NSRunningApplication, _ id: String) throws {
    var code: SecCode?
    let attributes = [kSecGuestAttributePid as String: app.processIdentifier] as CFDictionary
    let req = try requirement(id)
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
      SecCodeCheckValidity(code, [], req) == errSecSuccess
    else { throw Failure(.appUnavailable, "Could not verify the running OpenAI app’s signature.") }
  }

  // MARK: Resolve and launch

  @discardableResult public func resolve(launch: Bool) throws -> Bool {
    let cold = Self.apps(Self.skyID).isEmpty
    if cold {
      guard launch else {
        throw Failure(.appUnavailable, "Skydive is not running. Open it from ChatGPT, or run sky without --no-launch.")
      }
      log.stage("opening Skydive through ChatGPT")
      try launchThroughChatGPT()
    }
    let matches = Self.apps(Self.skyID)
    guard matches.count == 1, let app = matches.first else {
      throw Failure(
        matches.isEmpty ? .appUnavailable : .busy,
        matches.isEmpty ? "Skydive did not start. Open it from ChatGPT and finish setup." : "Close extra copies of Skydive.")
    }
    try Self.verify(app, Self.skyID)
    sky = app
    let r = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(r, 1.0)
    root = r
    if cold { try settleAfterLaunch() }
    return cold
  }

  func host() throws -> NSRunningApplication {
    if let running = Self.apps(Self.chatID).first {
      try Self.verify(running, Self.chatID)
      return running
    }
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.chatID) else {
      throw Failure(.appUnavailable, "Install the ChatGPT Mac app, sign in, then open Skydive from its sidebar.")
    }
    var code: SecStaticCode?
    let req = try Self.requirement(Self.chatID)
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
      SecStaticCodeCheckValidity(code, [], req) == errSecSuccess
    else { throw Failure(.appUnavailable, "Cannot verify the ChatGPT app’s signature.") }
    var finished = false
    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
      finished = true
    }
    waitFor(14, every: 0.12) { finished }
    guard let app = Self.apps(Self.chatID).first else {
      throw Failure(.appUnavailable, "Open ChatGPT and sign in, then retry.")
    }
    try Self.verify(app, Self.chatID)
    return app
  }

  func launchThroughChatGPT() throws {
    let chat = try host()
    if Self.apps(Self.skyID).isEmpty {
      _ = chat.activate(options: [])
      waitFor(1.2, every: 0.055) { chat.isActive }
      let r = AXUIElementCreateApplication(chat.processIdentifier)
      AXUIElementSetMessagingTimeout(r, 0.5)
      var button: AX?
      waitFor(9, every: 0.35) {
        if !Self.apps(Self.skyID).isEmpty { return true }
        button = Self.launchButton(r)
        return button != nil
      }
      try checkInterrupt()
      if Self.apps(Self.skyID).isEmpty {
        guard let button, AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
          throw Failure(.appUnavailable, "Select Skydive in the ChatGPT sidebar and finish its setup, then retry.")
        }
      }
    }
    waitFor(15, every: 0.1) { Self.apps(Self.skyID).first?.isFinishedLaunching == true }
    try checkInterrupt()
  }

  /// Walks container roles only, looking for an exact "Open Skydive" button. Never types into ChatGPT.
  static func launchButton(_ root: AX) -> AX? {
    guard let windows = attr(root, "Windows") as? [AX] else { return nil }
    var queue = Array(windows.prefix(4))
    var index = 0
    let deadline = now() + 1.5
    while index < min(queue.count, 1600), now() < deadline {
      let e = queue[index]
      index += 1
      let role = str(e, "Role")
      if role == "AXButton", on(e, "Enabled"),
        str(e, "Title") == "Open Skydive" || str(e, "Description") == "Open Skydive"
      { return e }
      if ["AXGroup", "AXWindow", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXToolbar", "AXSection"].contains(role) {
        queue.append(contentsOf: children(e).prefix(70))
      }
    }
    return nil
  }

  func settleAfterLaunch() throws {
    let refreshAt = now() + 1.35
    var refreshed = false, switched = false
    var stableSince: Double?
    let ready = waitFor(12, every: 0.12) {
      if now() > refreshAt && !refreshed && self.item("Hide Composer") != nil {
        refreshed = true
        self.refreshLauncher()
      }
      if !switched && self.item("Stop Voice") != nil {
        switched = self.press("Stop Voice")
      }
      let filled = self.launcher() == nil
        ? self.item("Show Composer") != nil
        : (self.item("Hide Composer") != nil && self.field() != nil)
      if !filled || !self.notRunning() {
        stableSince = nil
        return false
      }
      if let start = stableSince { return now() - start > 0.75 }
      stableSince = now()
      return false
    }
    try checkInterrupt()
    guard ready else {
      throw Failure(.appUnavailable, "Finish sign-in and Skydive onboarding in ChatGPT, grant its permissions, then retry.")
    }
  }

  func refreshLauncher() {
    guard let sky, launcher() != nil, notRunning(), item("Hide Composer") != nil, field() == nil else { return }
    _ = sky.hide()
    pauseFor(0.15)
    _ = sky.unhide()
    pauseFor(0.15)
    _ = sky.activate(options: [])
    waitFor(1.2) { self.field() != nil }
  }

  // MARK: Menu and composer

  func item(_ name: String) -> AX? {
    guard let root, let bar = attr(root, "MenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID(),
      let session = children(bar as! AX).first(where: { str($0, "Title") == "Session" }),
      let menu = children(session).first
    else { return nil }
    return children(menu).first { str($0, "Title") == name && on($0, "Enabled") }
  }
  @discardableResult func press(_ name: String) -> Bool {
    guard let e = item(name) else { return false }
    return AXUIElementPerformAction(e, kAXPressAction as CFString) == .success
  }
  func launcher() -> AX? {
    guard let root else { return nil }
    return (attr(root, "Windows") as? [AX])?.first { str($0, "Title") == "Skydive Launcher" }
  }
  func field() -> AX? {
    guard let w = launcher() else { return nil }
    return find(w) { str($0, "Role") == "AXTextArea" && str($0, "Description") == "Instructions" }
  }
  func notRunning() -> Bool { item("Stop Skydive") == nil && item("Stop Voice") == nil }

  public func idleState() -> IdleState {
    guard let sky, !sky.isTerminated, root != nil else { return .unavailable("Skydive is not running") }
    if !notRunning() || item("Stop Skydive and Hide Composer") != nil { return .working }
    let closed = item("Show Composer") != nil
    if !closed && item("Hide Composer") == nil {
      return .unavailable("Cannot find Skydive’s Session menu. Check the app version and language.")
    }
    if closed { return launcher() != nil ? .transitioning : .idle }
    guard let f = field() else { return .transitioning }
    return value(f) == "" ? .idle : .draft
  }

  // MARK: Place and submit

  func key(_ code: CGKeyCode, _ text: String? = nil) throws {
    try checkInterrupt()
    guard let sky, !sky.isTerminated else { throw Failure(.appUnavailable, "Skydive exited.") }
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
      let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
    else { throw Failure(.permission, "Unable to create keyboard events.") }
    for event in [down, up] {
      event.flags = []
      if let text {
        let u = Array(text.utf16)
        event.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
      }
      event.postToPid(sky.processIdentifier)  // only Skydive receives these keys
    }
  }

  var warm: Bool {
    guard let root, let w = launcher(), let keyWin = attr(root, "FocusedWindow"), CFEqual(w, keyWin),
      let editor = field(), value(editor) == ""
    else { return false }
    return true
  }

  func openComposer() throws -> AX {
    try checkInterrupt()
    opened = item("Show Composer") != nil
    guard notRunning(), item("Stop Skydive and Hide Composer") == nil else {
      throw Failure(.busy, "Skydive became busy. Nothing was sent.")
    }
    if opened {
      guard press("Show Composer") else { throw Failure(.appUnavailable, "Could not open the composer.") }
      requested = true
    }
    var changedVoice = false
    let ready = waitFor(6, every: 0.045) {
      if self.requested && !changedVoice && self.item("Stop Voice") != nil {
        changedVoice = self.press("Stop Voice")
        if changedVoice { self.log.stage("Skydive opened in voice mode; switched to text") }
      }
      return self.field() != nil && self.item("Stop Voice") == nil
    }
    try checkInterrupt()
    guard ready, let f = field(), value(f) == "" else {
      throw Failure(.draftPresent, "No empty text composer. Nothing was sent.")
    }
    return f
  }

  func begin(_ f: AX, conservative: Bool = false) throws -> Bool {
    guard let sky, value(f) == "" else { return false }
    if !on(f, "Focused") {
      _ = sky.hide()
      pauseFor(conservative ? 0.42 : 0.045)
      waitFor(0.25) { !sky.isActive }
      if conservative {
        _ = sky.unhide()
        pauseFor(0.30)
      }
      _ = sky.activate(options: [])
      guard waitFor(0.65, { sky.isActive }) else { return false }
      if conservative { pauseFor(0.38) }
    }
    guard let target = field(), value(target) == "", item("Stop Voice") == nil else { return false }
    try key(0, Self.prefix)
    return waitFor(0.5) { on(target, "Focused") && value(target) == Self.prefix }
  }

  public func prepare(_ instructions: String) throws {
    let initial = try openComposer()
    if warm && !on(initial, "Focused") {
      _ = AXUIElementSetAttributeValue(initial, kAXFocusedAttribute as CFString, kCFBooleanTrue)
      waitFor(0.12) { on(initial, "Focused") }
    }
    prompt = Self.prefix + instructions
    if try !begin(initial) {
      try checkInterrupt()
      guard let fresh = field(), value(fresh) == "", notRunning() else {
        throw Failure(.busy, "Focus changed. Nothing was sent.")
      }
      log.stage("retrying on an empty composer")
      guard try begin(fresh, conservative: true) else {
        throw Failure(.permission, "No keyboard focus in Skydive. Nothing was sent.")
      }
    }
    try checkInterrupt()
    guard let editor = field(), on(editor, "Focused"), value(editor) == Self.prefix else {
      throw Failure(.busy, "Unverified draft. Return withheld; nothing was sent.")
    }
    let status = AXUIElementSetAttributeValue(editor, "AXSelectedText" as CFString, instructions as CFString)
    if status != .success && value(editor) == Self.prefix {
      var chunk = ""
      for scalar in instructions.unicodeScalars {
        if chunk.utf16.count + scalar.utf16.count > 24 {
          guard on(editor, "Focused") else { throw Failure(.busy, "Focus lost. Return withheld; nothing was sent.") }
          try key(0, chunk)
          chunk = ""
        }
        chunk.unicodeScalars.append(scalar)
      }
      if !chunk.isEmpty && on(editor, "Focused") { try key(0, chunk) }
    }
    guard waitFor(0.75, { value(editor) == self.prompt && on(editor, "Focused") }) else {
      throw Failure(.busy, "The draft did not match the task. Return withheld; nothing was sent.")
    }
  }

  public func submit() throws -> Bool {
    try checkInterrupt()
    guard let draft = field(), on(draft, "Focused"), let actual = value(draft), actual == prompt,
      item("Stop Voice") == nil
    else { throw Failure(.busy, "The draft or focus changed. Return withheld; nothing was sent.") }
    try key(36)  // Return, once. Never repeated.
    sent = true
    confirmed = waitFor(2, cleanup: true) {
      value(draft) == "" || self.field().map { value($0) == "" } == true
    }
    return confirmed
  }

  // MARK: Finish

  public func finish(completed: Bool, keepOpen: Bool) {
    guard let sky, !sky.isTerminated else { return }
    if !sent {
      // Clear only our own exact draft, then close the composer if we opened it.
      if let f = field(), !prompt.isEmpty, value(f) == prompt || value(f) == Self.prefix {
        _ = clearOwned(f, exact: value(f) ?? "")
      }
      if requested, let f = field(), value(f) == "" { press("Hide Composer") }
      return
    }
    // Leave uncertain submissions running; never hide over unfinished work.
    guard completed, requested, !keepOpen else { return }
    if waitFor(1.5, every: 0.08, { self.notRunning() && self.item("Hide Composer") != nil }),
      let f = field(), value(f) == "", notRunning(), press("Hide Composer")
    {
      waitFor(2.5, every: 0.06, cleanup: true) { self.launcher() == nil && self.item("Show Composer") != nil }
    }
  }
}

func clearOwned(_ f: AX, exact: String) -> Bool {
  guard !exact.isEmpty, value(f) == exact else { return false }
  var range = CFRange(location: 0, length: exact.utf16.count)
  guard let selection = AXValueCreate(.cfRange, &range),
    AXUIElementSetAttributeValue(f, "AXSelectedTextRange" as CFString, selection) == .success,
    str(f, "SelectedText") == exact, value(f) == exact
  else { return false }
  return AXUIElementSetAttributeValue(f, "AXSelectedText" as CFString, "" as CFString) == .success
    && value(f) == ""
}

/// Test double: simulates one Skydive. Like the real app, a sent task keeps "working" after the
/// caller returns or dies, until its due time. Records each task's start/end so overlap can be
/// detected. Selected only by SKY_TEST_FAKE=1 with SKY_HOME set; every result says "fake".
public final class FakeDesktop: Desktop {
  let home: URL
  var busyFile: URL { home.appendingPathComponent("fake-busy") }
  var logFile: URL { home.appendingPathComponent("fake-log") }
  let workMs: Int
  public private(set) var sent = false
  public var terminated: Bool { false }
  var instructions = ""

  public init(home: URL, workMs: Int) {
    self.home = home
    self.workMs = workMs
  }
  static func nowMs() -> Int { Int(Date().timeIntervalSince1970 * 1000) }
  public func checkPermissions(prompt: Bool) throws {}
  public func resolve(launch: Bool) throws -> Bool { false }
  public func idleState() -> IdleState {
    guard let text = try? String(contentsOf: busyFile, encoding: .utf8) else { return .idle }
    let parts = text.split(separator: " ")
    if let due = parts.first.flatMap({ Int($0) }), Self.nowMs() < due { return .working }
    if parts.count > 1 { append("end \(parts[1]) \(Self.nowMs())") }
    unlink(busyFile.path)
    return .idle
  }
  public func prepare(_ instructions: String) throws {
    self.instructions = instructions
    if FileManager.default.fileExists(atPath: busyFile.path) { append("OVERLAP \(getpid())") }
  }
  public func submit() throws -> Bool {
    let due = Self.nowMs() + workMs
    // Overlap detector: the busy file must not exist (nobody else is "driving").
    let fd = open(busyFile.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
    if fd < 0 { append("OVERLAP \(getpid())") } else {
      _ = "\(due) \(getpid())".withCString { write(fd, $0, strlen($0)) }
      close(fd)
    }
    append("start \(getpid()) \(Self.nowMs())")
    sent = true
    let marker = instructions.components(separatedBy: " ").last { $0.count == 11 && $0.hasSuffix("\u{201D}") }
      .map { String($0.dropLast()) } ?? "?"
    try? "\(due) OK fake-\(getpid()) \(marker)".write(
      to: home.appendingPathComponent("fake-title-\(getpid())"), atomically: true, encoding: .utf8)
    return true
  }
  public func finish(completed: Bool, keepOpen: Bool) {}
  func append(_ line: String) {
    let fd = open(logFile.path, O_CREAT | O_WRONLY | O_APPEND, 0o600)
    guard fd >= 0 else { return }
    _ = (line + "\n").withCString { write(fd, $0, strlen($0)) }
    close(fd)
  }
}
