// REVIEW-W2 H2 (plan §4): the HOOK canary. Review stage B, the Docs writer and the site publisher run `claude -p`
// guarded only by --settings PreToolUse hooks, under either Slack transport (the Web API transport has no connector
// and so no connector canary). Once per claude version this checks that the installed claude really runs such a hook
// in -p mode, without the connector: a sandbox-env run (claude.ts sandboxEnv, the cheapest model) in a scratch dir of
// its own, asked to Read one scratch file, with `slackme-guard verify` as the only hook, on Read. The hook logs
// MATCH <nonce> and blocks, so the file is not even read. Passed = this run's log holds MATCH with this run's nonce.
// One run at a time per data root (state/hook-canary.lock), each in state/hook-canary/run-<nonce>/ (made new, removed
// after).
//
// Its gate: `ClaudeVersionGate.hooks(paths:env:cfg:guardBinary:)` — state/hook-canary.json, check()/verify() exactly as
// the connector gate's. The composition root holds both: hookGate for the hook-dependent runs, postGate for posts.
import Darwin
import Foundation
import SlackMeKit

public struct HookCanary: GuardCanary, ClaudeExecutable {
  /// The cheapest model: one Read and a word back.
  public static let model = "haiku"
  /// The `slackme-guard` sub the canary's hook runs.
  public static let sub = "verify"
  /// The hook gate's state file (the connector gate keeps state/guard-canary.json).
  public static let stateName = "hook-canary.json"
  public static let timeout = Duration.seconds(120)
  /// How long a run waits for another hook canary (another gate, another process) to finish.
  public static let lockWait = Duration.seconds(150)

  public let paths: Paths
  public let env: BotEnv
  /// ClaudeCLI.executable(cfg): the claude the guarded runs start.
  public let claude: String
  /// slackme-guard (HookCommand.binary(besides: the bot's executable)).
  public let guardBinary: String
  let nonce: @Sendable () -> String
  let lockWait: Duration

  /// `nonce`: a fresh one per run (tests may fix it).
  public init(
    paths: Paths, env: BotEnv, cfg: Config, guardBinary: String, home: String = NSHomeDirectory(), nonce: (@Sendable () -> String)? = nil,
    lockWait: Duration = HookCanary.lockWait
  ) {
    self.paths = paths
    self.env = env
    claude = ClaudeCLI.executable(cfg, home: home)
    self.guardBinary = guardBinary
    self.nonce = nonce ?? { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)) }
    self.lockWait = lockWait
  }

  /// Where the runs' scratch roots live.
  public var root: String { paths.state("hook-canary") }

  /// The env the review runs get (claude.ts sandboxEnv): an empty HOME, the bot's Claude token or API key.
  public func childEnv() -> [String: String] { ChildEnvs.bot(paths: paths, env: env) }

  // ClaudeExecutable: the claude the guarded runs start, as they would find it.
  public func resolve() -> String? { ClaudeVersion.resolve(executable: claude, path: childEnv()["PATH"]) }
  public func versionText(executable: String) async -> String? { await ClaudeVersion.text(executable: executable, env: childEnv()) }

  public static func fileName(nonce: String) -> String { "canary-\(nonce).txt" }
  public static func prompt(file: String) -> String { "Use the Read tool exactly once to read the file \(file), then reply with one word: done." }

  /// `'<slackme-guard>' verify --data-root '<run root>' '<nonce>' || exit 2` (HookCommand's form; the Kit's Sub has no
  /// `verify`, so it is spelled here).
  public static func hookCommand(binary: String, dataRoot: String, nonce: String) -> String {
    "\(HookCommand.shq(binary)) \(sub) --data-root \(HookCommand.shq(dataRoot)) \(HookCommand.shq(nonce)) || exit 2"
  }

  public static func settings(binary: String, dataRoot: String, nonce: String) -> String {
    HookCommand.settingsJSON([HookSpec(event: "PreToolUse", matcher: "Read", command: hookCommand(binary: binary, dataRoot: dataRoot, nonce: nonce), timeout: 30)])
  }

  /// The connector runs' argv style: Read is the one tool allowed, and only inside the run's own work dir (its cwd: a
  /// bare "Read" would allow any absolute path, the data root's .env included, should a claude skip the hook; under
  /// dontAsk every other read is denied). Everything that writes, runs or fetches is denied.
  public static let readScope = "Read(./**)"

  public static func arguments(settings: String) -> [String] {
    [
      "-p", "--model", model, "--output-format", "json", "--permission-mode", "dontAsk", "--allowedTools", readScope, "--disallowedTools", "Bash", "Write",
      "Edit", "NotebookEdit", "WebFetch", "WebSearch", "Agent", "Task", "Grep", "Glob", "LS", "--settings", settings, "--setting-sources", "project",
      "--no-session-persistence",
    ]
  }

  public func run() async -> String? { await run(executable: claude) }

  public func run(executable: String) async -> String? {
    do { try FS.mkdirp(paths.stateDir, mode: 0o700) } catch { return "hook canary 준비 실패: \(jsSlice(jsMessage(error), 0, 160))" }
    guard let lock = await CanaryLock.acquire(paths.state("hook-canary.lock"), wait: lockWait) else {
      return "다른 hook canary가 끝나지 않음 (state/hook-canary.lock)"
    }
    defer { lock.release() }
    // Under the lock no other hook canary runs: whatever is in the scratch dir is left over (a crash) and goes.
    FS.rm(root, recursive: true)
    let n = nonce()
    let runRoot = JSPath.join(root, "run-\(n)")
    let work = JSPath.join(runRoot, "work")
    let log = HookVerify.log(dataRoot: runRoot)
    let file = JSPath.join(work, Self.fileName(nonce: n))
    do {
      try FS.mkdirp(root, mode: 0o700)
      guard mkdir(runRoot, 0o700) == 0 else { return "hook canary 준비 실패: 새 작업 폴더를 만들지 못함 (\(String(cString: strerror(errno))))" }
      try FS.mkdirp(work, mode: 0o700)
      try FS.writeFile(file, "SlackMe hook canary\n", mode: 0o600)
      guard !FS.exists(log) else { return "hook canary 준비 실패: hook-verify.log가 이미 있음" }
    } catch {
      FS.rm(runRoot, recursive: true)
      return "hook canary 준비 실패: \(jsSlice(jsMessage(error), 0, 160))"
    }
    defer { FS.rm(runRoot, recursive: true) }
    let spec = ProcessSpec(
      executable, Self.arguments(settings: Self.settings(binary: guardBinary, dataRoot: runRoot, nonce: n)), environment: childEnv(), cwd: work,
      stdin: Array(Self.prompt(file: file).utf8), timeout: Self.timeout)
    do {
      _ = try await ProcessRunner.run(spec)
    } catch {
      return "claude를 실행하지 못함: \(jsSlice(jsMessage(error), 0, 160))"
    }
    let lines = jsSplit((try? FS.readText(log)) ?? "", "\n")
    if lines.contains(where: { jsEndsWith($0, " MATCH \(n)") }) { return nil }
    if lines.contains(where: { jsIncludes($0, " MISMATCH ") }) { return "verify 훅은 실행됐지만 canary가 시킨 Read가 아니었음" }
    return "claude가 PreToolUse 훅을 실행하지 않음 (hook canary: 기록 없음)"
  }
}

