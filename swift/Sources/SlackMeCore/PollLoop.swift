// poll.ts: the main loop. Polls the allowlisted channels (and 1:1 DMs) through a SlackReader, answers through Core,
// posts through a SlackPoster — sealing each text in the outbox right before it leaves (SEAMS L4). Every model run is
// its own short child process (the engines). Shadow: the whole pipeline runs on real traffic, but posts go to
// state/shadow.log and pack actions are dry runs.
//
// Everything here runs on @BotActor and only suspends where TS awaits, so the TS assumptions hold: handling is strictly
// sequential, no poll.json or approvals snapshot is carried across an await.
import Darwin
import Foundation
import SlackMeKit
import SlackMeSlack

/// What the bot runs with, every piece behind a protocol. The composition root (BotAssembly) builds the concrete
/// objects (A: Claude role engines; B: connector or Web API reader/poster, GuardSelfCheck; D: KnowledgeService; E:
/// ReviewService; the pack: LocalPack).
@BotActor
public struct BotParts {
  public var reader: any SlackReader
  public var poster: any SlackPoster
  /// Scope gate + router (QuickRequest).
  public var quick: any QuickEngine
  public var answer: any AnswerEngine
  public var pack: any Pack
  public var guardCheck: any GuardSelfCheck
  public var knowledge: any KnowledgeService
  public var review: any ReviewService
  /// nil: a RepoSyncer whose git/gh children get the connector env (ChildEnvs.connector + the pack's stripEnv).
  public var repos: (any RepoSyncing)?
  public var clock: any Clock
  /// Review S3: the hook gate's verify, run once in the background at boot (the composition root's, sharing the gate the
  /// review runs use). nil: no boot check.
  public var hookGateCheck: (@Sendable () async -> GateCheck)?
  /// Swift: true when the bot's own Claude is definitely missing (no token, and `claude auth status` in the sandbox env
  /// says loggedIn false). nil: never checked (a token is there).
  public var claudeLoginMissing: (@Sendable () async -> Bool)?

  public init(
    reader: any SlackReader, poster: any SlackPoster, quick: any QuickEngine, answer: any AnswerEngine, pack: any Pack,
    guardCheck: any GuardSelfCheck, knowledge: any KnowledgeService, review: any ReviewService, repos: (any RepoSyncing)? = nil,
    clock: any Clock = SystemClock(), hookGateCheck: (@Sendable () async -> GateCheck)? = nil,
    claudeLoginMissing: (@Sendable () async -> Bool)? = nil
  ) {
    self.reader = reader
    self.poster = poster
    self.quick = quick
    self.answer = answer
    self.pack = pack
    self.guardCheck = guardCheck
    self.knowledge = knowledge
    self.review = review
    self.repos = repos
    self.clock = clock
    self.hookGateCheck = hookGateCheck
    self.claudeLoginMissing = claudeLoginMissing
  }
}

/// Builds the parts once the config is loaded (after the takeover, as poll.ts does everything after takeOver()).
public typealias BotPartsFactory = @BotActor @Sendable (_ cfg: Config, _ paths: Paths, _ env: BotEnv) async throws -> BotParts

@BotActor
public final class PollLoop {
  public let cfg: Config
  public let paths: Paths
  public let env: BotEnv
  public let parts: BotParts
  /// Decided once at boot (TS parity): postMode shadow, a guard self-check problem, the pack's configError or an
  /// unusable pack. Nothing leaves the machine.
  public let shadow: Bool
  public let core: Core
  public let health: HealthWriter
  public let repos: any RepoSyncing

  let posted: PostedLog
  let outbox: Outbox
  let activity: ActivityLog
  /// state/poll.json: cursor, digestBuffer, lastDigestAt, idleStreak, activeThreads, ownerThreads, threadChecked.
  let st: JsonStore
  let clock: any Clock
  let log: CoreLog
  private let guardFailed: Bool
  private let packProblem: Bool

  // in-memory state (poll.ts module variables)
  var repliesByThread: [JSKey: [Int]] = [:]
  /// `channel:ts` of every message answerOnce() took, from a tick or a notification (whichever came first).
  private(set) var exactHandled = OrderedKeys(cap: 500)
  /// Notified messages waiting for drain(); the one being read and answered stays first until it is done.
  private(set) var exactQueue: [SignalRef] = []
  /// drain() while it runs: notified messages are answered by their own task, beside a tick's search.
  private var drainTask: Task<Void, Never>?
  /// Who may answer now: answer.maxConcurrent answers at once, one per conversation, from the tick's new messages and
  /// notified ones alike; the tick's approvals and digest take an exclusive turn.
  let gate: AnswerGate
  /// Every answer started and not over yet, running or waiting for its turn, by message (`channel:ts`).
  private var answerTasks: [String: Task<Void, Never>] = [:]
  /// Where an answer's time went before its outcome line, by message (`channel:ts`), in ms: the direct reads of the
  /// message and its conversation, and the wait for its turn.
  struct AnswerSpans {
    var read = 0
    var wait = 0
  }
  private var spans: [String: AnswerSpans] = [:]
  /// When an answer last posted in each conversation (PollLoop.conversation): a thread read before then is stale.
  private var lastPostAt: [String: Int] = [:]
  /// Answers waiting for their turn now (tests).
  var answersWaiting: Int { gate.waiting }
  /// Answers running now (tests).
  var answersRunning: Int { gate.answersRunning }
  /// A search asked for while a tick ran (a notified message could not be read): it runs right after that tick.
  private(set) var tickWanted = false
  private(set) var lastSignalWake = 0
  private(set) var recheckAt = 0
  private(set) var nextTickAt = 0
  private var waiter: CheckedContinuation<Void, Never>?
  private var waitTimer: Task<Void, Never>?
  private var refreshTask: Task<Void, Never>?
  private(set) var signalServer: SignalServer?
  private(set) var stopped = false
  /// Review S3: the boot hook check (background) and its dashboard row once it is known.
  private(set) var bootHookCheck: Task<Void, Never>?
  private(set) var hookCheckLine: StatusLine?
  /// The "Claude 연결이 필요해요" row while the bot has no Claude at all.
  private(set) var claudeLoginLine: StatusLine?

  static let dmKey = "@dm"
  static let threadTtlMs = 24 * 3_600_000
  static let ownerThreadTtlMs = 3 * 24 * 3_600_000
  static let checkedTtlMs = 12 * 3_600_000
  static let minSignalGapMs = 20_000
  static let recheckMs = 45_000
  /// Passive triggers the per-thread reply cap applies to (poll.ts PASSIVE; mentions and DMs are never capped).
  static let capped: Set<TriggerReason> = [.question, .followup, .thread]

  // MARK: boot

