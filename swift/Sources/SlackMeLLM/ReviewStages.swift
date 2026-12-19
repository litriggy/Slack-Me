import SlackMeKit

/// The ReviewEngine for the three PR review stages (SEAMS L3), exactly as `ReviewStage`'s doc pins today's TS:
///
///   adversarial  expandHome(review.agyBin) with ReviewArgs.agy (the prompt on argv, `--print-timeout <timeout>s`,
///                `--add-dir <extraDirs[0]>`), the connector env (+ the pack's stripEnv), cwd <job>/in, no stdin,
///                process limit = timeout + 60 s. No hooks.
///   codeReview   ClaudeCLI.executable with ReviewArgs.codeReview (the prompt on argv) and ALWAYS the review-bash guard
///                built here from HookCommand (`request.hooks` may repeat it; any other hook is refused), the sandbox
///                env, cwd <job>/pr, no stdin, limit = timeout.
///   verify       ClaudeCLI.executable with ReviewArgs.verify (`request.system` as --append-system-prompt), the prompt
///                on STDIN, the sandbox env, cwd <job>, limit = timeout. No hooks.
/// cwd = `request.cwd ?? request.jobDir`. `request.effort` is not used (no stage argv has --effort).
///
/// What comes back (E parses it, review.ts style). A finished child NEVER throws here — not on a non-zero exit, a time
/// limit, `is_error` or output that is not JSON: `raw` is always the child (review.ts exec's `{code: code ?? -1,
/// stdout, stderr}` = `raw.codeOrMinusOne`, `raw.stdoutText`, `raw.stderrText`; the time limit is SIGTERM, then
/// SIGKILL 5 s later), and from the last stdout line parsed as JSON (review.ts lastJson; nil when it does not parse):
///   claude stages  text = String(result ?? ""), costUsd, durationMs, structured = structured_output, backend .claude
///   agy stage      text = String(response ?? ""), structured = structured_output, backend .agy
/// so "code-review <code>: …", "is_error", "결과가 비어 있음", `status !== "SUCCESS"` and agy-last-failure.json stay E's.
/// Throws only when the child cannot start: "<cmd> 실행 실패: <spawn error>" (review.ts exec), or for a request the
/// stage cannot carry (a hook on A or C, a foreign hook on B, extra dirs on B or C, more than one on A).
public struct ReviewStages: ReviewEngine {
  public let paths: Paths
  public let env: BotEnv
  public let config: Config
  /// The pack's describe `stripEnv` (connector env fragments).
  public let stripEnv: [String]
  /// slackme-guard (HookCommand.binary(besides: the running executable)).
  public let guardBinary: String
  public let registry: ChildRegistry?
  /// Wave 2 (review H2): stage B relies on its review-bash hook, so it starts only when the hook gate (its canary proves
  /// this claude runs --settings hooks) and the boot self-check clear it, and then exactly the claude file the canary
  /// checked. nil = no check (tests).
  public let hookCheck: (@Sendable () async -> HookClearance)?

  // The composition root (SlackMeCore BotAssembly) passes the pack's stripEnv, the one slackme-guard path and the hook
  // gate's check.
  public init(
    paths: Paths, env: BotEnv, config: Config, stripEnv: [String] = [], guardBinary: String, registry: ChildRegistry? = .shared,
    hookCheck: (@Sendable () async -> HookClearance)? = nil
  ) {
    self.paths = paths
    self.env = env
    self.config = config
    self.stripEnv = stripEnv
    self.guardBinary = guardBinary
    self.registry = registry
    self.hookCheck = hookCheck
  }

  /// review.ts codeReviewArgs's hook: `guardHook(HOOKS.reviewBash)` on Bash.
  public var reviewBashGuard: HookSpec {
    HookCommand.guardHook(.reviewBash, matcher: "Bash", binary: guardBinary, dataRoot: paths.dataRoot)
  }

