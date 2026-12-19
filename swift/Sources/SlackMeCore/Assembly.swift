// The composition root (wave 2): every concrete part the bot runs with, built once from the loaded config, Paths and
// BotEnv (poll.ts did all of this at module load). Each piece is the module owner's own type; this file only connects
// them, as WIRING.md pins it:
//   - ONE slackme-guard path (beside the running executable) for B's connector runs and self-check, A's review stages
//     and E's review context;
//   - the SAME ClaudeVersionGate for the connector poster and the boot self-check (its canary runs at boot even under
//     shadow: lead decision — it doubles as the automated owner probe 7);
//   - the pack (LocalPack.load: NoPack without mcpServers, rex hosts and config/wording.json; the servers the bot starts
//     itself get HOME, PATH, their config env and their secretEnv values only; the built-in rex server is this binary);
//   - A's RoleRouter as C's answer + quick engines, D's text engine and E's review engine;
//   - D's BotKnowledge and E's ReviewWorker sharing one PostedLog; A's Render.Pages as E's pages;
//   - the Web API transport when backends.slack is "webapi" (owner verified at boot; no connector, no canary).
// Stage runs (A) register in ChildRegistry.shared, which the loop's shutdown stops; E's own children (gh, git, Docs
// writer, site publisher) are in its context's registry, which ReviewService.killChildren stops.
import Darwin
import Foundation
import SlackMeGuards
import SlackMeKit
import SlackMeKnowledge
import SlackMeLLM
import SlackMePack
import SlackMeReview
import SlackMeSlack

public struct BotAssembly: Sendable {
  /// The running executable's absolute path: slackme-guard sits beside it (app Contents/MacOS, or .build/<cfg>).
  public var executablePath: String
  /// os.homedir() when BotEnv has no HOME.
  public var home: String
  /// The process environment (the app's): the base BotEnv is loaded over.
  public var processEnv: [String: String]
  /// The Web API transport's session (tests: a stub URLProtocol).
  public var session: URLSessionBox
  public var clock: any Clock
  /// The pack for this install (default LocalPack.load; HOME for `~/` is BotEnv's, else `home`).
  public var loadPack: @Sendable (Config?, Paths, BotEnv) async -> any Pack

  public init(
    executablePath: String? = nil, home: String? = nil, processEnv: [String: String]? = nil, session: URLSessionBox = .default,
    clock: any Clock = SystemClock(), loadPack: (@Sendable (Config?, Paths, BotEnv) async -> any Pack)? = nil
  ) {
    let base = processEnv ?? ProcessInfo.processInfo.environment
    let h = home ?? NSHomeDirectory()
    let exe = executablePath ?? BotAssembly.runningExecutable()
    self.executablePath = exe
    self.home = h
    self.processEnv = base
    self.session = session
    self.clock = clock
    self.loadPack = loadPack ?? { cfg, paths, env in
      await LocalPack.load(
        cfg: cfg, paths: paths, env: env, home: env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? h, botBinary: RexPack.botBinary(besides: exe))
    }
  }

  /// The absolute path of this process's executable (the kernel's, symlinks resolved), else argv[0] made absolute.
  public static func runningExecutable() -> String {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    if proc_pidpath(getpid(), &buf, UInt32(buf.count)) > 0 { return String(cString: buf) }
    return JSPath.resolve([CommandLine.arguments.first ?? "slackme-bot"], cwd: JSPath.currentDirectory())
  }

  /// The one slackme-guard every hook command names.
  public var guardBinary: String { HookCommand.binary(besides: executablePath) }

  /// os.homedir() as the bot sees it: BotEnv's HOME first.
  public func ownerHome(_ env: BotEnv) -> String { env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home }

  /// C's seam (Commands+C.swift).
  public var factory: BotPartsFactory {
    let me = self
    return { cfg, paths, env in try await me.makeParts(cfg: cfg, paths: paths, env: env) }
  }

  @BotActor
  public func makeParts(cfg: Config, paths: Paths, env: BotEnv) async throws -> BotParts {
    try await makeParts(cfg: cfg, paths: paths, env: env, pack: await loadPack(cfg, paths, env))
  }