  /// poll.ts from `takeOver()` on, written as one function: take over, load the config, build the parts, boot, run.
  /// Returns the exit code (the loop itself only ends through SIGTERM/SIGINT, which exit 0).
  public static func main(paths: Paths, env: BotEnv, makeParts: BotPartsFactory, log: CoreLog = .standard) async -> Int32 {
    do {
      let took = try await TakeOver.run(pidFile: TakeOver.pidFile(stateDir: paths.stateDir), dataRoot: paths.dataRoot, log: log)
      if took.refuseToStart { return 1 }  // TakeOver logged why; the other bot keeps running
    } catch {
      log.write("boot", "poll.pid를 쓰지 못함:", jsMessage(error))
      return 1
    }
    do {
      let cfg = try ConfigLoader.load(file: paths.configFile)
      let parts = try await makeParts(cfg, paths, env)
      let loop = try await PollLoop.boot(cfg: cfg, paths: paths, env: env, parts: parts, log: log)
      ShutdownSignals.install(loop)
      try await loop.start()
      await loop.run()
      return 0
    } catch {
      // TS: an uncaught error at start ends the process (launchd restarts it).
      log.write("boot", "시작 실패:", jsMessage(error))
      TakeOver.release(pidFile: TakeOver.pidFile(stateDir: paths.stateDir))
      return 1
    }
  }

  /// Everything poll.ts decides before the loop: shadow, the core, health, the review worker. Starts nothing that
  /// talks to Slack (see start()).
  public static func boot(cfg: Config, paths: Paths, env: BotEnv, parts: BotParts, log: CoreLog = .standard) async throws -> PollLoop {
    let approverUserId = try env.require("APPROVER_USER_ID")
    // Shadow — decided before anything can act. Conservative: any doubt keeps the bot in shadow.
    let guardProblems = await parts.guardCheck.problems()
    for g in guardProblems { log.write("boot", "가드 점검 실패: \(g)") }
    var packProblems: [String] = []
    if let e = parts.pack.info.configError { packProblems.append("팩 설정 오류: \(e)") }
    if let u = parts.pack.unavailable { packProblems.append("팩을 쓸 수 없음: \(u)") }
    for p in packProblems { log.write("boot", p) }
    let shadow = postMode(cfg, env: env) == .shadow || !guardProblems.isEmpty || !packProblems.isEmpty
    let prompts = try CorePrompts(persona: PersonaContext(cfg: cfg, env: env, pack: parts.pack.info))
    let packHealth = try? await parts.pack.health()
    return PollLoop(
      cfg: cfg, paths: paths, env: env, parts: parts, approverUserId: approverUserId, shadow: shadow, prompts: prompts,
      packHealth: packHealth, guardFailed: !guardProblems.isEmpty, packProblem: !packProblems.isEmpty, log: log)
  }

  init(
    cfg: Config, paths: Paths, env: BotEnv, parts: BotParts, approverUserId: String, shadow: Bool, prompts: CorePrompts,
    packHealth: PackHealth?, guardFailed: Bool, packProblem: Bool, log: CoreLog
  ) {
    self.cfg = cfg
    gate = AnswerGate(limit: cfg.answer.maxConcurrent)
    self.paths = paths
    self.env = env
    self.parts = parts
    self.shadow = shadow
    self.guardFailed = guardFailed
    self.packProblem = packProblem
    self.log = log
    clock = parts.clock
    repos = parts.repos ?? RepoSyncer(paths: paths, childEnv: ChildEnvs.connector(env: env, stripEnv: parts.pack.info.stripEnv), clock: parts.clock, log: log)
    core = Core(
      cfg: cfg, paths: paths, env: env, approverUserId: approverUserId, approverName: Core.approverName(env: env), format: .markdown,
      dryRun: shadow || env["DRY_RUN"] == "1", prompts: prompts, quick: parts.quick, answer: parts.answer, pack: parts.pack,
      knowledge: parts.knowledge, repos: repos, clock: parts.clock, log: log, shadow: shadow)
    posted = PostedLog(stateDir: paths.stateDir, clock: parts.clock)
    outbox = Outbox(stateDir: paths.stateDir, clock: parts.clock)
    activity = ActivityLog(stateDir: paths.stateDir, clock: parts.clock)
    let clock = parts.clock
    st = JsonStore("poll.json", dir: paths.stateDir) {
      ["cursor": [:], "digestBuffer": [:], "lastDigestAt": .number(Double(clock.nowMs())), "idleStreak": 0]
    }
    // Created after the takeover, so a duplicate launch never stamps its pid here.
    health = HealthWriter(
      pid: getpid(), mode: shadow ? .shadow : .live, cfg: healthCfg(cfg, packCfg: packHealth?.cfg ?? JSObject()), stateDir: paths.stateDir,
      clock: parts.clock)
    if let packHealth { health.setPack(title: packHealth.title, status: packHealth.status) }

    // PR reviews run in the background (minutes each), one at a time; results come back to the thread.
    parts.review.start(
      ReviewHost(
        cfg: cfg, ownerId: approverUserId, shadow: shadow,
        post: { [weak self] channel, threadTs, text in
          guard let self else { throw BotError("봇이 멈췄어요") }
          return try await self.reviewPost(channel, threadTs, text)
        },
        reactions: { [reader = parts.reader] channel, ts in try await reader.reactions(channel: channel, ts: ts) }))
    core.onReviewRequest = { [weak self] req in self?.onReviewRequest(req) ?? .declined("PR 리뷰는 지금 이 경로로는 못 해요.") }
  }

  /// poll.ts after the constructor work: the repos (forced) and the history export, the periodic refresh, the signal
  /// server, the boot line and activity — then (Swift) approvals cut off mid-run are reported.
  public func start() async throws {
    // No Claude at all: said plainly (log + dashboard row) instead of every model run failing on its own; the hook
    // canary would only fail misleadingly, so it waits until the login is there.
    if await checkClaudeLogin() { startHookCheck() }
    do {
      let heads = try await repos.sync(cfg.repos, maxAgeSec: cfg.repoMaxAgeSec, force: true)
      log.write("repos", heads.map { "\($0.name)@\($0.sha)" }.joined(separator: " "))
    } catch {
      log.write("repos", "초기 동기화 실패:", jsMessage(error))
    }
    await exportHistory()
    // The knowledge folder's answer copy (knowledge/hub/) is settled before the first answer (second review N1): a new
    // process — the folder may have been turned off, the config or PRIVATE_TERMS changed — runs the pass at once.
    await parts.knowledge.maybeBuildHub(secrets: Egress.knownSecrets(env: env, secretFileEnvs: parts.pack.info.secretFileEnvs))
    startRefresh()
    signalServer = try await SignalServer.start(stateDir: paths.stateDir, log: log) { [weak self] ref in
      Task { @BotActor in self?.onSignal(ref) }
    }
    let mode = shadow
      ? " · SHADOW 모드(게시 안 함)\(guardFailed ? " — 가드 점검 실패" : "")\(packProblem ? " — 팩 문제" : "")"
      : " · LIVE"
    log.write("boot", "SlackMe 봇 시작 — 채널 \(cfg.trigger.channels.joined(separator: ","))\(mode)")
    let name = env["APPROVER_NAME"] ?? ""
    activity.record(
      ActivityEvent(kind: .boot, status: shadow ? "shadow" : "live", requester: name.isEmpty ? nil : name, user: core.approverUserId.isEmpty ? nil : core.approverUserId))
    await reportInterrupted()
  }

  private func exportHistory() async {
    do { try await parts.knowledge.exportHistory() } catch {
      // TS: history.ts catches per repo; a throw here would end the TS process. Swift logs it and goes on.
      log.write("history", "내보내기 실패:", jsSlice(jsMessage(error), 0, 200))
    }
  }

