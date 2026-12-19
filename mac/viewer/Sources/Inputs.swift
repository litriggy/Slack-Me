// What the dashboard reads, and only that: the bot's state files, reduced to counts, times and statuses.
// Message text, people's addresses, review summaries and tokens are never decoded here (the activity list page reads
// texts through Store, as the popover does). Nothing is written.

import AppKit
import Darwin
import Foundation

// MARK: - Clock and paths (overridable, so fixtures render the same everywhere)

enum Env {
  #if SLACKME_SELFTEST
  static let vars = ProcessInfo.processInfo.environment
  /// A test override: SLACKME_TEST_<name>. Any such variable makes a test run.
  static func test(_ name: String) -> String? { vars["SLACKME_TEST_" + name] }
  /// A test run (fixtures, snapshots) never starts or stops the real bot, and the bot never sees these variables.
  static func isTestRun(_ env: [String: String] = vars) -> Bool {
    env.keys.contains { $0.hasPrefix("SLACKME_TEST_") }
  }
  #else
  /// The app that ships reads no test override (SLACKME_TEST_* are a test build's: mac/viewer/build.sh SELFTEST=1), so
  /// it is never a test run. The bot is still started without them (botEnvironment).
  static func test(_ name: String) -> String? { nil }
  static func isTestRun() -> Bool { false }
  #endif
  /// SLACKME_TEST_NOW=<ISO 8601> freezes "now" for fixture snapshots and the selftest.
  static let fixedNow: Date? = test("NOW").flatMap { Event.parseDate($0) }
  static var now: Date { fixedNow ?? Date() }
  /// Offscreen renders (--snapshot): processes are assumed alive unless SLACKME_TEST_ASSUME_DOWN=1.
  static var snapshot = false
  static let assumeDown = test("ASSUME_DOWN") == "1"
  /// SLACKME_TEST_HOVER=1: offscreen renders draw the first row of each list hovered (hover states are otherwise live-only).
  static let hoverFirst = test("HOVER") == "1"
}

func stateFile(_ name: String) -> URL { stateDir.appendingPathComponent(name) }

func msDate(_ ms: Double?) -> Date? { ms.map { Date(timeIntervalSince1970: $0 / 1000) } }

/// A Slack ts ("1796980000.000100") as a Date.
func slackDate(_ ts: String?) -> Date? { ts.flatMap(Double.init).map { Date(timeIntervalSince1970: $0) } }

/// Slack permalink (thread-aware), the same shape the popover rows open.
func slackLink(channel: String?, ts: String?, threadTs: String? = nil) -> URL? {
  guard let base = slackBase, let ch = channel, let ts, !ts.isEmpty else { return nil }
  var s = "\(base)/\(ch)/p\(ts.replacingOccurrences(of: ".", with: ""))"
  if let th = threadTs, !th.isEmpty, th != ts { s += "?thread_ts=\(th)&cid=\(ch)" }
  return URL(string: s)
}

// MARK: - Processes (libproc: no permission prompt, our own user's processes only)

func exePath(_ pid: pid_t) -> String? {
  var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
  return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : nil
}

/// The path with every symlink resolved (as libproc reports executables); the path itself if it does not exist.
func canonicalPath(_ p: String) -> String {
  guard let r = realpath(p, nil) else { return p }
  defer { free(r) }
  return String(cString: r)
}

/// Whether a process's executable is exactly `want` (canonical): another install's watcher, with the same name, is not.
func sameExecutable(_ exe: String?, _ want: String) -> Bool {
  guard let exe, (exe as NSString).lastPathComponent == (want as NSString).lastPathComponent else { return false }
  return exe == want || canonicalPath(exe) == want
}

/// The processes running exactly this executable.
func pids(exe: String) -> [pid_t] {
  let want = canonicalPath(exe)
  return allPids().filter { sameExecutable(exePath($0), want) }
}

func allPids() -> [pid_t] {
  let n = proc_listallpids(nil, 0)
  guard n > 0 else { return [] }
  var list = [pid_t](repeating: 0, count: Int(n) + 64)
  let got = proc_listallpids(&list, Int32(list.count * MemoryLayout<pid_t>.size))
  return list.prefix(Int(max(got, 0))).filter { $0 > 0 }
}

/// Bots running on this Mac, any install's: node with src/poll.ts on its command line, or slackme-bot running (the
/// supervisor's isBot test).
func runningBots() -> [pid_t] {
  allPids().filter { pid in isBotProcess(exe: exePath(pid), args: processArgs(pid)) }
}

