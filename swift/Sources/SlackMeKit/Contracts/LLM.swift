// Model backends (plan §3). Agent A implements the backends and the RoleRouter; everyone else asks a role engine.

public typealias BackendID = Config.BackendID
public typealias Effort = Config.Effort

/// The model roles. Which backend runs each is fixed by RoleEligibility (no config key).
public enum ModelRole: String, Sendable, CaseIterable {
  /// Answering from the repos (read-only tools + the pack's MCP).
  case answer
  /// The router + "on it" acknowledgement (quick).
  case router
  /// The scope gate (quick).
  case scope
  /// Text tasks: distill, extract, digest, diagram, session memory.
  case text
  /// Review stage A (adversarial, structured output).
  case reviewA
  /// Review stage B (/code-review).
  case reviewB
  /// Review stage C (verification).
  case reviewVerify
}

/// Which backend may run each role — decided HERE and nowhere else (owner, plan §10 answers 1 and 11).
///
///   permitted    the owner's rule, for good: answer, reviewB and reviewVerify are Claude ONLY, forever; text and the
///                quick roles (router, scope) may open to codex/agy once the read-confinement probes pass (§3 probes
///                2, 4, 10) as a separate, owner-approved change; reviewA is agy or codex.
///   implemented  what THIS build runs: Claude is the main model, so claude for every role it may take, plus agy for
///                reviewA through today's legacy call (agyArgs; stage A is skipped when agy is not installed).
///   allowed      implemented ∩ permitted: the config loader refuses any other value, and RoleRouter must refuse it
///                too. A role set to an unimplemented backend is refused — NEVER silently run on Claude.
public enum RoleEligibility {
  public static func permitted(_ role: ModelRole) -> [BackendID] {
    switch role {
    case .answer, .reviewB, .reviewVerify: [.claude]
    case .text, .router, .scope: [.claude, .codex, .agy]
    case .reviewA: [.agy, .codex]
    }
  }

  public static func implemented(_ role: ModelRole) -> [BackendID] {
    switch role {
    case .reviewA: [.agy]
    default: [.claude]
    }
  }

  /// What a role may be configured to in this build.
  public static func allowed(_ role: ModelRole) -> [BackendID] {
    implemented(role).filter { permitted(role).contains($0) }
  }

  public static func isAllowed(_ backend: BackendID, for role: ModelRole) -> Bool { allowed(role).contains(backend) }

  /// The backend that runs a role in this build: `allowed(role)` has exactly one.
  public static func backend(for role: ModelRole) -> BackendID { allowed(role)[0] }

  /// Backends this build has an LLMBackend implementation for (codex/agy as general backends: interface and
  /// `doctor` detection only; agy's review-stage-A call is the legacy path, not a general backend).
  public static let implementedBackends: [BackendID] = [.claude]

  /// What a backend must guarantee to take a role (default deny: RoleRouter refuses the role when any is missing).
  /// Text/quick roles need a tool-less run with the prompt off the command line (plan §3). Stage A and stage B put
  /// their prompt on argv today (agyArgs `-p <prompt>`, codeReviewArgs `-p /code-review …`), so they do not require
  /// .promptOffArgv; stage C sends it on stdin. Agent A may ADD requirements; removing one needs the owner.
  public static func required(_ role: ModelRole) -> Capabilities {
    switch role {
    case .text, .router, .scope: [.toolless, .promptOffArgv]
    case .answer: [.promptOffArgv, .readOnlyConfined, .networkOff, .perRunMCP, .noSavedSession, .systemPrompt]
    case .reviewA: [.structuredOutput]
    case .reviewB: [.readOnlyConfined, .networkOff, .noSavedSession, .guardHooks]
    case .reviewVerify: [.promptOffArgv, .readOnlyConfined, .networkOff, .noSavedSession, .systemPrompt]
    }
  }

  /// `required(role)` for a run that also has a JSON schema (TextRequest.schema): + .structuredOutput.
  public static func required(_ role: ModelRole, schema: Bool) -> Capabilities {
    schema ? required(role).union(.structuredOutput) : required(role)
  }
}

/// How a backend is authenticated on this install.
public enum AuthMode: String, Sendable, Equatable {
  /// An OAuth token (CLAUDE_CODE_OAUTH_TOKEN) with an isolated home.
  case oauthToken
  /// An API key (ANTHROPIC_API_KEY, GEMINI_API_KEY, …).
  case apiKey
  /// The CLI's own login (keychain / config dir).
  case login
  /// Not logged in.
  case none
}