  /// With the pack already loaded.
  @BotActor
  public func makeParts(cfg: Config, paths: Paths, env: BotEnv, pack: any Pack) async throws -> BotParts {
    let info = pack.info
    let guardBin = guardBinary
    let home = ownerHome(env)
    // Review H2: two gates. postGate (the connector canary, inside the transport) for Slack posts; hookGate (the hook
    // canary, both transports) for every other hook-dependent run, which also stops when the boot self-check failed.
    let boot = BootGuardProblems()
    let hooks = hookGate(cfg: cfg, paths: paths, env: env)
    let hookCheck = Self.hookCheck(gate: hooks, boot: boot)
    let slack = try await transport(cfg: cfg, paths: paths, env: env, pack: info)
    let router = roleRouter(cfg: cfg, paths: paths, env: env, pack: info, hookCheck: hookCheck)
    let posted = PostedLog(stateDir: paths.stateDir, clock: clock)
    let knowledge = BotKnowledge(
      ctx: KnowledgeContext(cfg: cfg, paths: paths, env: env, pack: info, clock: clock, home: home), text: router, posted: posted)
    let review = ReviewWorker(
      ctx: ReviewContext(
        paths: paths, env: env, clock: clock, pack: info, persona: PersonaContext(cfg: cfg, env: env, pack: info), guardBinary: guardBin,
        home: home, posted: posted, hookCheck: hookCheck),
      cfg: cfg, engine: router, pages: Render.Pages(paths: paths, config: cfg, env: env, pack: info), text: router)
    // Review S3: the same hook gate, verified once at boot in the background (one canary run per version between them).
    let hookState = GuardCanaryState(stateDir: paths.stateDir, name: HookCanary.stateName)
    // No token: the bot's model runs depend on its own login (`slackme-bot onboard login`); its absence is said at boot.
    let claude = ClaudeCLI.executable(cfg, home: home)
    var loginMissing: (@Sendable () async -> Bool)?
    if Detect.sandboxAuth(env) == "login" {
      loginMissing = { @Sendable in await OnboardCLI.botLoginMissing(claude: claude, paths: paths, env: env) }
    }
    return BotParts(
      reader: slack.reader, poster: slack.poster, quick: router, answer: router, pack: pack,
      guardCheck: RecordingGuardCheck(inner: slack.guardCheck, box: boot), knowledge: knowledge, review: review, repos: nil, clock: clock,
      hookGateCheck: { await Self.check(.hook, gate: hooks, state: hookState) }, claudeLoginMissing: loginMissing)
  }

  /// One gate's verify, with the claude version its state says it passed on.
  public static func check(_ gate: GateCheck.Gate, gate g: ClaudeVersionGate, state: GuardCanaryState) async -> GateCheck {
    let v = await g.verify()
    return GateCheck(gate: gate, problem: v.problem, version: v.problem == nil ? state.passedVersion : nil)
  }

  /// `slackme-bot canary` (review S3): both gates once — the hook gate under either transport, the post gate (the
  /// connector canary) on the connector transport.
  public func gateChecks(cfg: Config, paths: Paths, env: BotEnv, pack: PackDescription) async -> [GateCheck] {
    var out = [await Self.check(.hook, gate: hookGate(cfg: cfg, paths: paths, env: env), state: GuardCanaryState(stateDir: paths.stateDir, name: HookCanary.stateName))]
    if cfg.backends.slack == .connector {
      let setup = ConnectorSetup(paths: paths, env: env, cfg: cfg, guardBinary: guardBinary, stripEnv: pack.stripEnv, home: ownerHome(env))
      out.append(await Self.check(.post, gate: setup.transport(clock: clock).gate, state: GuardCanaryState(stateDir: paths.stateDir)))
    }
    return out
  }

  /// The hook gate (review H2): S's HookCanary under either transport, its own state (state/hook-canary.json).
  public func hookGate(cfg: Config, paths: Paths, env: BotEnv) -> ClaudeVersionGate {
    ClaudeVersionGate.hooks(paths: paths, env: env, cfg: cfg, guardBinary: guardBinary, home: ownerHome(env), clock: clock)
  }

  /// What every hook-dependent run asks first. Problems the boot self-check found (when `boot` is given: the bot)
  /// refuse it; then the hook gate decides (its canary runs once per new claude version) and names the claude file it
  /// checked, which the run then starts.
  public static func hookCheck(gate: ClaudeVersionGate, boot: BootGuardProblems?) -> @Sendable () async -> HookClearance {
    { () async -> HookClearance in
      if let p = boot?.problems, !p.isEmpty { return HookClearance(problem: "가드 점검 실패: \(p.joined(separator: " · "))") }
      let v = await gate.verify()
      return HookClearance(problem: v.problem, executable: v.executable)
    }
  }

  /// A's engines: one RoleRouter (answer, quick, text, review) over ClaudeBackend and ReviewStages (stage B behind the
  /// hook check; one-off commands get a hook gate of their own).
  public func roleRouter(cfg: Config, paths: Paths, env: BotEnv, pack: PackDescription, hookCheck: (@Sendable () async -> HookClearance)? = nil) -> RoleRouter {
    let check = hookCheck ?? Self.hookCheck(gate: hookGate(cfg: cfg, paths: paths, env: env), boot: nil)
    let stages = ReviewStages(paths: paths, env: env, config: cfg, stripEnv: pack.stripEnv, guardBinary: guardBinary, hookCheck: check)
    return RoleRouter(config: cfg, paths: paths, env: env, mcp: pack.mcp, stages: stages)
  }

