import Foundation

// health.ts: state/health.json — what the poll loop is doing right now, for the SlackMe dashboard (the macOS app).
// Counts, times and an error CLASS only: never message text, never an error message (a failed search's message can
// carry raw Slack/model output). Atomic (tmp + rename), mode 600, in the state dir the answering model cannot read.
// Read by mac/viewer (Inputs.swift): every field it decodes as non-optional is always written. Thresholds the
// dashboard judges against come from `cfg` here, so the app never re-derives the loop's cadence.

/// One line of the dashboard's pack section (packs.ts StatusLine): label · value, warn = highlight.
public struct StatusLine: Sendable, Equatable {
  public var label: String
  public var value: String
  public var warn: Bool?

  public init(label: String, value: String, warn: Bool? = nil) {
    self.label = label
    self.value = value
    self.warn = warn
  }

  /// `{label, value, warn?}` as health.json carries it.
  public var json: JSONValue {
    var o: JSObject = ["label": .string(label), "value": .string(value)]
    if let warn { o["warn"] = .bool(warn) }
    return .object(o)
  }
}

/// The error class a failed tick stores (health.ts ErrorClass).
public enum ErrorClass: String, Sendable, CaseIterable {
  case parse, timeout, mcp, other
}

private let timeoutText = JSRegex("timed out|ETIMEDOUT|SIGTERM", "i")
private let mcpText = JSRegex("^MCP 호출 실패")
private let issueArray = JSRegex(#"^\s*\["#)
private let jsonText = JSRegex("JSON")

/// Error class only (health.ts classifyError). ZodError messages start with "[" (an issue array); JSON.parse errors
/// can quote input text.
public func classifyError(_ e: any Error) -> ErrorClass { classifyError(message: jsMessage(e), name: jsName(e), isError: true) }

/// classifyError on what TS sees: `e.message` for an Error (`isError`), else `String(e)`; `name` counts only for an
/// Error.
public func classifyError(message msg: String, name: String?, isError: Bool) -> ErrorClass {
  if timeoutText.test(msg) { return .timeout }
  if mcpText.test(msg) { return .mcp }
  if issueArray.test(msg) || jsonText.test(msg) || (isError && name.map { jsStrictEquals($0, "ZodError") } == true) { return .parse }
  return .other
}

/// What the loop is busy with (health.ts BusyKind).
public enum BusyKind: String, Sendable, CaseIterable { case tick, answer }

/// Steps inside one tick; each has its own worst-case duration, so the dashboard judges "stuck" per phase.
public enum TickPhase: String, Sendable, CaseIterable { case search, answers, approvals, digest, distill }

/// The poll cadence (health.ts pollCadence) — single source, so the loop's interval and the dashboard never disagree.
public struct PollCadence: Sendable, Equatable {
  public var daySec: Int
  public var nightSec: Int
  public var dayMaxSec: Int
  public var dayStartHour: Int
  public var dayEndHour: Int

  /// `cfg.poll`, each field defaulted as poll.ts does (180 / 900 / 300, day 8–23).
  public init(poll p: Config.Poll?) {
    daySec = p?.daySec ?? 180
    nightSec = p?.nightSec ?? 900
    dayMaxSec = p?.dayMaxSec ?? 300
    dayStartHour = p?.dayStartHour ?? 8
    dayEndHour = p?.dayEndHour ?? 23
  }

  public init(_ cfg: Config) { self.init(poll: cfg.poll) }

  public var json: JSONValue {
    [
      "daySec": .number(Double(daySec)), "nightSec": .number(Double(nightSec)), "dayMaxSec": .number(Double(dayMaxSec)),
      "dayStartHour": .number(Double(dayStartHour)), "dayEndHour": .number(Double(dayEndHour)),
    ]
  }
}

/// health.json `cfg` (health.ts healthCfg): the thresholds the dashboard judges against, then the pack's own fields
/// (packs.ts packHealth().cfg, merged as a spread: a key it repeats keeps its place and takes the pack's value).
public func healthCfg(_ cfg: Config, packCfg: JSObject = JSObject()) -> JSObject {
  var o = JSObject()
  o["poll"] = PollCadence(cfg).json
  o["repoRefreshIntervalSec"] = .number(Double(cfg.repoRefreshIntervalSec))
  o["repoMaxAgeSec"] = .number(Double(cfg.repoMaxAgeSec))
  o["answerTimeoutSec"] = .number(Double(cfg.answer.timeoutSec))
  o["knowledgeIntervalSec"] = .number(Double(cfg.knowledge.intervalSec))
  // null = not configured (no work folders: neither the projects' nor knowledge.chatDecisions.projects).
  let cd = cfg.knowledge.chatDecisions ?? .defaults
  o["chatDecisionsIntervalMin"] = cfg.workRoots.isEmpty ? .null : .number(Double(cd.intervalMin))
  o["reviewApprovalTtlHours"] = .number(cfg.review.approvalTtlHours)
  o["reviewAutoApprove"] = .bool(cfg.review.autoApprove)
  o["reviewTimeoutMin"] = .number(Double(cfg.review.timeoutMin))
  for (k, v) in packCfg { o[k] = v }
  return o
}

/// health.json (health.ts Health), plus two Swift-only parts: the bot's own dashboard rows (written under the pack's
/// rows in `packStatus`, which the app already renders) and `withheld` (a live post the post gate held back).
///
/// The file lists keys as `JSON.stringify` lists health.ts's object: the constructor's keys first, then each other key
/// where it was first set. A JS object keeps a key's place once assigned, even while its value is undefined (left out
/// of the JSON), so the optional fields note their first assignment (`later`) and the file matches TS's for the same
/// calls.
public struct Health: Sendable, Equatable {
  public enum Mode: String, Sendable { case live, shadow }

  /// health.ts `tick`: `{streak: 0}` at start; the other keys in the order the writer first sets them.
  public struct Tick: Sendable, Equatable {
    public var startedAt: Int? { didSet { assigned("startedAt") } }
    public var endedAt: Int? { didSet { assigned("endedAt") } }
    public var okAt: Int? { didSet { assigned("okAt") } }
    public var ok: Bool? { didSet { assigned("ok") } }
    public var error: ErrorClass? { didSet { assigned("error") } }
    public var streak: Int
    public var found: Int? { didSet { assigned("found") } }
    public var fresh: Int? { didSet { assigned("fresh") } }
    public var ms: Int? { didSet { assigned("ms") } }
    /// Keys after `streak`, in the order they were first set.
    var later: [String] = []

    public init(streak: Int = 0) { self.streak = streak }

    private mutating func assigned(_ key: String) { if !later.contains(key) { later.append(key) } }

    private func value(_ key: String) -> JSONValue? {
      switch key {
      case "startedAt": return startedAt.map { .number(Double($0)) }
      case "endedAt": return endedAt.map { .number(Double($0)) }
      case "okAt": return okAt.map { .number(Double($0)) }
      case "ok": return ok.map { .bool($0) }
      case "error": return error.map { .string($0.rawValue) }
      case "found": return found.map { .number(Double($0)) }
      case "fresh": return fresh.map { .number(Double($0)) }
      case "ms": return ms.map { .number(Double($0)) }
      default: return nil
      }
    }

    public var json: JSONValue {
      var o: JSObject = ["streak": .number(Double(streak))]
      for key in later + ["startedAt", "endedAt", "okAt", "ok", "error", "found", "fresh", "ms"] where o[key] == nil {
        if let v = value(key) { o[key] = v }
      }
      return .object(o)
    }
  }

  /// When the loop searches next and the cadence it chose.
  public struct Next: Sendable, Equatable {
    public var at: Int
    public var sec: Int
  }

  /// `{kind, since, phase, phaseAt}` from tickStart, `{kind, since, channel?}` from busyWith; phase() keeps the keys
  /// in place and adds its own after them.
  public struct Busy: Sendable, Equatable {
    public var kind: BusyKind
    public var since: Int
    public var phase: TickPhase?
    public var phaseAt: Int?
    public var channel: String?

    public var json: JSONValue {
      var w = RecordWriter()
      w.put("kind", kind.rawValue)
      w.put("since", since)
      w.put("channel", channel)
      w.put("phase", phase?.rawValue)
      w.put("phaseAt", phaseAt)
      return w.json
    }
  }

  /// Live posts are being held back by the post gate: since the first one (ms), with the latest reason.
  public struct Withheld: Sendable, Equatable {
    public var since: Int
    public var reason: String
  }

  public let v = 1
  public var pid: Int32
  public var mode: Mode
  public var startedAt: Int
  public var updatedAt: Int
  public var cfg: JSObject
  public var tick: Tick
  /// ms of recent failed ticks, oldest first, at most 1000 (31 days survive a restart).
  public var failures: [Int]
  public var next: Next? { didSet { assigned("next") } }
  public var busy: Busy? { didSet { assigned("busy") } }
  /// Watcher signals in this process, and the last one's time (kept across restarts).
  public var signalCount: Int
  public var signalLastAt: Int?
  /// The dashboard section a pack fills: its title and its lines, every tick.
  public var packTitle: String? { didSet { assigned("packTitle") } }
  public var packStatus: [StatusLine]
  /// The bot's own rows (the boot hook check, executes whose outcome is unknown), after the pack's in `packStatus`.
  public var botStatus: [StatusLine]
  public var withheld: Withheld? { didSet { assigned("withheld") } }
  /// Keys after `packStatus`, in the order they were first set.
  var later: [String] = []

  private mutating func assigned(_ key: String) { if !later.contains(key) { later.append(key) } }

  private func value(_ key: String) -> JSONValue? {
    switch key {
    case "next": return next.map { ["at": .number(Double($0.at)), "sec": .number(Double($0.sec))] }
    case "busy": return busy?.json
    case "packTitle": return packTitle.map { .string($0) }
    case "withheld": return withheld.map { ["since": .number(Double($0.since)), "reason": .string($0.reason)] }
    default: return nil
    }
  }

  /// What health.json holds (`JSON.stringify(h)`).
  public var json: JSONValue {
    var o = JSObject()
    o["v"] = .number(Double(v))
    o["pid"] = .number(Double(pid))
    o["mode"] = .string(mode.rawValue)
    o["startedAt"] = .number(Double(startedAt))
    o["updatedAt"] = .number(Double(updatedAt))
    o["cfg"] = .object(cfg)
    o["tick"] = tick.json
    o["failures"] = .array(failures.map { .number(Double($0)) })
    var signals: JSObject = ["count": .number(Double(signalCount))]
    if let signalLastAt { signals["lastAt"] = .number(Double(signalLastAt)) }
    o["signals"] = .object(signals)
    o["packStatus"] = .array((packStatus + botStatus).map(\.json))
    for key in later + ["packTitle", "busy", "next", "withheld"] where o[key] == nil {
      if let v = value(key) { o[key] = v }
    }
    return .object(o)
  }
}

/// Writes state/health.json (health.ts HealthWriter). Every change that matters flushes at once; setPack and tickEnd
/// do not (the loop calls next() right after, which writes both). Writes are best effort: the dashboard file must
/// never break the bot.
@BotActor
public final class HealthWriter {
  /// How a tick ended: counts, or the failure's class (never its message).
  public enum TickOutcome: Sendable {
    case ok(found: Int, fresh: Int)
    case failed(ErrorClass)
  }

  /// Failed-tick history survives restarts (the bot can be restarted many times a day) and covers the dashboard's
  /// 30-day window.
  static let maxFailures = 1000
  static let keepMs = 31 * 86_400_000

  public let file: String
  private let dir: String
  private let clock: any Clock
  private var h: Health
  /// What `busy` is built from: the tick's own entry (tickStart → phase → tickEnd), and the work running inside or beside
  /// it (busyWith; an answer to a notification runs while a tick searches). The newest work shows, else the tick: a
  /// tick never hides an answer, and an answer that ends never clears a tick still running (the app restarts the bot
  /// only when `busy` is empty).
  private var tickBusy: Health.Busy?
  private var work: [(id: Int, busy: Health.Busy)] = []
  private var nextWorkId = 0

  /// Starts a fresh record for this process, keeping from the previous file only the failure history (31 days, at most
  /// 1000) and the last watcher signal's time; a missing or damaged file starts empty. Written at once.
  public init(pid: Int32, mode: Health.Mode, cfg: JSObject, stateDir: String, clock: any Clock = SystemClock()) {
    dir = stateDir
    file = JSPath.join(stateDir, "health.json")
    self.clock = clock
    let t = clock.nowMs()
    var prev = JSObject()
    if let text = try? FS.readText(file), case let .object(o)? = try? JSONParser.parse(text) { prev = o }
    // (Array.isArray(prev.failures) ? prev.failures : []).filter((x) => typeof x === "number" && x >= t - KEEP_MS)
    let failures = (prev["failures"]?.arrayValue ?? []).compactMap { x -> Int? in
      guard case let .number(n) = x, n >= Double(t - Self.keepMs) else { return nil }
      return Self.int(n)
    }
    // typeof prev.signals?.lastAt === "number", kept when truthy
    var lastSignal: Int?
    if case let .number(n)? = prev["signals"]?["lastAt"], n != 0 { lastSignal = Self.int(n) }
    h = Health(
      pid: pid, mode: mode, startedAt: t, updatedAt: t, cfg: cfg, tick: Health.Tick(), failures: Array(failures.suffix(Self.maxFailures)),
      next: nil, busy: nil, signalCount: 0, signalLastAt: lastSignal, packTitle: nil, packStatus: [], botStatus: [], withheld: nil)
    flush()
  }

  /// A pack's dashboard section (packs.ts packHealth). Not flushed on its own: the loop calls next() right after.
  public func setPack(title: String?, status: [StatusLine]) {
    h.packTitle = title
    h.packStatus = status
  }

  /// The bot's own rows (Swift): the boot hook check first, then executes whose outcome is unknown. Flushed.
  public func setBotStatus(_ lines: [StatusLine]) {
    h.botStatus = lines
    flush()
  }

  public func tickStart() {
    let t = clock.nowMs()
    h.tick.startedAt = t
    tickBusy = Health.Busy(kind: .tick, since: t, phase: .search, phaseAt: t)
    showBusy()
    flush()
  }

  /// Heartbeat at each step of a tick (one line per call site in tick()); outside a tick nothing happens.
  public func phase(_ p: TickPhase) {
    guard var b = tickBusy else { return }
    b.phase = p
    b.phaseAt = clock.nowMs()
    tickBusy = b
    showBusy()
    flush()
  }

  private func showBusy() { h.busy = work.last?.busy ?? tickBusy }

  /// Not flushed on its own: the loop calls next() right after, which writes both.
  public func tickEnd(_ r: TickOutcome) {
    let t = clock.nowMs()
    h.tick.endedAt = t
    // k.ms = k.startedAt ? t - k.startedAt : undefined
    h.tick.ms = h.tick.startedAt.flatMap { $0 != 0 ? t - $0 : nil }
    switch r {
    case let .ok(found, fresh):
      h.tick.ok = true
      h.tick.okAt = t
      h.tick.streak = 0
      h.tick.error = nil
      h.tick.found = found
      h.tick.fresh = fresh
    case let .failed(error):
      h.tick.ok = false
      h.tick.streak += 1
      h.tick.error = error
      h.failures = Array((h.failures + [t]).suffix(Self.maxFailures))
    }
    tickBusy = nil
    showBusy()
  }

  /// A failed tick: its class only (classifyError); the message can carry Slack/model output.
  public func tickEnd(error: any Error) { tickEnd(.failed(classifyError(error))) }

  public func next(atMs: Int, sec: Int) {
    h.next = Health.Next(at: atMs, sec: sec)
    flush()
  }

  /// Marks the loop busy with `kind` while fn runs (inside a tick, beside one, or alone); afterwards, after a throw
  /// too, `busy` shows whatever still runs.
  public func busyWith<T>(_ kind: BusyKind, channel: String?, _ fn: () async throws -> T) async rethrows -> T {
    let id = nextWorkId
    nextWorkId += 1
    work.append((id, Health.Busy(kind: kind, since: clock.nowMs(), channel: channel.flatMap { $0.isEmpty ? nil : $0 })))
    showBusy()
    flush()
    defer {
      work.removeAll { $0.id == id }
      showBusy()
      flush()
    }
    return try await fn()
  }

  /// The watcher poked the loop.
  public func signal() {
    h.signalCount += 1
    h.signalLastAt = clock.nowMs()
    flush()
  }

  /// A live post the post gate held back (Swift): since the first one, with the latest reason, until a post goes out.
  public func postWithheld(reason: String) {
    h.withheld = Health.Withheld(since: h.withheld?.since ?? clock.nowMs(), reason: reason)
    flush()
  }

  /// A post went out: the withheld note goes.
  public func postSent() {
    guard h.withheld != nil else { return }
    h.withheld = nil
    flush()
  }

  /// A copy of what health.json says.
  public func snapshot() -> Health { h }

  private func flush() {
    h.updatedAt = clock.nowMs()
    do {
      try FS.mkdirp(dir, mode: 0o700)
      try StateFile.writeAtomic(file, JSONWriter.stringify(h.json))
    } catch {
      // best effort: the dashboard file must never break the bot
    }
  }

  /// A stored ms value as Int (nil for what Int cannot hold).
  private static func int(_ d: Double) -> Int? { d.isFinite && abs(d) < 9.2e18 ? Int(d) : nil }
}
