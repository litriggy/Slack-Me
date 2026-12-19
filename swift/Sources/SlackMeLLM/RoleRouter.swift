import SlackMeKit

/// A role the router will not run: not allowed in this build, no backend for it, or a missing guarantee. Never
/// retried on another backend (RoleEligibility: a refused role is refused, not run on Claude).
public struct RoleRefused: JSErrorConvertible, CustomStringConvertible, Equatable {
  public let role: ModelRole
  public let backend: BackendID
  public let reason: String
  public init(role: ModelRole, backend: BackendID, reason: String) {
    self.role = role
    self.backend = backend
    self.reason = reason
  }
  public var jsName: String { "Error" }
  public var jsMessage: String { "\(role.rawValue) 역할을 \(backend.rawValue)로 실행하지 않음: \(reason)" }
  public var description: String { jsMessage }
}

/// Role → backend (config `backends.roles`), on RoleEligibility: a role whose backend is not allowed in this build,
/// has no runner here, or lacks a capability `RoleEligibility.required(role, schema:)` asks for is REFUSED (throws
/// RoleRefused) — never run on another backend. Failure handling stays with the callers, as in TS (the scope gate fails
/// closed to off_topic, the router falls back to deep).
///
/// The runs it builds are runClaude's (claude.ts):
///   answer   the read tools on READ_SCOPES in the workspace (cwd), the pack's MCP when `packTools` (and the Skill
///            tool when config answerSkills is on AND the workspace has project skills), the request's effort, the
///            sandbox env, limit timeoutSec.
///   quick    (scope gate, router + ack) no tools, cwd <dataRoot>/.claude-home/empty, the sandbox env.
///   text     the same, + effort and the JSON schema (`--json-schema`, session memory) when given.
///   review   stage A → reviewA (agy, the legacy agyArgs path), B → reviewB, C → reviewVerify, through ReviewStages.
public struct RoleRouter: AnswerEngine, QuickEngine, TextEngine, ReviewEngine {
  public let config: Config
  public let paths: Paths
  public let env: BotEnv
  /// The pack's read-only MCP servers for answering runs (describe's `mcp`).
  public let mcp: MCPBundle
  /// The general backends this build has, by id (only claude: RoleEligibility.implementedBackends).
  public let backends: [BackendID: any LLMBackend]
  /// The review stage runner (ReviewStages); nil refuses every stage.
  public let stages: (any ReviewEngine)?

  // The composition root (SlackMeCore BotAssembly) builds one RoleRouter from the loaded config, Paths, BotEnv, the
  // pack's describe (mcp) and `ReviewStages(paths:env:config:stripEnv:guardBinary:hookCheck:)`, and hands it to C (answer,
  // quick), D (text) and E (review). As C's one QuickEngine it checks router AND scope (`quickEngine(for:)` per role).
  public init(
    config: Config, paths: Paths, env: BotEnv, mcp: MCPBundle = .empty, backends: [BackendID: any LLMBackend]? = nil,
    stages: (any ReviewEngine)? = nil
  ) {
    self.config = config
    self.paths = paths
    self.env = env
    self.mcp = mcp
    self.backends = backends ?? [.claude: ClaudeBackend(executable: ClaudeCLI.executable(config))]
    self.stages = stages
  }

  /// How the sandboxed claude authenticates (claude.ts childEnv: only these env vars cross into the sandbox).
  public var auth: AuthMode {
    if !(env["ANTHROPIC_API_KEY"] ?? "").isEmpty { return .apiKey }
    if !(env["CLAUDE_CODE_OAUTH_TOKEN"] ?? "").isEmpty { return .oauthToken }
    return .login
  }

  /// The backend for a role, or why not.
  public func backend(for role: ModelRole, schema: Bool = false) throws -> any LLMBackend {
    let id = config.backends.roles[role]
    guard RoleEligibility.isAllowed(id, for: role) else {
      throw RoleRefused(role: role, backend: id, reason: "이 빌드에서 허용되지 않음 (가능: \(RoleEligibility.allowed(role).map(\.rawValue).joined(separator: ", ")))")
    }
    guard let b = backends[id] else { throw RoleRefused(role: role, backend: id, reason: "이 빌드에 실행기가 없음") }
    try Self.check(role: role, backend: id, have: b.capabilities(auth), need: RoleEligibility.required(role, schema: schema))
    return b
  }

  static func check(role: ModelRole, backend: BackendID, have: Capabilities, need: Capabilities) throws {
    let missing = need.subtracting(have)
    guard missing.isEmpty else { throw RoleRefused(role: role, backend: backend, reason: "필요한 보장이 없음 (\(names(missing)))") }
  }