  /// B's transport for cfg.backends.slack, with the self-check that matches it.
  public func transport(cfg: Config, paths: Paths, env: BotEnv, pack: PackDescription) async throws
    -> (reader: any SlackReader, poster: any SlackPoster, guardCheck: any GuardSelfCheck)
  {
    let setup = ConnectorSetup(paths: paths, env: env, cfg: cfg, guardBinary: guardBinary, stripEnv: pack.stripEnv, home: ownerHome(env))
    switch cfg.backends.slack {
    case .webapi:
      // S's pinned make: it checks the token's owner itself (auth.test user = APPROVER_USER_ID, else boot fails).
      let t = try await WebAPITransport.make(paths: paths, env: env, approverUserId: try env.require("APPROVER_USER_ID"), session: session)
      // No connector run, so no post canary; the guards (review bash) and the claude version are still checked.
      let check = GuardSelfChecker(
        paths: paths, env: env, guardBinary: guardBinary, stripEnv: pack.stripEnv, versionText: { await setup.claudeVersionText() }, gate: nil,
        reviewBash: !cfg.review.repos.isEmpty)
      return (t.reader, t.poster, check)
    case .connector:
      let t = setup.transport(clock: clock)
      let check = GuardSelfChecker(
        paths: paths, env: env, guardBinary: guardBinary, stripEnv: pack.stripEnv, versionText: { await setup.claudeVersionText() }, gate: t.gate,
        reviewBash: !cfg.review.repos.isEmpty)
      return (t.reader, t.poster, check)
    }
  }

  /// D's knowledge service for a one-off command (no loop): A's text engine, the pack's describe.
  @BotActor
  public func knowledge(cfg: Config, paths: Paths, env: BotEnv, pack: PackDescription) -> BotKnowledge {
    BotKnowledge(
      ctx: KnowledgeContext(cfg: cfg, paths: paths, env: env, pack: pack, clock: clock, home: ownerHome(env)),
      text: roleRouter(cfg: cfg, paths: paths, env: env, pack: pack))
  }

  /// E's command parts (review-dry, site-build, site-publish): A's engine, pages and text engine, F's describe, the
  /// hook check (stage B, `--doc`, site-publish run behind it here too).
  public func reviewCommandParts(cfg: Config, paths: Paths, env: BotEnv, pack: PackDescription) -> ReviewCommandParts {
    let check = Self.hookCheck(gate: hookGate(cfg: cfg, paths: paths, env: env), boot: nil)
    let router = roleRouter(cfg: cfg, paths: paths, env: env, pack: pack, hookCheck: check)
    return ReviewCommandParts(
      engine: router, pages: Render.Pages(paths: paths, config: cfg, env: env, pack: pack), text: router, pack: pack, hookCheck: check)
  }
}

/// One guard gate's verdict (review S3): the boot check's log line and dashboard row, and `slackme-bot canary`.
public struct GateCheck: Sendable, Equatable {
  public enum Gate: String, Sendable {
    /// Review stage B, the Docs writer, the site publisher (S's HookCanary).
    case hook
    /// Connector posts (the connector canary).
    case post
  }
  public var gate: Gate
  /// nil: passed.
  public var problem: String?
  /// The claude version it passed on (its canary state); nil when it did not pass.
  public var version: String?
  public init(gate: Gate, problem: String?, version: String?) {
    self.gate = gate
    self.problem = problem
    self.version = version
  }
  public var passed: Bool { problem == nil }
  /// The dashboard row: "가드 확인(훅) · 통과 · 2.1.347" / "가드 확인(훅) · 실패 · <why>".
  public var label: String { gate == .hook ? "가드 확인(훅)" : "가드 확인(게시)" }
  public var value: String { problem.map { "실패 · \($0)" } ?? "통과 · \(version ?? "?")" }
}

/// What the boot self-check found (wave 2, review H2): any problem keeps every hook-dependent run from starting.
public final class BootGuardProblems: @unchecked Sendable {
  private let lock = NSLock()
  private var found: [String]?
  public init() {}
  /// nil until the self-check has run.
  public var problems: [String]? { lock.withLock { found } }
  func set(_ p: [String]) { lock.withLock { found = p } }
}

/// The self-check as the loop runs it at boot (shadow on any problem), remembering what it found for the hook check.
public struct RecordingGuardCheck: GuardSelfCheck {
  public let inner: any GuardSelfCheck
  public let box: BootGuardProblems
  public init(inner: any GuardSelfCheck, box: BootGuardProblems) {
    self.inner = inner
    self.box = box
  }
  public func problems() async -> [String] {
    let p = await inner.problems()
    box.set(p)
    return p
  }
}