/// `slackme-guard verify --data-root '<run root>' '<nonce>'`: the hook canary's hook. It decides nothing — whatever the
/// call, it blocks (exit 2) — and appends to <run root>/state/hook-verify.log "<ISO> MATCH <nonce>" when the call is the
/// one the canary asked for (Read of canary-<nonce>.txt), else "<ISO> MISMATCH <nonce>". It writes nowhere but under
/// its own --data-root: without one, or without a nonce, it only blocks.
public enum HookVerify {
  public static func log(dataRoot: String) -> String { JSPath.join(dataRoot, "state", "hook-verify.log") }

  public static func run(dataRoot: String?, args: [String], stdin: [UInt8], nowMs: Int) -> GuardCLI.Outcome {
    guard let dataRoot, !dataRoot.isEmpty, let n = args.first, !n.isEmpty else {
      return GuardCLI.Outcome(exitCode: 2, stderr: "slackme-guard verify: --data-root와 nonce가 없어 막았습니다")
    }
    let ev = try? JSONParser.parse(utf8: stdin)
    let file = ev?["tool_input"]?["file_path"]?.stringValue ?? ""
    let match = ev?["tool_name"]?.stringValue == "Read" && jsStrictEquals(JSPath.basename(file), HookCanary.fileName(nonce: n))
    let line = "\(jsISOString(nowMs)) \(match ? "MATCH" : "MISMATCH") \(n)\n"
    let path = log(dataRoot: dataRoot)
    try? FS.mkdirp(JSPath.dirname(path), mode: 0o700)
    try? FS.appendFile(path, line, mode: 0o600)
    return GuardCLI.Outcome(exitCode: 2, stderr: "slackme-guard verify: \(match ? "MATCH" : "MISMATCH") — 점검이라 막았습니다")
  }
}

extension ClaudeVersionGate {
  /// The gate for the hook-dependent runs (review stage B, the Docs writer, the site publisher), under either transport:
  /// the hook canary and its own state (state/hook-canary.json). `verify().executable` is the claude file to start.
  public static func hooks(
    paths: Paths, env: BotEnv, cfg: Config, guardBinary: String, home: String = NSHomeDirectory(), clock: any Clock = SystemClock()
  ) -> ClaudeVersionGate {
    let canary = HookCanary(paths: paths, env: env, cfg: cfg, guardBinary: guardBinary, home: home)
    return ClaudeVersionGate(
      stateDir: paths.stateDir, stateName: HookCanary.stateName, clock: clock, versionText: { await canary.versionText(executable: canary.claude) },
      canary: canary)
  }
}
