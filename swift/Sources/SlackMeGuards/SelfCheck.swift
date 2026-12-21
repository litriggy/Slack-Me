// Boot self-check (hookcmd.ts selfCheckGuards) and the plan §4 / SEAMS L5 claude version gate with its canary.
//
// selfCheckGuards: each guard must block what it must block (exit 2) and pass what it must pass (exit 0), run the way
// Claude Code runs it (a shell, the event JSON on stdin) with the env it really gets, and the installed Claude Code
// must be new enough to honour `onFailure: "block"`. Any problem → the bot stays in shadow (C, at boot).
//
// The canary (§4, §10.9): a future claude could make `-p` bare by default and silently skip --settings hooks. Once per
// new claude version, a connector run with SEND_GUARD_VERIFY=1 must make the send guard log MATCH (the guard always
// blocks in verify mode, so nothing is sent). The last version it passed on is state/guard-canary.json. At boot a
// failed canary is a self-check problem (shadow for the run, TS parity); before every LIVE post the connector poster
// asks ClaudeVersionGate, which posts only on the canary-passed version and re-runs the canary (serialised, at most
// every 30 min per version after a failure) when claude changed underneath the running bot. When the gate knows the
// claude as a file (the connector canary tells it), it checks that one file — its real path, its version, the canary
// run with it — and hands it to the post, which starts exactly that file (an update in between cannot swap it).
// Two gates share this type (REVIEW-W2 H2), each with its own canary and state file: the connector gate (posts,
// state/guard-canary.json) and the hook gate (HookCanary: review stage B, Docs, site; state/hook-canary.json).
import Darwin
import SlackMeKit

/// Runs one canary against the installed claude. nil = passed, else why not (Korean, short).
public protocol GuardCanary: Sendable {
  func run() async -> String?
  /// The canary with exactly `executable` (the file the gate checked). Default: `run()`.
  func run(executable: String) async -> String?
}

extension GuardCanary {
  public func run(executable: String) async -> String? { await run() }
}

/// The claude the guarded runs start, as a file: `resolve` finds it as those runs would (their PATH, symlinks resolved;
/// nil = not there) and `versionText` is `--version` of exactly that file.
public protocol ClaudeExecutable: Sendable {
  func resolve() -> String?
  func versionText(executable: String) async -> String?
}

/// state/guard-canary.json `{"version":"2.1.346","passedAt":<ms>}`: the last claude version the canary passed on (the
/// hook gate keeps its own, state/hook-canary.json).
public struct GuardCanaryState: Sendable {
  public static let name = "guard-canary.json"
  public static func file(stateDir: String) -> String { JSPath.join(stateDir, name) }
  private let store: JsonStore

  public init(stateDir: String, name: String = GuardCanaryState.name) { store = JsonStore(name, dir: stateDir) { .object([:]) } }

  public var passedVersion: String? { store.read()["version"]?.stringValue }

  public func recordPass(version: String, atMs: Int) throws {
    try store.write(["version": .string(version), "passedAt": .number(Double(atMs))])
  }
}