  /// setInterval(sync repos (max age 0) → history, repoRefreshIntervalSec): fixed cadence, never awaited.
  private func startRefresh() {
    let every = max(1, cfg.repoRefreshIntervalSec)
    refreshTask = Task { @BotActor [weak self] in
      while true {
        try? await Task.sleep(for: .seconds(every))
        guard let self, !self.stopped, !Task.isCancelled else { return }
        Task { @BotActor in
          do {
            _ = try await self.repos.sync(self.cfg.repos, maxAgeSec: 0, force: false)
            await self.exportHistory()
          } catch {
            self.log.write("repos", jsMessage(error))
          }
        }
      }
    }
  }

  /// Swift only (plan §6): approvals still `executing` at boot are finished as failed (never re-run) and reported in
  /// their thread through post() (shadow applies).
  public func reportInterrupted() async {
    let found: [(approval: Approval, post: OutPost)]
    do { found = try core.finishInterrupted() } catch {
      log.write("approve", "실행 중이던 기록을 정리하지 못함:", jsMessage(error))
      return
    }
    for (a, p) in found {
      do { try await post(a.channel, a.threadTs, p.text) } catch { log.write("approve", "#\(a.id) 끊김 보고 실패:", jsMessage(error)) }
    }
  }

  // MARK: the loop

  /// for (;;): a tick when due, then wait for the next one or a wake. Notified messages do not wait for a tick: drain()
  /// answers them in its own task, while a search runs.
  public func run() async {
    while !stopped {
      if clock.nowMs() >= nextTickAt { await runTick() }
      if stopped { break }
      await sleepUntil(nextTickAt)
    }
  }

  /// One search tick and its bookkeeping: health, then when the next one runs.
  func runTick() async {
    let started = clock.nowMs()
    tickWanted = false  // this tick serves a search asked for before it started
    health.tickStart()
    do {
      let r = try await tick()
      health.tickEnd(.ok(found: r.found, fresh: r.fresh))
    } catch {
      log.write("tick", "실패:", jsMessage(error))
      health.tickEnd(error: error)  // the class only: the message can carry Slack/model output
    }
    await refreshPackHealth()
    let sec = intervalSec(idleStreak: idleStreak())
    schedule(started: started, sec: sec)
    if tickWanted { nextTickAt = clock.nowMs() }  // asked for while this tick ran: search again now
    health.next(atMs: nextTickAt, sec: sec)
  }

  /// Search now: wakes the loop if it waits; a tick running now is followed by another at once.
  func requestTick() {
    tickWanted = true
    nextTickAt = 0
    wake()
  }

  /// The next tick: `max(10 s, interval − tick time)`, sooner for a pending recheck.
  func schedule(started: Int, sec: Int) {
    var wait = max(10_000, sec * 1000 - (clock.nowMs() - started))
    let now = clock.nowMs()
    if recheckAt > now { wait = min(wait, recheckAt - now) } else { recheckAt = 0 }
    nextTickAt = clock.nowMs() + wait
  }