  /// What each stage's runner guarantees (RoleRouter checks RoleEligibility.required against it).
  public static func capabilities(_ stage: ReviewStage) -> Capabilities {
    switch stage {
    case .adversarial: [.structuredOutput]
    case .codeReview: [.readOnlyConfined, .networkOff, .noSavedSession, .guardHooks]
    case .verify: [.promptOffArgv, .readOnlyConfined, .networkOff, .noSavedSession, .systemPrompt]
    }
  }

  /// The process a stage runs.
  /// `claude`: the file stage B starts (the hook gate's checked claude); nil = ClaudeCLI.executable.
  public func spec(_ r: ReviewStageRequest, claude: String? = nil) throws -> ProcessSpec {
    let cwd = r.cwd ?? r.jobDir
    switch r.stage {
    case .adversarial:
      guard r.hooks.isEmpty else { throw BotError("review stage A (agy) takes no hooks") }
      guard r.extraDirs.count <= 1 else { throw BotError("review stage A takes one extra dir (--add-dir)") }
      let args = ReviewArgs.agy(
        prompt: r.prompt, model: r.model, timeoutSec: LLM.seconds(r.timeout), addDir: r.extraDirs.first,
        schema: r.schema.map { JSONWriter.stringify($0) } ?? ReviewArgs.agySchema)
      return ProcessSpec(
        expandHome(config.review.agyBin), args, environment: ChildEnvs.connector(env: env, stripEnv: stripEnv), cwd: cwd, stdin: [],
        timeout: r.timeout + .seconds(60), registry: registry)
    case .codeReview:
      guard r.extraDirs.isEmpty else { throw BotError("review stage B takes no extra dirs") }
      guard r.hooks.allSatisfy({ HookCommand.parse($0.command)?.sub == .reviewBash }) else {
        throw BotError("review stage B carries only the review-bash guard")
      }
      let args = ReviewArgs.codeReview(prompt: r.prompt, model: r.model, settings: HookCommand.settingsJSON([reviewBashGuard]))
      return ProcessSpec(
        claude ?? ClaudeCLI.executable(config), args, environment: ChildEnvs.bot(paths: paths, env: env), cwd: cwd, stdin: [], timeout: r.timeout,
        registry: registry)
    case .verify:
      guard r.hooks.isEmpty else { throw BotError("review stage C takes no hooks (verifyArgs has no --settings)") }
      guard r.extraDirs.isEmpty else { throw BotError("review stage C takes no extra dirs") }
      return ProcessSpec(
        ClaudeCLI.executable(config), ReviewArgs.verify(model: r.model, system: r.system), environment: ChildEnvs.bot(paths: paths, env: env),
        cwd: cwd, stdin: Array(r.prompt.utf8), timeout: r.timeout, registry: registry)
    }
  }

  public func run(_ r: ReviewStageRequest) async throws -> ModelOutput {
    var claude: String?
    if r.stage == .codeReview, let hookCheck {
      let c = await hookCheck()
      if let why = c.problem { throw BotError("리뷰 B 단계를 시작하지 않음 — 가드 훅을 믿을 수 없음: \(why)") }
      claude = c.executable
    }
    let spec = try spec(r, claude: claude)
    let result: ProcessResult
    do {
      result = try await ProcessRunner.run(spec)
    } catch let e as ProcessError {
      throw BotError("\(spec.executable) 실행 실패: \(e.message)")
    }
    let j = ClaudeResultLine.last(in: result.stdoutText)
    let structured = j?.value["structured_output"].present
    if r.stage == .adversarial {
      let response = j?.value["response"].flatMap { $0.isNull ? nil : jsToString($0) }
      return ModelOutput(text: response ?? "", structured: structured, backend: .agy, model: r.model, raw: result)
    }
    return ModelOutput(text: j?.result ?? "", costUsd: j?.costUsd, durationMs: j?.durationMs, structured: structured, backend: .claude, model: r.model, raw: result)
  }
}