/// SEAMS L5: may the connector poster post LIVE now? nil = yes; else the reason it must not (the post's outcome is
/// then shadow). An actor: concurrent posts share one canary run per version.
public actor ClaudeVersionGate {
  /// After a failed canary, the same version is not retried for this long (each try is a model run).
  public static let retryAfterMs = 30 * 60_000

  private let state: GuardCanaryState
  private let clock: any Clock
  private let versionText: @Sendable () async -> String?
  private let canary: (any GuardCanary)?
  /// The claude as a file, when the canary knows it (ConnectorCanary does): then exactly that file is checked.
  private let binary: (any ClaudeExecutable)?
  private var inFlight: [String: Task<String?, Never>] = [:]
  private var failedAt: [String: Int] = [:]

  /// `versionText` = `claude --version` of the executable the posts use (ClaudeVersion.text); `canary` nil = the
  /// canary cannot run here (then only an already-passed version may post). A canary that is also a ClaudeExecutable
  /// makes the gate check that file instead of the name: `verify()` then hands it out for the post to start.
  /// `stateName`: the file under `stateDir` that keeps the last version this gate's canary passed on.
  public init(
    stateDir: String, stateName: String = GuardCanaryState.name, clock: any Clock = SystemClock(), versionText: @escaping @Sendable () async -> String?,
    canary: (any GuardCanary)?
  ) {
    state = GuardCanaryState(stateDir: stateDir, name: stateName)
    self.clock = clock
    self.versionText = versionText
    self.canary = canary
    binary = canary as? any ClaudeExecutable
  }

  /// What `verify()` found.
  public struct Verdict: Sendable, Equatable {
    /// The real path of the claude that was checked: start exactly this file. nil when the gate checks by name only.
    public var executable: String?
    /// nil = guarded runs may go ahead; else why not.
    public var problem: String?
    public init(executable: String?, problem: String?) {
      self.executable = executable
      self.problem = problem
    }
  }

  /// `verify().problem`.
  public func check() async -> String? { await verify().problem }

  /// The check, with the file it was made on (resolved once, here).
  public func verify() async -> Verdict {
    var exe: String?
    if let binary {
      guard let e = binary.resolve() else { return Verdict(executable: nil, problem: "claude 실행 파일을 찾지 못함 (가드 canary 확인 불가)") }
      exe = e
    }
    let text: String?
    if let binary, let exe { text = await binary.versionText(executable: exe) } else { text = await versionText() }
    func no(_ why: String) -> Verdict { Verdict(executable: exe, problem: why) }
    guard let parsed = ClaudeVersion.parse(text) else { return no("claude 버전을 읽지 못함 (가드 canary 확인 불가)") }
    let v = ClaudeVersion.join(parsed)
    if !ClaudeVersion.atLeast(parsed, ClaudeVersion.minimum) {
      return no("claude \(v)는 가드의 onFailure:block을 모름 (\(ClaudeVersion.minimumText) 이상 필요)")
    }
    if let passed = state.passedVersion, jsStrictEquals(passed, v) { return Verdict(executable: exe, problem: nil) }
    guard let canary else { return no("claude \(v): 가드 canary를 아직 통과하지 않음 (마지막 통과: \(state.passedVersion ?? "없음"))") }
    if let at = failedAt[v], clock.nowMs() - at < ClaudeVersionGate.retryAfterMs {
      return no("claude \(v): 가드 canary 실패 (30분 뒤 다시 시도)")
    }
    let file = exe
    let task = inFlight[v] ?? Task { if let file { await canary.run(executable: file) } else { await canary.run() } }
    inFlight[v] = task
    let why = await task.value
    inFlight[v] = nil
    if let why {
      failedAt[v] = clock.nowMs()
      return no("claude \(v): 가드 canary 실패 (\(why))")
    }
    failedAt[v] = nil
    do {
      try state.recordPass(version: v, atMs: clock.nowMs())
    } catch {
      return no("claude \(v): 가드 canary 상태를 저장하지 못함 (\(jsMessage(error)))")
    }
    return Verdict(executable: exe, problem: nil)
  }
}

/// One canary run at a time per lock file (state/guard-canary.lock, state/hook-canary.lock): flock — two opens conflict
/// even in one process, so it covers every gate instance and every process — taken without blocking a thread.
public final class CanaryLock: Sendable {
  private let fd: Int32

  private init(fd: Int32) { self.fd = fd }

  /// nil: no lock within `wait` (or the file cannot be opened).
  public static func acquire(_ file: String, wait: Duration) async -> CanaryLock? {
    let fd = open(file, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    if fd < 0 { return nil }
    let deadline = ContinuousClock.now + wait
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
      if ContinuousClock.now >= deadline || Task.isCancelled {
        close(fd)
        return nil
      }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return CanaryLock(fd: fd)
  }

  public func release() {
    flock(fd, LOCK_UN)
    close(fd)
  }
}

/// hookcmd.ts selfCheckGuards, plus the canary (when a gate is given: the connector transport).
public struct GuardSelfChecker: GuardSelfCheck {
  public let paths: Paths
  public let env: BotEnv
  /// slackme-guard (HookCommand.binary(besides: the bot's executable)).
  public let guardBinary: String
  /// The pack's stripEnv fragments (the connector env the send guard really runs with).
  public let stripEnv: [String]
  public let versionText: @Sendable () async -> String?
  public let gate: ClaudeVersionGate?
  /// Checks the review-bash guard too. Only a PR review runs it, and a review runs only for a repo in review.repos, so
  /// the bot checks it when that list is not empty (otherwise a guard no run uses could put the whole bot in shadow).
  /// Defaults to on: fail closed.
  public let reviewBash: Bool