struct Probe {
  var pollerPid: Int32?
  var pollerAlive: Bool
  var watcherAlive: Bool
  var signalAuth: Bool
  /// What the app's own supervisor has to say (Supervisor.swift): a failed start, a restart loop, legacy mode.
  var supervisor: SupervisorNote? = nil
  /// Whether the watcher got to read Slack's log since its last start (nil: unknown).
  var watcherRead: WatcherRead? = nil
  /// config watcher.enabled (즉시 깨우기); off is a choice, not a failure.
  var watcherEnabled = true

  /// scanWatcher: false skips the libproc process scan (the popover's 3 s refresh only needs the poller).
  static func read(scanWatcher: Bool = true) -> Probe {
    let pid = (try? String(contentsOf: stateFile("poll.pid"), encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    let auth = FileManager.default.fileExists(atPath: stateFile("signal-auth.json").path)  // existence only: it holds a token
    // A copy that runs no watcher (a dev build with its data elsewhere) shows it as off, never the owner's as its own.
    let spec = AppPaths.watcherSpec()
    let enabled = spec?.enabled ?? false
    if Env.snapshot {
      let up = !Env.assumeDown
      return Probe(pollerPid: pid, pollerAlive: up, watcherAlive: up, signalAuth: up, watcherRead: watcherReadState(), watcherEnabled: enabled)
    }
    // poll.pid must name a live bot process (node or slackme-bot): after a crash the pid can be reused by something else.
    let alive = pid.map { kill($0, 0) == 0 && isBotExecutable(exePath($0)) } ?? false
    // This install's watcher only: its exact path and data root (isOurWatcher).
    let watcher = !scanWatcher || spec.map { !ourWatchers($0).isEmpty } == true
    return Probe(
      pollerPid: pid, pollerAlive: alive, watcherAlive: watcher, signalAuth: auth, supervisor: supervisorNote,
      watcherRead: scanWatcher ? watcherReadState() : nil, watcherEnabled: enabled)
  }
}

/// A running watcher can still be stuck: macOS holds its first read of Slack's log until the owner answers a privacy
/// prompt (when its Full Disk Access grant does not match the build). Read from the tail of state/watcher.log: fixed
/// phrases and timestamps only.
enum WatcherRead: Equatable {
  case reading
  case waiting(since: Date)
  case denied
}

func watcherReadState(_ path: String = stateFile("watcher.log").path) -> WatcherRead? {
  guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
  defer { try? fh.close() }
  let size = (try? fh.seekToEnd()) ?? 0
  try? fh.seek(toOffset: size > 16_384 ? size - 16_384 : 0)
  guard let data = try? fh.readToEnd() else { return nil }
  let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
  guard let i = lines.lastIndex(where: { $0.contains("[watcher] 시작") }) else { return nil }
  let after = lines[(i + 1)...]
  // An older watcher logs 감시 시작 even when the read fails, then 읽을 수 없음 a second later; a newer one logs 감시 시작
  // again when it finds Slack's log later. The last of the two counts.
  let denied = after.lastIndex(where: { $0.contains("Slack 로그를 읽을 수 없음") })
  let reading = after.lastIndex(where: { $0.contains("Slack 로그 감시 시작") })
  if let d = denied, reading.map({ $0 < d }) ?? true { return .denied }
  if reading != nil { return .reading }
  return ISO8601DateFormatter().date(from: String(lines[i].prefix(20))).map { .waiting(since: $0) }
}

// MARK: - state/health.json (written by src/health.ts)

struct Health: Decodable {
  struct Poll: Decodable { let daySec, nightSec, dayMaxSec: Double; let dayStartHour, dayEndHour: Int }
  struct Cfg: Decodable {
    let poll: Poll
    let repoRefreshIntervalSec, repoMaxAgeSec, answerTimeoutSec, knowledgeIntervalSec: Double
    let chatDecisionsIntervalMin: Double?
    let reviewApprovalTtlHours, reviewTimeoutMin: Double
    /// A pack's page title among its own cfg fields (Pack.health()), when it puts it there.
    let packTitle: String?
  }
  /// A line of a pack's own status, display-ready (e.g. today's usage of a limit); warn: needs a look.
  struct PackRow: Decodable, Hashable {
    let label: String
    let value: String
    let warn: Bool?
  }
  struct Tick: Decodable {
    let startedAt, endedAt, okAt, ms: Double?
    let ok: Bool?
    let error: String?
    let streak: Int
    let found, fresh: Int?
  }
  struct Next: Decodable { let at, sec: Double }
  struct Busy: Decodable {
    let kind: String
    let since: Double
    let phase: String?
    let phaseAt: Double?
  }
  struct Signals: Decodable { let count: Int; let lastAt: Double? }
  let pid: Int32
  let mode: String
  let startedAt, updatedAt: Double
  let cfg: Cfg
  let tick: Tick
  let failures: [Double]
  let next: Next?
  let busy: Busy?
  let signals: Signals
  /// What an installed pack reports about itself, shown as-is on the 작업 page (and its first line on the overview).
  let packStatus: [PackRow]?
  /// The pack's name for that page; "작업" when it gives none.
  let packTitle: String?
  /// The pack's page title, top-level or in cfg; nil when it gives none (or an empty one).
  var pageTitle: String? { [packTitle, cfg.packTitle].compactMap { $0 }.first { !$0.isEmpty } }
  /// The Swift bot only: a live post its post gate held back — since when (ms) and the gate's reason; absent once a post
  /// goes out again (mode stays "live"; the text went to state/shadow.log).
  struct Withheld: Decodable { let since: Double?; let reason: String? }
  let withheld: Withheld?
}

/// Defaults for when health.json is missing (a bot version without it, or not started yet): same as config.ts.
struct Cadence {
  var daySec = 180.0, nightSec = 900.0, dayStartHour = 8, dayEndHour = 23
  var repoRefreshIntervalSec = 900.0, answerTimeoutSec = 360.0, knowledgeIntervalSec = 1800.0
  var chatDecisionsIntervalMin: Double? = 30
  var reviewApprovalTtlHours = 24.0, reviewTimeoutMin = 25.0

  init() {}
  init(_ c: Health.Cfg) {
    daySec = c.poll.daySec
    nightSec = c.poll.nightSec
    dayStartHour = c.poll.dayStartHour
    dayEndHour = c.poll.dayEndHour
    repoRefreshIntervalSec = c.repoRefreshIntervalSec
    answerTimeoutSec = c.answerTimeoutSec
    knowledgeIntervalSec = c.knowledgeIntervalSec
    chatDecisionsIntervalMin = c.chatDecisionsIntervalMin
    reviewApprovalTtlHours = c.reviewApprovalTtlHours
    reviewTimeoutMin = c.reviewTimeoutMin
  }
}

// MARK: - reviews.json / approvals.json (review text is never decoded; an approval only by its display-ready fields)

/// Decodes any JSON value and keeps nothing: lets us count findings without reading them.
struct Skip: Decodable { init(from decoder: Decoder) throws {} }

struct ReviewJob: Decodable {
  struct Stats: Decodable { let minutes: Double? }
  struct Result: Decodable { let findings: [Skip]?; let stats: Stats? }
  let id: String
  let repo: String
  let number: Int
  let status: String
  let channel: String?
  let threadTs: String?
  let createdAt: Double
  let startedAt, finishedAt, approvalAt: Double?
  let approvalMsgTs: String?
  let githubUrl: String?
  let result: Result?
}
private struct ReviewsFile: Decodable { let jobs: [ReviewJob] }

/// A request waiting on (or past) the owner's ✅, as a pack records it. Only generic fields are read: the pack's one-line
/// `summary` and an `amount` to show (both display-ready), else the raw intent type.
struct Approval: Decodable {
  struct Intent: Decodable { let type: String }
  let id: String
  let channel: String?
  let threadTs: String?
  let approvalMsgTs: String?
  let createdAt: Double
  let status: String
  let intent: Intent?
  let summary: String?
  let amount: String?
  /// When an unanswered request lapses (ms); nil: no deadline given.
  let expiresAt: Double?

  /// The summary without Slack's `code` marks (it is also posted to Slack), else the raw type.
  var label: String { summary.map { $0.replacingOccurrences(of: "`", with: "") } ?? intent?.type ?? "요청" }
  /// The amount as the pack wrote it ("30 TOKEN"); a bare number gets the build's unit (TOKEN_SYMBOL), if any.
  var amountText: String? { amount.map { Double($0) != nil ? $0 + AppInfo.tokenSuffix : $0 } }
}
private struct ApprovalsFile: Decodable { let approvals: [Approval] }

struct SiteState: Decodable { let ok: Bool; let read: String?; let at: Double?; let why: String? }
private struct PollFile: Decodable { let lastDigestAt: Double? }
private struct ChatDecisionsFile: Decodable { let lastRunAt: Double? }

/// Everything except the activity log, re-read on each refresh. A file that fails to parse keeps its last good value
/// (site-state.json is written non-atomically; a read can land mid-write).
struct Files {
  static func loadHealth() -> Health? {
    (try? Data(contentsOf: stateFile("health.json"))).flatMap { try? JSONDecoder().decode(Health.self, from: $0) }
  }

  var health: Health?
  var reviews: [ReviewJob] = []
  var approvals: [Approval] = []
  var site: SiteState?
  var repoFetch: [String: Double] = [:]
  var lastDigestAt: Double?
  var chatDecisionsRunAt: Double?
  /// state/backends.json (`slackme-bot doctor`; the Swift bot only).
  var backends: BackendsFile?
  /// state/session-memory.json (작업 기록; the Swift bot only): counts, times and the warning, never a record's text.
  var sessionMemory: SessionMemoryState?
  /// state/hub.json (지식 폴더 pass; the Swift bot only): last run, counts, skips, warnings.
  var hub: HubState?
  /// state/docs/<id>/meta.json (문서 › 자료), newest first: titles and states, never a document's text.
  var docs: [DocEntry] = []

  mutating func reload() {
    func load<T: Decodable>(_ name: String, _ type: T.Type) -> T? {
      guard let d = try? Data(contentsOf: stateFile(name)) else { return nil }
      return try? JSONDecoder().decode(T.self, from: d)
    }
    if let h = load("health.json", Health.self) { health = h }
    if let r = load("reviews.json", ReviewsFile.self) { reviews = r.jobs }
    if let a = load("approvals.json", ApprovalsFile.self) { approvals = a.approvals }
    if let s = load("site-state.json", SiteState.self) { site = s }
    if let f = load("repo-fetch.json", [String: Double].self) { repoFetch = f }
    if let p = load("poll.json", PollFile.self) { lastDigestAt = p.lastDigestAt }
    if let c = load("chat-decisions.json", ChatDecisionsFile.self) { chatDecisionsRunAt = c.lastRunAt }
    if let d = try? Data(contentsOf: stateFile("backends.json")), let b = BackendsFile.parse(d) { backends = b }
    if let d = try? Data(contentsOf: stateFile("session-memory.json")), let m = SessionMemoryState.parse(d) { sessionMemory = m }
    if let d = try? Data(contentsOf: stateFile("hub.json")), let h = HubState.parse(d) { hub = h }
    docs = DocEntry.list(stateDir: stateDir.path)  // listed afresh: a deleted one must go
  }
}

// MARK: - The whole activity log, text-free (activity.1.jsonl + activity.jsonl)

struct Rec {
  let t: Date
  let kind: String
  let status: String?
  let channel: String?
  let ts: String?
  let reason: String?
  let route: String?
  let backfill: Bool
  let firstMs: Double?
  let doneMs: Double?
  let costUsd: Double?

  init?(_ j: [String: Any]) {
    guard let t = (j["t"] as? String).flatMap(Event.parseDate), let kind = j["kind"] as? String else { return nil }
    self.t = t
    self.kind = kind
    status = j["status"] as? String
    channel = nonEmpty(j["channel"])
    ts = nonEmpty(j["ts"])
    reason = j["reason"] as? String
    route = j["route"] as? String
    backfill = j["backfill"] as? Bool ?? false
    firstMs = (j["firstMs"] as? NSNumber)?.doubleValue
    doneMs = (j["doneMs"] as? NSNumber)?.doubleValue
    costUsd = (j["costUsd"] as? NSNumber)?.doubleValue
  }
}

/// Reads the log incrementally: new bytes only, unless the file was rotated (new inode) or shrank. The popover's
/// Store only keeps the newest ~1500 events; 7- and 30-day numbers need every line.
final class ActivityIndex {
  private(set) var recs: [Rec] = []
  private var inode: UInt64 = 0
  private var offset: UInt64 = 0
  private var carry = Data()

  func refresh() {
    let url = stateFile("activity.jsonl")
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    let ino = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
    if ino != inode || size < offset {
      recs = []
      carry = Data()
      offset = 0
      inode = ino
      if let old = try? Data(contentsOf: stateFile("activity.1.jsonl")) { recs = parse(old, final: true) }
    }
    guard size > offset, let fh = try? FileHandle(forReadingFrom: url) else { return }
    defer { try? fh.close() }
    try? fh.seek(toOffset: offset)
    guard let chunk = try? fh.readToEnd() else { return }
    offset += UInt64(chunk.count)
    carry.append(chunk)
    recs += parse(carry, final: false)
  }

  /// Parses complete lines; with final=false keeps a trailing partial line in `carry` for the next read.
  private func parse(_ data: Data, final: Bool) -> [Rec] {
    var out: [Rec] = []
    var start = data.startIndex
    var rest = Data()
    while start < data.endIndex {
      guard let nl = data[start...].firstIndex(of: 0x0A) else {
        if final { rest = Data() } else { rest = Data(data[start...]) }
        break
      }
      let line = data[start..<nl]
      if !line.isEmpty, let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let r = Rec(j) { out.append(r) }
      start = data.index(after: nl)
    }
    if !final { carry = rest }
    return out
  }
}