  private func sleepUntil(_ deadline: Int) async {
    let delay = max(0, deadline - clock.nowMs())
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      waiter = cont
      waitTimer = Task { @BotActor [weak self] in
        try? await Task.sleep(for: .milliseconds(delay))
        self?.wake()
      }
    }
  }

  /// `wake?.()`: ends the wait early (a signal arrived, or stop()).
  func wake() {
    waitTimer?.cancel()
    waitTimer = nil
    if let w = waiter {
      waiter = nil
      w.resume()
    }
  }

  /// Ends run() after the current step (tests; shutdown exits instead).
  public func stop() {
    stopped = true
    refreshTask?.cancel()
    wake()
  }

  /// poll.ts shutdown(): the signal server, review children and every child process, the pid file. The caller exits 0.
  public func shutdown() {
    stop()
    signalServer?.stop()
    parts.review.killChildren()
    ChildRegistry.shared.terminateAll()
    TakeOver.release(pidFile: TakeOver.pidFile(stateDir: paths.stateDir))
  }

  // MARK: cadence

  func idleStreak() -> Double {
    let n = jsToNumber(st.read()["idleStreak"])
    return n.isFinite ? n : 0  // TS would schedule NaN and never tick again; poll.json always has it
  }

  /// Adaptive cadence: any new message resets to the fast interval; quiet ticks back off geometrically toward the
  /// day ceiling; nights use nightSec. Fast while an approval (or, by day, a PR review) waits on the owner's ✅.
  public func intervalSec(idleStreak: Double, timeZone: TimeZone = .current) -> Int {
    let c = PollCadence(cfg)
    let h = jsLocalParts(clock.nowMs(), timeZone: timeZone).hours
    let day = h >= c.dayStartHour && h < c.dayEndHour
    if !core.approvals.pending().isEmpty { return c.daySec }
    if day && parts.review.awaitingCount() > 0 { return c.daySec }
    if !day { return c.nightSec }
    let backoff = Double(c.daySec) * pow(2, idleStreak)
    return Int(min(backoff.isNaN ? Double(c.dayMaxSec) : backoff, Double(c.dayMaxSec)))
  }

  private func refreshPackHealth() async {
    // On failure the dashboard keeps the last good part (packs.ts packHealth never throws).
    if let h = try? await parts.pack.health() { health.setPack(title: h.title, status: h.status) }
    if claudeLoginLine != nil, await checkClaudeLogin() { startHookCheck() }
    health.setBotStatus(botLines())
  }

  /// The bot's own dashboard rows: a missing Claude login, the boot hook check, then the executes whose outcome is
  /// unknown.
  func botLines() -> [StatusLine] {
    (claudeLoginLine.map { [$0] } ?? []) + (hookCheckLine.map { [$0] } ?? []) + unknownExecuteLines()
  }

  /// What the log and the dashboard say while the bot has neither a Claude token nor its own login.
  public static let claudeLoginNeeded = "Claude 연결이 필요해요 (설정 › Claude 연결)"

  /// true: the bot's Claude is there (or not known to be missing). Otherwise the row is shown (and logged once);
  /// checked again every tick until it is fixed.
  func checkClaudeLogin() async -> Bool {
    guard let check = parts.claudeLoginMissing else { return true }
    if await check() {
      if claudeLoginLine == nil {
        log.write("boot", Self.claudeLoginNeeded)
        claudeLoginLine = StatusLine(label: "Claude 연결", value: Self.claudeLoginNeeded, warn: true)
        health.setBotStatus(botLines())
      }
      return false
    }
    if claudeLoginLine != nil {
      claudeLoginLine = nil
      log.write("boot", "Claude 연결됨")
      health.setBotStatus(botLines())
    }
    return true
  }

  /// Review S3: the hook gate verified once at boot, live or shadow, in the background: it never delays the first tick
  /// and never changes shadow (that was decided at boot). Otherwise nothing would run the hook canary before the first
  /// review — never during a side-by-side run, where review is off. Logged, and a row on the dashboard.
  func startHookCheck() {
    guard bootHookCheck == nil, let check = parts.hookGateCheck else { return }
    bootHookCheck = Task { @BotActor [weak self] in
      let r = await check()
      guard let self, !self.stopped else { return }
      self.log.write("guard", r.problem.map { "\(r.label) 실패: \($0)" } ?? "\(r.label) 통과 · claude \(r.version ?? "?")")
      self.hookCheckLine = StatusLine(label: r.label, value: r.value, warn: r.passed ? nil : true)
      self.health.setBotStatus(self.botLines())
    }
  }

  /// Review M3: approvals whose execute was cut off and never answered, named on the dashboard for a day: the pack may
  /// have acted.
  func unknownExecuteLines() -> [StatusLine] {
    core.approvals.unknownOutcomes(since: clock.nowMs() - 86_400_000).map { a in
      StatusLine(label: "결과 모름", value: "#\(a.id) \(jsSlice(a.summary ?? "", 0, 60)) — 실행됐는지 확인해 주세요", warn: true)
    }
  }

  // MARK: posting

  func allowedTarget(_ channel: String) -> Bool {
    cfg.trigger.channels.contains { jsStrictEquals($0, channel) } || (cfg.trigger.dms && Trigger.isDmChannel(channel))
  }

  /// trigger.markPosts (a shared install's default): the old 🤖 marker, which every SlackMe install ignores.
  func markPost(_ text: String) -> String {
    cfg.trigger.markPosts && !PostedLog.hasLegacyMarker(text) ? ":robot_face: \(text)" : text
  }

  /// trigger.maxRepliesPerThread: passive triggers answer a thread at most this often per 24 h.
  func overThreadCap(_ key: String) -> Bool {
    let cap = cfg.trigger.maxRepliesPerThread
    if cap == 0 { return false }
    let since = clock.nowMs() - 86_400_000
    let recent = (repliesByThread[JSKey(key)] ?? []).filter { $0 > since }
    repliesByThread[JSKey(key)] = recent
    return recent.count >= cap
  }

  /// post(): allowlisted targets only; shadow writes state/shadow.log; live records the post (before the send, then
  /// with its ts), SEALS it in the outbox and hands it to the poster. threadTs "" = a top-level message (a DM).
  /// Review M7: Slack splits a long chat.postMessage into several messages, and their later parts may not be recognised
  /// as the bot's own (one posted under the owner's token would then read as an owner follow-up). Under the Web API
  /// transport the bot splits first, below Slack's size, so every part is its own sealed, remembered, recorded post.
  /// Keep it until probe 9 shows how Slack reports split messages.
  public static let webAPIPartLimit = 3_500

  /// Posts `text` (in parts under the Web API transport); the last part's ts — the one that carries any ✅ request.
  @discardableResult
  public func post(_ channel: String, _ threadTs: String, _ text: String) async throws -> String? {
    guard allowedTarget(channel) else { throw BotError("허용되지 않은 채널: \(channel)") }
    // The last redaction, whatever made the text (Core.out redacted its own already; reviews and notices come here
    // too), before any split could cut a secret in two.
    let checked = Egress.redacting(text, secrets: Egress.knownSecrets(env: env, secretFileEnvs: parts.pack.info.secretFileEnvs))
    if !checked.found.isEmpty {
      log.write("egress", "게시 직전에 비밀값으로 보이는 부분을 가림 (\(checked.found.joined(separator: ", "))) \(channel) \(threadTs)")
    }
    let text = checked.text
    let pieces = cfg.backends.slack == .webapi ? CoreText.splitLong(text, limit: Self.webAPIPartLimit) : [text]
    var ts: String?
    do {
      for piece in pieces { ts = try await postPart(channel, threadTs, piece) }
    } catch let w as PostWithheld {
      // B's version gate held it back (review M1): a shadow outcome, already in state/shadow.log with its own `post`
      // activity line (status "shadow") — not a failed send, not logged twice — and the dashboard says so.
      health.postWithheld(reason: w.reason)
      return nil
    }
    return ts
  }

  /// The 🤖 on a message a deep answer is coming for. The same stops as a post (an allowed target, shadow mode, the
  /// poster's version gate), sealed in the outbox as a reaction entry, and checked afterwards: an entry still unused means
  /// the guard never let it through.
  public func react(_ channel: String, _ ts: String) async throws {
    guard allowedTarget(channel) else { throw BotError("허용되지 않은 채널: \(channel)") }
    if shadow {
      log.write("shadow", "🤖 반응은 달지 않고 기록만 함 (\(channel) \(ts))")
      return
    }
    let sealed = try outbox.sealReaction(channel: channel, ts: ts, emoji: BotReaction.emoji)
    do {
      try await parts.poster.react(sealed)
    } catch let w as PostWithheld {
      log.write("shadow", "🤖 반응 보류: \(w.reason)")
      return
    }
    if outbox.hasUnusedReaction(channel: channel, ts: ts, emoji: sealed.emoji) { throw BotError("가드를 통과하지 못해 🤖 반응을 달지 못함") }
    log.write("answer", "🤖 반응 \(channel) \(ts)")
  }

  private func postPart(_ channel: String, _ threadTs: String, _ text: String) async throws -> String? {
    let text = markPost(text)
    if shadow {
      try FS.appendFile(paths.state("shadow.log"), "\n===== \(clock.isoNow()) \(channel) thread=\(threadTs)\n\(text)\n", mode: 0o600)
      log.write("shadow", "게시 대신 기록함 → state/shadow.log (\(channel) \(threadTs))")
      activity.record(ActivityEvent(kind: .post, channel: channel, threadTs: threadTs, status: "shadow", text: text, shadow: true))
      return nil
    }
    do {
      // How later reads know it is ours (no visible marker): recorded before the send, since a send can land on Slack
      // and still fail to return its ts, then again with the ts.
      posted.remember(channel: channel, ts: nil, text: text)
      let sealed = try outbox.seal(channel: channel, threadTs: threadTs, text: text)
      let ts = try await parts.poster.post(sealed, verifyOnly: false)
      if let ts, !ts.isEmpty { posted.remember(channel: channel, ts: ts, text: text) }
      activity.record(ActivityEvent(kind: .post, channel: channel, threadTs: threadTs, ts: ts, status: "sent", text: text))
      health.postSent()
      return ts
    } catch let w as PostWithheld {
      throw w  // post() notes it; no failed line
    } catch {
      activity.record(ActivityEvent(kind: .post, channel: channel, threadTs: threadTs, status: "failed", text: text, note: jsSlice(jsMessage(error), 0, 200)))
      throw error
    }
  }

  /// The review worker's post: the loop's post(), and its thread counts as one the bot is active in.
  func reviewPost(_ channel: String, _ threadTs: String, _ text: String) async throws -> String? {
    let ts = try await post(channel, threadTs, text)
    if !threadTs.isEmpty && !Trigger.isDmChannel(channel) { try rememberThread(channel, threadTs) }
    return ts
  }

  /// core.onReviewRequest: queue it (activity either way), wake the worker.
  func onReviewRequest(_ req: ReviewRequest) -> ReviewDecision {
    let r = parts.review.enqueue(req)
    let ok: Bool = if case .ok = r { true } else { false }
    let note: String? = if case let .declined(reason) = r { reason } else { req.force == true ? "다시 돌리기" : nil }
    activity.record(
      ActivityEvent(
        kind: .review, channel: req.channel, threadTs: req.threadTs, status: ok ? "queued" : "declined", requester: req.requester, note: note,
        repo: req.repo, number: req.number))
    if case let .declined(reason) = r { return .declined(reason) }
    parts.review.wake()
    return .ok
  }

  // MARK: poll.json

  private func updateState(_ fn: (inout JSObject) -> Void) throws {
    try st.update { v in
      var o = v.objectValue ?? JSObject()
      fn(&o)
      v = .object(o)
    }
  }

  /// `Object.fromEntries([...unexpired, ...added])` for one of the expiring maps.
  private func refresh(_ field: String, adding keys: [String], ttlMs: Int) throws {
    try updateState { x in
      let now = clock.nowMs()
      var out = JSObject()
      for (k, exp) in x[field]?.objectValue ?? JSObject() where jsToNumber(exp) > Double(now) { out[k] = exp }
      for k in keys { out[k] = .number(Double(now + ttlMs)) }
      x[field] = .object(out)
    }
  }

  func rememberThread(_ channel: String, _ threadTs: String) throws {
    try refresh("activeThreads", adding: ["\(channel):\(threadTs)"], ttlMs: Self.threadTtlMs)
  }

  /// Free signal from every search: any message by the owner's account marks its thread as the owner's.
  func markOwnerThreads(_ found: [SlackMessage]) throws {
    let keys = found.filter { jsStrictEquals($0.user, core.approverUserId) && !Trigger.isDmChannel($0.channel) }
      .map { "\($0.channel):\($0.threadTs ?? $0.ts)" }
    if keys.isEmpty { return }
    try refresh("ownerThreads", adding: keys, ttlMs: Self.ownerThreadTtlMs)
  }

  static func cursorKey(_ channel: String) -> String { Trigger.isDmChannel(channel) ? dmKey : channel }

  private func cursor(_ channel: String) -> String? { st.read()["cursor"]?[Self.cursorKey(channel)].map { jsToString($0) } }

  // MARK: messages

  private func message(_ m: SlackMessage) -> PostedMessage { PostedMessage(text: m.text, ts: m.ts, channel: m.channel, user: m.user) }
  /// One of the bot's own posts (posted.jsonl: recorded ts or text fingerprint; the old 🤖 prefix).
  func isOwnReply(_ m: SlackMessage) -> Bool { posted.isOwnPost(message(m), ownerId: core.approverUserId) }
  /// Any SlackMe bot's post, ours or another person's (marked): never answered, never team knowledge.
  func isAnyBot(_ m: SlackMessage) -> Bool { posted.isBotPost(message(m), ownerId: core.approverUserId) }

  private func conversation(_ list: [SlackMessage]) -> [ConversationLine] {
    list.map { ConversationLine(ts: $0.ts, user: $0.user, text: $0.text, channel: $0.channel) }
  }

  /// handle(): the trigger rules, plus the thread lookups an untagged reply needs.
  func handle(_ m: SlackMessage, prefetched: [SlackMessage]? = nil) async throws {
    let approver = core.approverUserId
    let active = Set((st.read()["activeThreads"]?.objectValue ?? JSObject()).keys)
    let initial = Trigger.triggerReason(
      IncomingMessage(channel: m.channel, user: m.user, text: m.text, ts: m.ts, threadTs: m.threadTs),
      TriggerPolicy(
        channels: cfg.trigger.channels, approverUserId: approver, botUserId: "", questionChannels: cfg.trigger.questionChannels,
        allowDMs: cfg.trigger.dms, activeThreads: active),
      posted: posted)
    var reason = initial
    var fetched = prefetched
    if reason == nil, let parent = m.threadTs, !parent.isEmpty, !jsStrictEquals(parent, m.ts),
      cfg.trigger.channels.contains(where: { jsStrictEquals($0, m.channel) }), !isAnyBot(m)
    {
      // Untagged reply in a channel thread: is it part of a conversation with the owner?
      let key = "\(m.channel):\(parent)"
      let s = st.read()
      let authorIsOwner = jsStrictEquals(m.user, approver)
      let botActiveInThread = jsTruthy(s["activeThreads"]?[key])
      var ownerInThread = jsTruthy(s["ownerThreads"]?[key])
      var previousIsBot = false
      let checkedUntil = s["threadChecked"]?[key].map { jsToNumber($0) } ?? 0
      let needThread = authorIsOwner ? botActiveInThread : !ownerInThread && !(checkedUntil > Double(clock.nowMs()))
      if needThread {
        let thread: [SlackMessage]
        if let fetched {
          thread = fetched
        } else {
          let readFrom = clock.nowMs()
          thread = try await parts.reader.readThread(channel: m.channel, threadTs: parent)
          spans["\(m.channel):\(m.ts)", default: AnswerSpans()].read += clock.nowMs() - readFrom
        }
        fetched = thread
        let before = thread.filter { jsCompare($0.ts, m.ts) < 0 }
        previousIsBot = before.last.map(isOwnReply) ?? false
        if !authorIsOwner {
          ownerInThread = thread.contains { jsStrictEquals($0.user, approver) }
          try refresh(ownerInThread ? "ownerThreads" : "threadChecked", adding: [key], ttlMs: ownerInThread ? Self.ownerThreadTtlMs : Self.checkedTtlMs)
        }
      }
      reason = Trigger.threadReason(
        authorIsOwner: authorIsOwner, text: m.text, ts: m.ts, channel: m.channel, ownerInThread: ownerInThread,
        botActiveInThread: botActiveInThread, previousIsBot: previousIsBot, posted: posted)
    }
    guard let reason else { return }
    let thread = fetched
    try await health.busyWith(.answer, channel: m.channel) { try await self.answer(m, reason, thread) }
  }

  /// What one answer did so far (the post loop sets it).
  private final class AnswerTrack: @unchecked Sendable {
    var firstAt: Int?
  }

  /// answer(): one message the trigger rules picked (the dashboard shows it as "busy: answer").
  func answer(_ m: SlackMessage, _ reason: TriggerReason, _ fetched: [SlackMessage]?) async throws {
    let askedAt = jsNumber(m.ts) * 1000
    let approver = core.approverUserId
    // Channels: always answer in the message's thread. DMs: reply in place (thread only if it is one).
    let threadTs = m.threadTs ?? (reason == .dm ? "" : m.ts)
    let capKey = "\(m.channel):\(threadTs)"
    if Self.capped.contains(reason) && overThreadCap(capKey) {
      log.write("answer", "스레드 답 한도(\(cfg.trigger.maxRepliesPerThread)회/24h)라 건너뜀 \(m.channel) \(m.ts)")
      return
    }
    // The conversation around the message: its thread, the DM so far, or (a top-level channel message) its replies.
    let reader = parts.reader
    let readConv: @BotActor () async throws -> [SlackMessage] = {
      if let t = m.threadTs { return try await reader.readThread(channel: m.channel, threadTs: t) }
      if reason == .dm { return (try? await reader.readRecent(dm: m.channel, limit: 12)) ?? [m] }
      return (try? await reader.readThread(channel: m.channel, threadTs: m.ts)) ?? [m]
    }
    let conv: [SlackMessage]
    let readFrom = clock.nowMs()
    if m.threadTs != nil, let fetched { conv = fetched } else { conv = try await readConv() }
    let spanKey = "\(m.channel):\(m.ts)"
    spans[spanKey, default: AnswerSpans()].read += clock.nowMs() - readFrom
    // Context ends at the message being answered (later replies must not look "latest"); later lines only tell
    // whether the owner already answered it himself.
    var thread: [SlackMessage]
    if m.threadTs != nil {
      thread = jsSliceTail(conv.filter { jsCompare($0.ts, m.ts) <= 0 }, cfg.answer.threadMessages)
    } else if reason == .dm {
      thread = conv.filter { jsCompare($0.ts, m.ts) <= 0 }  // the DM so far is the context
    } else {
      thread = [m]
    }
    if !thread.contains(where: { jsStrictEquals($0.ts, m.ts) }) { thread.append(m) }
    let startedAt = clock.nowMs()
    // Only someone else's message can be "already answered by him": his own self-mention asks the bot to act.
    let fromOwner = jsStrictEquals(m.user, approver)
    // What came after the message: whether the same person went on (one answer, to their last message), and what this
    // bot already posted after it (another answer did, while this one waited).
    let after = conv.filter { jsCompare($0.ts, m.ts) > 0 }.sorted { jsCompare($0.ts, $1.ts) < 0 }
    let burst = CoreText.burst(
      reason: reason, requester: m.user, ownerId: approver, messageTs: m.ts, later: after.map { (user: $0.user, ts: $0.ts, text: $0.text) })
    let repliedAfter = after.filter { isOwnReply($0) }.map(\.text)
    let together = CoreText.goesOnFrom(
      reason: reason, requester: m.user, ownerId: approver, messageTs: m.ts,
      text: m.text,
      earlier: conv.filter { jsCompare($0.ts, m.ts) < 0 }.sorted { jsCompare($0.ts, $1.ts) < 0 }.map { (user: $0.user, ts: $0.ts, text: $0.text) })
    let track = AnswerTrack()
    let channel = m.channel
    let res = try await core.respond(
      RespondInput(
        channel: m.channel, threadTs: threadTs, messageTs: m.ts, requester: m.user, reason: reason,
        thread: thread.map { t in
          ThreadLine(
            user: t.userName.isEmpty ? t.user : t.userName, text: t.text, ts: t.ts, isBot: isOwnReply(t),
            otherBot: !isOwnReply(t) && PostedLog.hasLegacyMarker(t.text), fromOwner: jsStrictEquals(t.user, approver))
        },
        // A reaction, not a reply: it neither marks the thread active nor counts as the first answer.
        react: { [weak self] in try await self?.react(channel, m.ts) },
        ownerAnswered: !fromOwner && Trigger.ownerAnsweredAfter(conversation(conv), messageTs: m.ts, ownerId: approver, posted: posted),
        burst: burst, repliedAfter: repliedAfter, together: together))
    // A deep answer takes minutes: if he answered it himself meanwhile, his reply stands. Never for his own requests,
    // never when it carries an approval request.
    var posts = res.posts
    var status = res.status
    var note = res.note
    let late = !fromOwner && !posts.isEmpty && status == .posted && !posts.contains { $0.approvalId != nil }
      && clock.nowMs() - startedAt > 30_000
    if late, Trigger.ownerAnsweredAfter(conversation((try? await readConv()) ?? []), messageTs: m.ts, ownerId: approver, posted: posted) {
      log.write("answer", "답을 만드는 동안 주인이 먼저 답함 · 게시 안 함 \(m.channel) \(m.ts)")
      posts = []
      status = .skipped
      note = "owner-answered-late"
    }
    // A quick answer gets the 🤖 too, once it is sure to be posted (a deep one got it before its model run); it goes on
    // beside the posts, and a failure only logs.
    var quickReaction: Task<Void, Never>?
    if res.route == Route.Kind.quick.rawValue, status == .posted, !posts.isEmpty {
      let log = self.log
      quickReaction = Task { @BotActor [weak self] in
        do { try await self?.react(channel, m.ts) } catch { log.write("answer", "🤖 반응 실패:", jsSlice(jsMessage(error), 0, 160)) }
      }
    }
    let postFrom = clock.nowMs()
    for p in posts {
      do {
        let ts = try await post(m.channel, threadTs, p.text)
        track.firstAt = track.firstAt ?? clock.nowMs()
        if !threadTs.isEmpty && !Trigger.isDmChannel(m.channel) { try rememberThread(m.channel, threadTs) }
        if let id = p.approvalId, let ts, !ts.isEmpty { try core.bind(id, ts) }
      } catch {
        log.write("post", "게시 실패 \(m.channel) \(threadTs):", jsMessage(error))
      }
    }
    await quickReaction?.value
    if track.firstAt != nil {
      let now = clock.nowMs()
      lastPostAt = lastPostAt.filter { now - $0.value < 3_600_000 }
      lastPostAt[Self.conversation(m)] = now
    }
    if let first = track.firstAt, Self.capped.contains(reason) { repliesByThread[JSKey(capKey), default: []].append(first) }
    // Where the time went besides the answer itself (that one is on the answer line): the direct reads, the wait for
    // the conversation's earlier answer (one at a time per conversation) and the posts.
    // "총": from the message's Slack ts, so whatever no span names (the notification, a notified message waiting for
    // the read of an earlier one, the answer line's own spans) is the rest of it.
    let s = spans[spanKey] ?? AnswerSpans()
    let took = CoreText.durations([
      ("읽기", s.read), ("대기", s.wait), ("게시", posts.isEmpty ? 0 : clock.nowMs() - postFrom), ("총", clock.nowMs() - Int(askedAt)),
    ])
    log.write("answer", "\(reason.rawValue) \(m.channel) \(m.ts) → \(status.rawValue)\(note.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? "")\(took)")
    // ms from the question's Slack ts: first post of this answer, and done. Cost: answer model only. The question's
    // text only when the bot answered or refused it.
    let answered = status == .posted || status == .refused
    activity.record(
      ActivityEvent(
        kind: .answer, channel: m.channel, threadTs: threadTs.isEmpty ? nil : threadTs, ts: m.ts, status: status.rawValue, reason: reason.rawValue,
        route: res.route, model: res.model, requester: m.userName.isEmpty ? m.user : m.userName, user: m.user,
        text: answered ? jsSlice(m.text, 0, 1000) : nil, note: note, firstMs: answered ? track.firstAt.map { Double($0) - askedAt } : nil,
        doneMs: answered ? Double(clock.nowMs()) - askedAt : nil, costUsd: res.costUsd))
  }

  // MARK: approvals, digest, tick

  func checkApprovals() async {
    for a in core.approvals.pending() {
      do {
        let reactions = try await parts.reader.reactions(channel: a.channel, ts: a.approvalMsgTs)
        if let out = try await core.decide(a.id, reactions) { try await post(a.channel, a.threadTs, out.text) }
      } catch {
        log.write("approve", "#\(a.id) 확인 실패:", jsMessage(error))
      }
    }
    await parts.review.checkApprovals()
  }

  func maybeDigest() async throws {
    let s = st.read()
    if Double(clock.nowMs()) - jsToNumber(s["lastDigestAt"]) < Double(cfg.knowledge.intervalSec) * 1000 { return }
    for (channel, items) in s["digestBuffer"]?.objectValue ?? JSObject() {
      let list = items.arrayValue ?? []
      if list.isEmpty || !cfg.knowledge.channels.contains(where: { jsStrictEquals($0, channel) }) { continue }
      do {
        _ = try await parts.knowledge.digest(channelName: "<#\(channel)>", items: list.map(Self.digestItem))
      } catch {
        log.write("knowledge", "\(channel) 실패:", jsMessage(error))
        return  // keep the buffer, retry next time
      }
    }
    let now = clock.nowMs()
    try updateState { x in
      x["digestBuffer"] = .object(JSObject())
      x["lastDigestAt"] = .number(Double(now))
    }
  }

  static func digestItem(_ v: JSONValue) -> DigestItem {
    let r = RecordReader(v)
    return DigestItem(ts: r.string("ts"), author: r.string("author"), text: r.string("text"), link: r.string("link"), replyTo: r.optString("replyTo"))
  }

  /// One search tick: new messages (answered in order, cursors advanced), owner memory, the digest buffer, approvals,
  /// the digest, owner memory distill, and the background passes (chat decisions; session memory when enabled).
  public func tick() async throws -> (found: Int, fresh: Int) {
    let s = st.read()
    let now = jsNumberToString(Double(clock.nowMs()) / 1000)
    // First run: start from "now" so old messages are not answered. DMs share one cursor ("@dm").
    let keys = cfg.trigger.channels + (cfg.trigger.dms ? [Self.dmKey] : [])
    // Nothing to watch: no search, no cost — but approvals still expire and the digest still runs.
    if keys.isEmpty {
      try await gate.exclusive {
        health.phase(.approvals)
        await checkApprovals()
        health.phase(.digest)
        try await maybeDigest()
      }
      return (0, 0)
    }
    for c in keys where !jsTruthy(s["cursor"]?[c]) {
      try updateState { x in
        var cur = x["cursor"]?.objectValue ?? JSObject()
        cur[c] = .string(now)
        x["cursor"] = .object(cur)
      }
    }
    let after = jsUTCDay(clock.nowMs() - 2 * 86_400_000)
    let found = try await parts.reader.search(channels: cfg.trigger.channels, after: after, dms: cfg.trigger.dms)
    try markOwnerThreads(found)
    let fresh = found.filter { m in jsCompare(m.ts, cursor(m.channel) ?? now) > 0 }
    if !found.isEmpty { log.write("tick", "검색 \(found.count)개 · 새 메시지 \(fresh.count)개") }
    try updateState { x in x["idleStreak"] = .number(fresh.isEmpty ? jsToNumber(x["idleStreak"]) + 1 : 0) }

    // Owner memory: what the owner typed in the allowlisted channels becomes tone samples and distilled positions.
    let knowledge = parts.knowledge
    let approver = core.approverUserId
    if cfg.persona.learnVoice {
      knowledge.captureOwnerMessages(
        fresh.filter { knowledge.ownerVoiceEligible($0, owner: approver) }.map { OwnerMessage(ts: $0.ts, channel: $0.channel, text: $0.text, link: $0.permalink) })
    }

    health.phase(.answers)
    // Up to answer.maxConcurrent answers at once (one per conversation), started in order. A cursor moves past a message
    // once it and every earlier new message under that cursor are over, answered or failed: a stop mid-answer never
    // skips one. A message a notification already took is over once that answer is.
    let progress = CursorProgress()
    var started: [Task<Void, Never>] = []
    for m in fresh {
      // DMs are never recorded into the shared knowledge base.
      if !isAnyBot(m) && !Trigger.isDmChannel(m.channel) && cfg.knowledge.channels.contains(where: { jsStrictEquals($0, m.channel) }) {
        try updateState { x in
          var buf = x["digestBuffer"]?.objectValue ?? JSObject()
          var items = buf[m.channel]?.arrayValue ?? []
          var item: JSObject = [
            "ts": .string(m.ts), "author": .string(m.userName.isEmpty ? m.user : m.userName), "text": .string(m.text), "link": .string(m.permalink),
          ]
          if let r = m.threadTs { item["replyTo"] = .string(r) }
          items.append(.object(item))
          buf[m.channel] = .array(Array(items.suffix(500)))
          x["digestBuffer"] = .object(buf)
        }
      }
      let k = Self.cursorKey(m.channel)
      let place = progress.add(k, m.ts)
      let over: @BotActor () -> Void = { [self] in
        for ts in progress.finish(k, place) {
          do { try moveCursor(k, past: ts) } catch { progress.error = progress.error ?? error }
        }
      }
      let failed: @BotActor (any Error) -> Void = { [self] error in log.write("answer", "\(m.channel) \(m.ts) 실패:", jsMessage(error)) }
      let key = "\(m.channel):\(m.ts)"
      if let t = startAnswer(key, m, failed: failed, over: over) {
        started.append(t)
      } else if let other = answerTasks[key] {
        started.append(Task { @BotActor in
          await other.value
          over()
        })
      } else {
        over()
      }
    }
    for t in started { await t.value }
    if let e = progress.error { throw e }
    // An exclusive turn: an approved action never runs while an answer is being made (an answer can propose or start
    // an action, and both change approvals.json).
    try await gate.exclusive {
      health.phase(.approvals)
      await checkApprovals()
      health.phase(.digest)
      try await maybeDigest()
      health.phase(.distill)
      if cfg.persona.learnVoice {
        do { try await knowledge.maybeDistill() } catch { log.write("owner", "기억 갱신 실패:", jsSlice(jsMessage(error), 0, 200)) }
      }
    }
    // Decisions from new Claude sessions (queued by the global hook), and session memory: in the background, never
    // overlapping (each pass guards itself), no tick phase (SEAMS L1).
    let secrets = Egress.knownSecrets(env: env, secretFileEnvs: parts.pack.info.secretFileEnvs)
    Task { @BotActor in await knowledge.maybeExtractChatDecisions(secrets: secrets) }
    if cfg.sessionMemory.enabled { Task { @BotActor in await knowledge.maybeRecordSessions(secrets: secrets) } }
    // The knowledge folder (private/knowledge-hub): imported documents and 진행 현황 first, so the folder pass indexes
    // them. All run while the folder is off too: the digest returns at once, and the folder pass empties the bot-owned
    // answer copy (knowledge/hub/) so turning the folder off leaves nothing answer-visible (PLAN §10).
    Task { @BotActor in
      await knowledge.maybeDigestDocs(secrets: secrets)
      await knowledge.maybeBuildWorkStatus(secrets: secrets)
      await knowledge.maybeBuildHub(secrets: secrets)
    }
    return (found.count, fresh.count)
  }

  // MARK: signals

  /// The watcher's poke: a pointer to one message is read directly and answered at once (drain(), beside a running
  /// tick); a bare poke runs a search tick now and once more 45 s later (search can lag notifications).
  public func onSignal(_ ref: SignalRef) {
    guard let channel = ref.channel, allowedTarget(channel) else { return }  // the watcher filters too
    health.signal()
    let now = clock.nowMs()
    if let ts = ref.ts {
      let key = "\(channel):\(ts)"
      if exactHandled.contains(key) || exactQueue.contains(where: { jsStrictEquals("\($0.channel ?? ""):\($0.ts ?? "")", key) }) { return }
      // Slack re-shows old notifications (e.g. after wake): anything the search ticks already passed was handled.
      if jsCompare(ts, cursor(channel) ?? "0") <= 0 {
        log.write("signal", "알림 수신 (\(channel) \(ts)) — 이미 처리한 메시지라 건너뜀")
        return
      }
      exactQueue.append(ref)
      log.write("signal", "알림 수신 (\(channel) \(ts)) — 그 메시지를 바로 읽음")
      startDrain()
    } else {
      if now - lastSignalWake < Self.minSignalGapMs { return }
      lastSignalWake = now
      recheckAt = now + Self.recheckMs
      nextTickAt = 0
      log.write("signal", "알림 수신 (\(channel)) — 바로 검색")
      wake()
    }
  }

  private func startDrain() {
    guard drainTask == nil, !stopped else { return }
    drainTask = Task { @BotActor [weak self] in await self?.drain() }
  }

  /// Until the notified messages queued so far are read and every answer started so far is over (tests; the loop never
  /// waits for it).
  func drained() async {
    await drainTask?.value
    while let t = answerTasks.values.first { await t.value }
  }

  /// Answers notified messages straight from their pointer: one direct read, no search. Runs in its own task, so a
  /// search tick does not hold it up; each answer then takes its place in line and runs in its own task, and drain goes
  /// on to the next pointer.
  private func drain() async {
    while !stopped, let ref = exactQueue.first {
      await answerPointer(ref)
      exactQueue.removeFirst()
    }
    drainTask = nil
  }

  private func answerPointer(_ ref: SignalRef) async {
    guard let channel = ref.channel, let ts = ref.ts else { return }
    let key = "\(channel):\(ts)"
    if exactHandled.contains(key) { return }  // a tick answered it meanwhile
    let readFrom = clock.nowMs()
    do {
      var m: SlackMessage?
      var thread: [SlackMessage]?
      if let t = ref.threadTs, !jsStrictEquals(t, ts) {
        let list = try await parts.reader.readThread(channel: channel, threadTs: t)
        thread = list
        m = list.first { jsStrictEquals($0.ts, ts) }
      } else {
        m = try await parts.reader.readMessage(channel: channel, ts: ts)
      }
      guard let m else {
        log.write("signal", "\(key) 를 바로 읽지 못함 — 검색으로 확인")
        recheckAt = clock.nowMs() + Self.recheckMs
        requestTick()
        return
      }
      let read = clock.nowMs() - readFrom
      let started = startAnswer(key, m, prefetched: thread, readAt: readFrom, failed: { [self] error in
        log.write("signal", "\(key) 처리 실패 — 검색으로 확인:", jsSlice(jsMessage(error), 0, 160))
        requestTick()
      })
      // Before the answer's task runs (it starts at this actor's next suspension), and only for an answer this started.
      if started != nil { spans[key, default: AnswerSpans()].read += read }
    } catch {
      log.write("signal", "\(key) 처리 실패 — 검색으로 확인:", jsSlice(jsMessage(error), 0, 160))
      requestTick()
    }
  }

  /// The one way into an answer, for the tick's new messages and notified ones alike: once per message (`channel:ts`),
  /// whichever path gets there first. Marked here, before anything waits, so an answer that failed is not tried again
  /// by the other path. It takes its place in line at once and runs in its own task when the gate lets it: handle(),
  /// then `failed` if that threw, then `over` (both before its place is given up). nil: already taken.
  /// `prefetched`: the thread as read at `readAt` (default: now); dropped when an answer posted in the conversation since.
  @discardableResult
  func startAnswer(
    _ key: String, _ m: SlackMessage, prefetched: [SlackMessage]? = nil, readAt: Int? = nil, failed: @escaping @BotActor (any Error) -> Void,
    over: @escaping @BotActor () -> Void = {}
  ) -> Task<Void, Never>? {
    if exactHandled.contains(key) { return nil }
    exactHandled.insert(key)
    let conversation = Self.conversation(m)
    let ticket = gate.enqueue(.answer(conversation: conversation))
    let queuedAt = clock.nowMs()
    let readAt = readAt ?? queuedAt
    let task = Task { @BotActor [self] in
      await gate.wait(ticket)
      spans[key, default: AnswerSpans()].wait += clock.nowMs() - queuedAt
      // An answer in the same conversation posted after the thread was read: read it again, so this answer sees it.
      let thread = (lastPostAt[conversation] ?? Int.min) >= readAt ? nil : prefetched
      do { try await handle(m, prefetched: thread) } catch { failed(error) }
      over()
      gate.release(ticket)
      answerTasks[key] = nil
      spans[key] = nil
    }
    answerTasks[key] = task
    return task
  }

  /// The conversation a message's answer belongs to, as answer() routes it: the thread it is answered in (a top-level
  /// channel message starts one), or, for a top-level DM message (answered in place, the DM so far as context), the DM.
  static func conversation(_ m: SlackMessage) -> String {
    if Trigger.isDmChannel(m.channel) && m.threadTs == nil { return m.channel }
    return "\(m.channel):\(m.threadTs ?? m.ts)"
  }

  /// Moves a cursor past `ts` (never back).
  private func moveCursor(_ k: String, past ts: String) throws {
    try updateState { x in
      var cur = x["cursor"]?.objectValue ?? JSObject()
      let prev = cur[k].map { jsToString($0) } ?? "0"
      if jsCompare(ts, prev) > 0 { cur[k] = .string(ts) }
      x["cursor"] = .object(cur)
    }
  }
}