/// What a backend can guarantee for one auth mode. RoleRouter refuses a role whose backend lacks a required one.
public struct Capabilities: OptionSet, Sendable, Hashable {
  public let rawValue: UInt32
  public init(rawValue: UInt32) { self.rawValue = rawValue }
  /// A run with no tools at all.
  public static let toolless = Capabilities(rawValue: 1 << 0)
  /// The prompt goes in on stdin, never argv.
  public static let promptOffArgv = Capabilities(rawValue: 1 << 1)
  /// File reads confined to the given root/scopes.
  public static let readOnlyConfined = Capabilities(rawValue: 1 << 2)
  /// No network tools.
  public static let networkOff = Capabilities(rawValue: 1 << 3)
  /// MCP servers given per run.
  public static let perRunMCP = Capabilities(rawValue: 1 << 4)
  /// PreToolUse guard hooks that block on failure.
  public static let guardHooks = Capabilities(rawValue: 1 << 5)
  /// The run leaves no saved session.
  public static let noSavedSession = Capabilities(rawValue: 1 << 6)
  /// Output validated against a JSON schema.
  public static let structuredOutput = Capabilities(rawValue: 1 << 7)
  /// A system prompt separate from the user prompt.
  public static let systemPrompt = Capabilities(rawValue: 1 << 8)
}

/// What one model run produced (claude -p json: result, total_cost_usd, duration_ms).
public struct ModelOutput: Sendable, Equatable {
  public var text: String
  public var costUsd: Double?
  public var durationMs: Double?
  /// The schema-checked object, when the run had a schema.
  public var structured: JSONValue?
  public var backend: BackendID?
  public var model: String?
  /// The finished child (diagnostics such as state/agy-last-failure.json); nil for fakes.
  public var raw: ProcessResult?
  public init(text: String, costUsd: Double? = nil, durationMs: Double? = nil, structured: JSONValue? = nil, backend: BackendID? = nil, model: String? = nil, raw: ProcessResult? = nil) {
    self.text = text
    self.costUsd = costUsd
    self.durationMs = durationMs
    self.structured = structured
    self.backend = backend
    self.model = model
    self.raw = raw
  }
}

/// What a run may read.
public enum Access: Sendable, Equatable {
  /// No file tools at all (text tasks).
  case none
  /// Read-only, path-scoped under `root` (claude.ts READ_SCOPES: ./repos/**, ./knowledge/**, ./AGENTS.md).
  case readOnly(root: String, scopes: [String])
  /// A PR review job dir (in/ + pr/).
  case jobDir(String)
}

/// A hook entry a run gets (claude --settings hooks). `onFailure: "block"` on every guard.
public struct HookSpec: Sendable, Equatable {
  public var event: String
  public var matcher: String
  public var command: String
  public var timeout: Int
  public var onFailure: String?
  public init(event: String = "PreToolUse", matcher: String, command: String, timeout: Int = 120, onFailure: String? = "block") {
    self.event = event
    self.matcher = matcher
    self.command = command
    self.timeout = timeout
    self.onFailure = onFailure
  }
}

/// The exact environment a child gets (nothing inherited).
public struct ChildEnv: Sendable, Equatable {
  public var vars: [String: String]
  public init(_ vars: [String: String] = [:]) { self.vars = vars }
}

/// One model run, backend-neutral (plan §3).
public struct Invocation: Sendable {
  public var system: String
  public var prompt: String
  public var model: String
  public var effort: Effort?
  public var timeout: Duration
  public var cwd: String
  public var access: Access
  public var mcp: MCPBundle?
  public var schema: JSONValue?
  public var hooks: [HookSpec]
  public var env: ChildEnv
  /// The project skills in cwd's .claude/skills may be used (claude: the Skill tool). Only answering runs with read
  /// access ask for it, only with config answerSkills on and skills in the workspace; every other run is as before.
  public var skills: Bool
  public init(
    system: String, prompt: String, model: String, effort: Effort? = nil, timeout: Duration, cwd: String, access: Access = .none,
    mcp: MCPBundle? = nil, schema: JSONValue? = nil, hooks: [HookSpec] = [], env: ChildEnv = ChildEnv(), skills: Bool = false
  ) {
    self.system = system
    self.prompt = prompt
    self.model = model
    self.effort = effort
    self.timeout = timeout
    self.cwd = cwd
    self.access = access
    self.mcp = mcp
    self.schema = schema
    self.hooks = hooks
    self.env = env
    self.skills = skills
  }
}

/// One model CLI (claude, codex, agy, gemini).
public protocol LLMBackend: Sendable {
  var id: BackendID { get }
  func capabilities(_ auth: AuthMode) -> Capabilities
  func run(_ inv: Invocation) async throws -> ModelOutput
}