  public init(
    paths: Paths, env: BotEnv, guardBinary: String, stripEnv: [String] = [], versionText: @escaping @Sendable () async -> String?,
    gate: ClaudeVersionGate?, reviewBash: Bool = true
  ) {
    self.paths = paths
    self.env = env
    self.guardBinary = guardBinary
    self.stripEnv = stripEnv
    self.versionText = versionText
    self.gate = gate
    self.reviewBash = reviewBash
  }

  /// Run a hook command as Claude Code does (a shell, the event JSON on stdin) → its exit code (-1: killed/timeout).
  public static func runHook(_ command: String, event: JSONValue, env: [String: String], timeout: Duration = .seconds(30)) async -> Int32 {
    let spec = ProcessSpec("/bin/sh", ["-c", command], environment: env, stdin: Array(JSONWriter.stringify(event).utf8), timeout: timeout)
    guard let r = try? await ProcessRunner.run(spec) else { return -1 }
    return r.codeOrMinusOne
  }

  public func problems() async -> [String] {
    var problems: [String] = []
    func expect(_ what: String, _ got: Int32, _ want: Int32) {
      if got != want { problems.append("\(what): 종료 코드 \(got) (기대 \(want))") }
    }
    let connector = ChildEnvs.connector(env: env, stripEnv: stripEnv)
    let send = HookCommand.guardCommand(.send, binary: guardBinary, dataRoot: paths.dataRoot)
    expect("send-guard 읽기 허용", await Self.runHook(send, event: ["tool_name": "mcp__claude_ai_Slack__slack_read_channel", "tool_input": [:]], env: connector), 0)
    expect(
      "send-guard 전송 차단",
      await Self.runHook(
        send, event: ["tool_name": "mcp__claude_ai_Slack__slack_send_message", "tool_input": ["channel_id": "U000SELFCHECK", "message": "self-check"]],
        env: connector), 2)
    expect(
      "send-guard 반응 차단",
      await Self.runHook(
        send,
        event: [
          "tool_name": "mcp__claude_ai_Slack__slack_add_reaction",
          "tool_input": ["channel_id": "U000SELFCHECK", "message_ts": "1700000000.000100", "emoji": .string(BotReaction.emoji)],
        ], env: connector), 2)
    if reviewBash {
      let bash = HookCommand.guardCommand(.reviewBash, binary: guardBinary, dataRoot: paths.dataRoot)
      let sandbox = ChildEnvs.bot(paths: paths, env: env)  // the env the review run (and so its hook) really has
      expect("review-bash-guard 읽기 허용", await Self.runHook(bash, event: ["tool_name": "Bash", "tool_input": ["command": "git log -1"]], env: sandbox), 0)
      expect("review-bash-guard 차단", await Self.runHook(bash, event: ["tool_name": "Bash", "tool_input": ["command": "rm -rf /"]], env: sandbox), 2)
    }
    let missing = HookCommand.shq(JSPath.join(JSPath.dirname(guardBinary), "no such guard")) + " || exit 2"
    expect("가드가 못 뜰 때 차단", await Self.runHook(missing, event: [:], env: connector), 2)
    let min = ClaudeVersion.minimumText
    guard let v = ClaudeVersion.parse(await versionText()) else {
      problems.append("claude 버전을 읽지 못함 (가드의 onFailure:block에 \(min) 이상 필요)")
      return problems
    }
    if !ClaudeVersion.atLeast(v, ClaudeVersion.minimum) {
      problems.append("claude \(ClaudeVersion.join(v))는 가드의 onFailure:block을 모름 (\(min) 이상 필요)")
    }
    // The canary costs a model run: only when everything else passed (otherwise the bot is in shadow anyway).
    if problems.isEmpty, let gate, let why = await gate.check() { problems.append(why) }
    return problems
  }
}
