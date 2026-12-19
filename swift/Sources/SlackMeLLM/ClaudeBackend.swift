import SlackMeKit

/// The claude CLI as an LLMBackend (claude.ts runClaude): ClaudeArgs on argv, the prompt on stdin, the run's cwd
/// created first, exactly the environment the Invocation carries (RoleRouter builds it with ChildEnvs.sandbox), SIGTERM
/// at the time limit. Outcomes, with runClaude's texts:
///   time limit          throws "claude timed out after <N>s"
///   cannot start        throws the ProcessError as is ("spawn claude ENOENT")
///   no JSON last line   throws "claude exited <code|null>: <(stderr || stdout).slice(0, 800)>"
///   is_error            throws "claude error: <String(result ?? subtype).slice(0, 500)>"
///   success             text String(result ?? ""), costUsd total_cost_usd, durationMs duration_ms, raw = the child
/// With a schema (Swift only, `--json-schema`): `structured` = structured_output; a success without one throws.
public struct ClaudeBackend: LLMBackend {
  public let id: BackendID = .claude
  /// ClaudeCLI.executable(cfg): backends.bins.claude, else "claude" on the child's PATH.
  public let executable: String
  public let registry: ChildRegistry?

  public init(executable: String = "claude", registry: ChildRegistry? = .shared) {
    self.executable = executable
    self.registry = registry
  }

  /// Every guarantee buildClaudeArgs gives, except hooks under an API key (--bare skips hooks). Not logged in: none.
  public func capabilities(_ auth: AuthMode) -> Capabilities {
    if auth == .none { return [] }
    var c: Capabilities = [.toolless, .promptOffArgv, .readOnlyConfined, .networkOff, .perRunMCP, .guardHooks, .noSavedSession, .structuredOutput, .systemPrompt]
    if auth == .apiKey { c.remove(.guardHooks) }
    return c
  }

  /// The argv `run` passes. A run here has no hooks (buildClaudeArgs has none) and no job dir (the review stages run
  /// through ReviewStages): asking for either throws instead of silently dropping it.
  public func arguments(_ inv: Invocation) throws -> [String] {
    guard inv.hooks.isEmpty else { throw BotError("claude: this run takes no hooks (buildClaudeArgs has none)") }
    let tools: [ClaudeArgs.Tool]
    let scopes: [String]
    switch inv.access {
    case .none:
      tools = []
      scopes = ClaudeArgs.readScopes
    case .readOnly(_, let s):
      tools = ClaudeArgs.readTools
      scopes = s
    case .jobDir:
      throw BotError("claude: a job-dir run goes through ReviewStages")
    }
    return ClaudeArgs.build(
      system: inv.system, model: inv.model, effort: inv.effort, tools: tools, scopes: scopes, mcp: inv.mcp,
      bare: !(inv.env.vars["ANTHROPIC_API_KEY"] ?? "").isEmpty, schema: inv.schema, skills: inv.skills)
  }

  public func run(_ inv: Invocation) async throws -> ModelOutput {
    let args = try arguments(inv)
    try FS.mkdirp(inv.cwd)
    let spec = ProcessSpec(
      executable, args, environment: inv.env.vars, cwd: inv.cwd, stdin: Array(inv.prompt.utf8), timeout: inv.timeout, registry: registry)
    let r = try await ProcessRunner.run(spec)
    if r.timedOut { throw BotError("claude timed out after \(LLM.seconds(inv.timeout))s") }
    return try Self.output(r, schema: inv.schema != nil, model: inv.model)
  }

  /// runClaude's 'close' handler on a finished child.
  static func output(_ r: ProcessResult, schema: Bool, model: String) throws -> ModelOutput {
    // TS: JSON.parse of the last line; `j.is_error` on a JSON null throws, which lands in the same catch.
    guard let j = ClaudeResultLine.last(in: r.stdoutText), !j.value.isNull else {
      let err = r.stderrText
      throw BotError("claude exited \(r.exitCode.map { "\($0)" } ?? "null"): \(jsSlice(err.isEmpty ? r.stdoutText : err, 0, 800))")
    }
    if j.isError { throw BotError("claude error: \(jsSlice(j.resultOrSubtype, 0, 500))") }
    let structured = j.structured.present  // never `{ $0.isNull ? nil : $0 }`: that gives .null back (JSCompat)
    if schema && structured == nil { throw BotError("claude: no structured_output for --json-schema") }
    return ModelOutput(text: j.result, costUsd: j.costUsd, durationMs: j.durationMs, structured: structured, backend: .claude, model: model, raw: r)
  }
}