  static func names(_ c: Capabilities) -> String {
    let all: [(Capabilities, String)] = [
      (.toolless, "toolless"), (.promptOffArgv, "promptOffArgv"), (.readOnlyConfined, "readOnlyConfined"), (.networkOff, "networkOff"),
      (.perRunMCP, "perRunMCP"), (.guardHooks, "guardHooks"), (.noSavedSession, "noSavedSession"), (.structuredOutput, "structuredOutput"),
      (.systemPrompt, "systemPrompt"),
    ]
    return all.filter { c.contains($0.0) }.map(\.1).joined(separator: ", ")
  }

  var sandbox: ChildEnv { ChildEnv(ChildEnvs.bot(paths: paths, env: env)) }
  /// claude.ts runClaude: text tasks run in an empty dir.
  var emptyDir: String { JSPath.join(paths.sandboxHome, "empty") }

  // MARK: AnswerEngine

  public func answer(_ r: AnswerRequest) async throws -> ModelOutput {
    let b = try backend(for: .answer)
    return try await b.run(
      Invocation(
        system: r.system, prompt: r.prompt, model: r.model, effort: r.effort, timeout: .seconds(r.timeoutSec), cwd: paths.workspace,
        access: .readOnly(root: paths.workspace, scopes: ClaudeArgs.readScopes), mcp: r.packTools ? mcp : nil, env: sandbox,
        skills: r.packTools && config.answerSkills && ClaudeArgs.hasProjectSkills(workspace: paths.workspace)))
  }

  // MARK: QuickEngine

  /// The quick roles (router + ack, scope gate) as one engine: both must resolve to the same runnable backend.
  public func run(_ r: QuickRequest) async throws -> ModelOutput {
    let b = try backend(for: .router)
    let s = try backend(for: .scope)
    guard b.id == s.id else {
      throw RoleRefused(role: .scope, backend: s.id, reason: "router와 scope가 다른 모델이면 quickEngine(for:)을 따로 써야 함")
    }
    return try await quick(b, r)
  }

  /// One quick role on its own (router, or scope).
  public func quickEngine(for role: ModelRole) -> some QuickEngine { QuickRole(router: self, role: role) }

  struct QuickRole: QuickEngine {
    let router: RoleRouter
    let role: ModelRole
    func run(_ r: QuickRequest) async throws -> ModelOutput {
      guard role == .router || role == .scope else { throw RoleRefused(role: role, backend: router.config.backends.roles[role], reason: "quick 역할이 아님") }
      return try await router.quick(try router.backend(for: role), r)
    }
  }

  func quick(_ b: any LLMBackend, _ r: QuickRequest) async throws -> ModelOutput {
    try FS.mkdirp(emptyDir)
    return try await b.run(
      Invocation(system: r.system, prompt: r.prompt, model: r.model, timeout: .seconds(r.timeoutSec), cwd: emptyDir, access: .none, env: sandbox))
  }

  // MARK: TextEngine

  public func run(_ r: TextRequest) async throws -> ModelOutput {
    let b = try backend(for: .text, schema: r.schema != nil)
    return try await b.run(
      Invocation(
        system: r.system, prompt: r.prompt, model: r.model, effort: r.effort, timeout: .seconds(r.timeoutSec), cwd: emptyDir, access: .none,
        schema: r.schema, env: sandbox))
  }

  // MARK: ReviewEngine

  public static func role(_ stage: ReviewStage) -> ModelRole {
    switch stage {
    case .adversarial: .reviewA
    case .codeReview: .reviewB
    case .verify: .reviewVerify
    }
  }

  /// Which backend runs each stage in this build: stage A is agy's legacy call, B and C are claude.
  static func stageBackend(_ stage: ReviewStage) -> BackendID { stage == .adversarial ? .agy : .claude }

  public func run(_ r: ReviewStageRequest) async throws -> ModelOutput {
    let role = Self.role(r.stage)
    let id = config.backends.roles[role]
    guard RoleEligibility.isAllowed(id, for: role) else {
      throw RoleRefused(role: role, backend: id, reason: "이 빌드에서 허용되지 않음 (가능: \(RoleEligibility.allowed(role).map(\.rawValue).joined(separator: ", ")))")
    }
    guard id == Self.stageBackend(r.stage), let stages else { throw RoleRefused(role: role, backend: id, reason: "이 빌드에 실행기가 없음") }
    try Self.check(role: role, backend: id, have: ReviewStages.capabilities(r.stage), need: RoleEligibility.required(role, schema: false))
    return try await stages.run(r)
  }
}