/// A tick's new messages under each cursor key, in the order they came, and which are over: a cursor moves past a
/// message only once it and every earlier one under that key are over.
@BotActor
final class CursorProgress {
  private var lists: [String: [(ts: String, over: Bool)]] = [:]
  private var next: [String: Int] = [:]
  /// The first cursor write that failed (the tick rethrows it once its answers are over).
  var error: (any Error)?

  func add(_ key: String, _ ts: String) -> Int {
    lists[key, default: []].append((ts, false))
    return lists[key, default: []].count - 1
  }

  /// Marks one over; the ts values its key's cursor may now move past, in order.
  func finish(_ key: String, _ i: Int) -> [String] {
    guard var list = lists[key], i < list.count else { return [] }
    list[i].over = true
    var n = next[key] ?? 0
    var out: [String] = []
    while n < list.count, list[n].over {
      out.append(list[n].ts)
      n += 1
    }
    lists[key] = list
    next[key] = n
    return out
  }
}

/// `array.slice(-n)` (n 0 → the whole array, as JS slice(-0)).
func jsSliceTail<T>(_ a: [T], _ n: Int) -> [T] { n > 0 ? Array(a.suffix(n)) : a }

/// A Set with insertion order and a cap: past it, the oldest key goes (poll.ts exactHandled).
struct OrderedKeys: Sendable {
  let cap: Int
  private var order: [String] = []
  private var set = Set<JSKey>()
  init(cap: Int) { self.cap = cap }
  func contains(_ k: String) -> Bool { set.contains(JSKey(k)) }
  mutating func insert(_ k: String) {
    guard set.insert(JSKey(k)).inserted else { return }
    order.append(k)
    if order.count > cap { set.remove(JSKey(order.removeFirst())) }
  }
  var count: Int { order.count }
}

/// SIGTERM / SIGINT: a listener replaces the default exit, so exit explicitly (launchd restarts would otherwise leave
/// the old poller running).
@BotActor
enum ShutdownSignals {
  private static var sources: [any DispatchSourceSignal] = []

  static func install(_ loop: PollLoop) {
    for sig in [SIGTERM, SIGINT] {
      signal(sig, SIG_IGN)
      let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
      // @Sendable: Dispatch runs this on a global queue. Without it the closure inherits @BotActor from this function
      // and Swift 6's isolation check aborts the process on the first SIGTERM (wave 2: found by the binary e2e test).
      src.setEventHandler { @Sendable in
        Task { @BotActor in
          loop.shutdown()
          exit(0)
        }
      }
      src.resume()
      sources.append(src)
    }
  }
}