// MARK: role engines (what the rest of the bot calls)

/// The answer run: read-only repo + knowledge, the pack's read-only MCP tools (core.ts → runClaude).
public struct AnswerRequest: Sendable, Equatable {
  public var prompt: String
  public var system: String
  public var model: String
  public var effort: Effort?
  public var timeoutSec: Int
  /// Also give the pack's read-only MCP servers (and the workspace's project skills, when it has any).
  public var packTools: Bool
  public init(prompt: String, system: String, model: String, effort: Effort? = nil, timeoutSec: Int, packTools: Bool = true) {
    self.prompt = prompt
    self.system = system
    self.model = model
    self.effort = effort
    self.timeoutSec = timeoutSec
    self.packTools = packTools
  }
}

public protocol AnswerEngine: Sendable {
  func answer(_ r: AnswerRequest) async throws -> ModelOutput
}

/// Scope gate, router + ack: no tools, 60 s, the prompt off argv.
public struct QuickRequest: Sendable, Equatable {
  public var prompt: String
  public var system: String
  public var model: String
  public var timeoutSec: Int
  public init(prompt: String, system: String, model: String, timeoutSec: Int = 60) {
    self.prompt = prompt
    self.system = system
    self.model = model
    self.timeoutSec = timeoutSec
  }
}

public protocol QuickEngine: Sendable {
  func run(_ r: QuickRequest) async throws -> ModelOutput
}

/// Text tasks: distill, extract, digest, diagram, session memory. No tools.
public struct TextRequest: Sendable, Equatable {
  public var prompt: String
  public var system: String
  public var model: String
  public var timeoutSec: Int
  public var effort: Effort?
  /// The reply must match this JSON schema (claude --json-schema; the object comes back in ModelOutput.structured).
  /// Session memory passes SessionRecord.jsonSchema. With a schema the backend must also have .structuredOutput.
  public var schema: JSONValue?
  public init(prompt: String, system: String, model: String, timeoutSec: Int, effort: Effort? = nil, schema: JSONValue? = nil) {
    self.prompt = prompt
    self.system = system
    self.model = model
    self.timeoutSec = timeoutSec
    self.effort = effort
    self.schema = schema
  }
}

public protocol TextEngine: Sendable {
  func run(_ r: TextRequest) async throws -> ModelOutput
}

/// The three PR review stages (review.ts). Agent A builds and runs each stage's argv behind ReviewEngine (SEAMS L3);
/// E builds the prompts and job dirs and parses the outputs. Pinned to today's TS:
///   adversarial  agyArgs (review.agyBin, expanded), the connector env, the prompt ON ARGV (-p), --print-timeout
///                <timeout>s, process timeout = timeout + 60 s, cwd <job>/in; skipped when agy is not installed.
///   codeReview   codeReviewArgs (`/code-review <level> <branch>` ON ARGV), the sandbox env, the review-bash guard hook,
///                cwd <job>/pr.
///   verify       verifyArgs: prompt on STDIN, system as --append-system-prompt, the sandbox env, NO hooks (verifyArgs
///                has no --settings), cwd <job>.
public enum ReviewStage: String, Sendable { case adversarial, codeReview, verify }

public struct ReviewStageRequest: Sendable, Equatable {
  public var stage: ReviewStage
  public var prompt: String
  public var system: String
  public var model: String
  public var effort: Effort?
  public var timeout: Duration
  /// The job dir (in/ + pr/); the run's cwd and read scope.
  public var jobDir: String
  /// Extra read dir (the PR-head checkout for stage A with agyFullCheckout).
  public var extraDirs: [String]
  public var schema: JSONValue?
  public var hooks: [HookSpec]
  /// The run's working directory: adversarial <job>/in, codeReview <job>/pr, verify <job>; nil = jobDir.
  public var cwd: String?
  public init(
    stage: ReviewStage, prompt: String, system: String = "", model: String, effort: Effort? = nil, timeout: Duration, jobDir: String,
    extraDirs: [String] = [], schema: JSONValue? = nil, hooks: [HookSpec] = [], cwd: String? = nil
  ) {
    self.stage = stage
    self.prompt = prompt
    self.system = system
    self.model = model
    self.effort = effort
    self.timeout = timeout
    self.jobDir = jobDir
    self.extraDirs = extraDirs
    self.schema = schema
    self.hooks = hooks
    self.cwd = cwd
  }
}

public protocol ReviewEngine: Sendable {
  func run(_ r: ReviewStageRequest) async throws -> ModelOutput
}
