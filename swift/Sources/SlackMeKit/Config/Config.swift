import Foundation

/// config/slackme.json, parsed exactly as config.ts `loadConfig` does (zod schema, defaults, validation messages, the
/// allowlist filtering), plus the Swift-only top-level keys `backends`, `sessionMemory`, `hub`, `mcpServers`,
/// `answerSkills` and `rex` (TS keeps them as unknown keys).
///
/// `json` is what TS `loadConfig()` returns, byte for byte when stringified: known blocks in schema order with
/// defaults, unknown nested keys dropped, unknown TOP-LEVEL keys (pack blocks, backends) kept as given.
/// Mutable on purpose (tests change fields as TS tests do); `json` is re-derived from the typed fields.
public struct Config: Sendable {
  public enum Pronoun: String, Sendable, CaseIterable { case he, she, they }
  public enum Effort: String, Sendable, CaseIterable { case low, medium, high, xhigh, max }
  public enum CodeReviewLevel: String, Sendable, CaseIterable { case low, medium, high, xhigh }
  public enum PostMode: String, Sendable, CaseIterable { case live, shadow }

  /// Who the bot speaks as (empty name → APPROVER_NAME, else "the owner": Persona.principal).
  public struct Principal: Sendable, Equatable {
    public var name: String
    public var role: String
    public var roleShort: String
    public var pronoun: Pronoun
    public var patterns: [String]
    public init(name: String = "", role: String = "", roleShort: String = "", pronoun: Pronoun = .they, patterns: [String] = []) {
      self.name = name
      self.role = role
      self.roleShort = roleShort
      self.pronoun = pronoun
      self.patterns = patterns
    }
  }

  public struct Slack: Sendable, Equatable { public var workspaceUrl: String }
  public struct Watcher: Sendable, Equatable { public var enabled: Bool }
  public struct PersonaSettings: Sendable, Equatable { public var learnVoice: Bool }
  public struct Scope: Sendable, Equatable {
    public var refusal: String
    public var offTopicRefusal: String
    public init(refusal: String, offTopicRefusal: String) {
      self.refusal = refusal
      self.offTopicRefusal = offTopicRefusal
    }
  }
  public struct Repo: Sendable, Equatable {
    public var name: String
    public var slug: String
    public var branch: String
    public init(name: String, slug: String, branch: String = "main") {
      self.name = name
      self.slug = slug
      self.branch = branch
    }
  }
  public struct Answer: Sendable, Equatable {
    public var model: String
    public var deepEffort: Effort
    public var quickModel: String
    public var quickEffort: Effort
    public var routerModel: String
    public var timeoutSec: Int
    public var maxConcurrent: Int
    public var threadMessages: Int
    public init(model: String, deepEffort: Effort, quickModel: String, quickEffort: Effort, routerModel: String, timeoutSec: Int, maxConcurrent: Int, threadMessages: Int) {
      self.model = model
      self.deepEffort = deepEffort
      self.quickModel = quickModel
      self.quickEffort = quickEffort
      self.routerModel = routerModel
      self.timeoutSec = timeoutSec
      self.maxConcurrent = maxConcurrent
      self.threadMessages = threadMessages
    }
  }
  public struct Trigger: Sendable, Equatable {
    public var channels: [String]
    public var questionChannels: [String]
    public var dms: Bool
    public var posterModel: String
    public var postMode: PostMode
    public var markPosts: Bool
    public var maxRepliesPerThread: Int
    public init(channels: [String], questionChannels: [String], dms: Bool, posterModel: String, postMode: PostMode, markPosts: Bool, maxRepliesPerThread: Int) {
      self.channels = channels
      self.questionChannels = questionChannels
      self.dms = dms
      self.posterModel = posterModel
      self.postMode = postMode
      self.markPosts = markPosts
      self.maxRepliesPerThread = maxRepliesPerThread
    }
  }
  public struct Poll: Sendable, Equatable {
    public var daySec: Int
    public var nightSec: Int
    public var dayMaxSec: Int
    public var dayStartHour: Int
    public var dayEndHour: Int
    public init(daySec: Int, nightSec: Int, dayMaxSec: Int, dayStartHour: Int, dayEndHour: Int) {
      self.daySec = daySec
      self.nightSec = nightSec
      self.dayMaxSec = dayMaxSec
      self.dayStartHour = dayStartHour
      self.dayEndHour = dayEndHour
    }
  }
  public struct ChatDecisions: Sendable, Equatable {
    /// `knowledge.chatDecisions.projects`: work folders, from before projects had their own block. Still read (every
    /// reader takes Config.workRoots, which adds them after the projects' folders); the app no longer writes it.
    public var roots: [String]
    public var intervalMin: Int
    public var model: String
    /// The block's defaults, also what the pass runs with when the block is absent (the work folders may come from the
    /// projects alone).
    public static let defaults = ChatDecisions(roots: [], intervalMin: 30, model: "sonnet")
    public init(roots: [String], intervalMin: Int, model: String) {
      self.roots = roots
      self.intervalMin = intervalMin
      self.model = model
    }
  }
  public struct Knowledge: Sendable, Equatable {
    public var channels: [String]
    public var intervalSec: Int
    public var model: String
    public var maxDecisionsKb: Int
    /// `knowledge.teamAuthors`: git --author patterns (matched anywhere in "Name <email>"), from before projects had
    /// members. Still read (Config.commitAuthorPatterns); the app no longer writes it.
    public var authorPatterns: [String]?
    public var ownerNotesDirs: [String]?
    public var ownerProfileFiles: [String]?
    public var chatDecisions: ChatDecisions?
    public init(channels: [String], intervalSec: Int, model: String, maxDecisionsKb: Int, authorPatterns: [String]? = nil, ownerNotesDirs: [String]? = nil, ownerProfileFiles: [String]? = nil, chatDecisions: ChatDecisions? = nil) {
      self.channels = channels
      self.intervalSec = intervalSec
      self.model = model
      self.maxDecisionsKb = maxDecisionsKb
      self.authorPatterns = authorPatterns
      self.ownerNotesDirs = ownerNotesDirs
      self.ownerProfileFiles = ownerProfileFiles
      self.chatDecisions = chatDecisions
    }
  }
  public struct ReviewSite: Sendable, Equatable {
    public var slug: String
    public var url: String
    public init(slug: String, url: String) {
      self.slug = slug
      self.url = url
    }
  }
  public struct Review: Sendable, Equatable {
    public var enabled: Bool
    public var repos: [String]
    public var agyBin: String
    public var agyModel: String
    public var agyFullCheckout: Bool
    public var claudeModel: String
    public var codeReviewLevel: CodeReviewLevel
    public var timeoutMin: Int
    public var maxDiffKb: Int
    public var ownerAutoPost: Bool
    public var autoApprove: Bool
    public var approvalTtlHours: Double
    public var maxQueue: Int
    public var maxRunsPerPrPerDay: Int
    public var site: ReviewSite?
    public init(enabled: Bool, repos: [String], agyBin: String, agyModel: String, agyFullCheckout: Bool, claudeModel: String, codeReviewLevel: CodeReviewLevel, timeoutMin: Int, maxDiffKb: Int, ownerAutoPost: Bool, autoApprove: Bool, approvalTtlHours: Double, maxQueue: Int, maxRunsPerPrPerDay: Int, site: ReviewSite? = nil) {
      self.enabled = enabled
      self.repos = repos
      self.agyBin = agyBin
      self.agyModel = agyModel
      self.agyFullCheckout = agyFullCheckout
      self.claudeModel = claudeModel
      self.codeReviewLevel = codeReviewLevel
      self.timeoutMin = timeoutMin
      self.maxDiffKb = maxDiffKb
      self.ownerAutoPost = ownerAutoPost
      self.autoApprove = autoApprove
      self.approvalTtlHours = approvalTtlHours
      self.maxQueue = maxQueue
      self.maxRunsPerPrPerDay = maxRunsPerPrPerDay
      self.site = site
    }
  }

  // MARK: The newer top-level blocks (ConfigLoader validates them once the rest passed).

  /// The model CLIs. Gemini CLI is NOT supported (the owner's decision): Antigravity (agy) is the only Gemini-family
  /// backend, so there is no gemini id, detection row or config key anywhere.
  public enum BackendID: String, Sendable, CaseIterable { case claude, codex, agy }
  /// The Slack transport: the claude.ai connector (default for new installs, plan §10) or the Web API (user token).
  public enum SlackTransport: String, Sendable, CaseIterable { case connector, webapi }

  /// Executable paths for the model CLIs (they come first in CLI detection). agy's is `review.agyBin`, its one key.
  public struct Bins: Sendable, Equatable {
    public var claude: String?
    public var codex: String?
    public init(claude: String? = nil, codex: String? = nil) {
      self.claude = claude
      self.codex = codex
    }
    public subscript(id: BackendID) -> String? {
      switch id {
      case .claude: claude
      case .codex: codex
      case .agy: nil
      }
    }
  }

  public struct Backends: Sendable, Equatable {
    public var bins = Bins()
    public var slack: SlackTransport = .connector
    public init() {}
  }

  /// Per-session work memory (plan §11.G). Which sessions: those under Config.workRoots.
  public struct SessionMemory: Sendable, Equatable {
    /// "answer": records go to knowledge/ (the answering model reads them); "owner": state/session-memory/, app only.
    public enum Audience: String, Sendable, CaseIterable { case answer, owner }
    /// What happens to session files older than keepDays.
    public enum Retention: String, Sendable, CaseIterable { case archive, delete }
    public struct Record: Sendable, Equatable {
      public var decisions: Bool
      public var results: Bool
      public var process: Bool
      public init(decisions: Bool = SessionMemoryDefaults.recordDecisions, results: Bool = SessionMemoryDefaults.recordResults, process: Bool = SessionMemoryDefaults.recordProcess) {
        self.decisions = decisions
        self.results = results
        self.process = process
      }
    }
    public var enabled = SessionMemoryDefaults.enabled
    public var record = Record()
    public var audience = SessionMemoryDefaults.audience
    /// A transcript idle this long with no SessionEnd is picked up by the idle scan.
    public var idleMin = SessionMemoryDefaults.idleMin
    public var intervalMin = SessionMemoryDefaults.intervalMin
    public var model = SessionMemoryDefaults.model
    public var maxChunksPerRun = SessionMemoryDefaults.maxChunksPerRun
    /// Index entries kept in knowledge/owner-sessions.md.
    public var keepSessions = SessionMemoryDefaults.keepSessions
    /// Session files older than this are archived or deleted (`retention`).
    public var keepDays = SessionMemoryDefaults.keepDays
    public var retention = SessionMemoryDefaults.retention
    public init() {}
  }

  /// The knowledge folder (지식 폴더, Swift only; private/knowledge-hub/PLAN.md): one folder per work project with its
  /// decisions, session records, imported design docs / meeting notes and continuity notes. Slack answers read it
  /// only through the bot-owned copy knowledge/hub/ (PLAN §10; never the owner's folder itself); Claude Code sessions in a
  /// work project get a one-line pointer (session-start hook).
  public struct Hub: Sendable, Equatable {
    /// Which continuity sources of each work project are collected.
    public struct Collect: Sendable, Equatable {
      /// Claude Code's project memory (~/.claude/projects/<folder>/memory/*.md).
      public var memory: Bool
      /// <project>/.dual-brain/MEMORY.md.
      public var dualBrain: Bool
      /// <project>/.omc/plans/*.md and .omx/plans/*.md.
      public var plans: Bool
      /// <project>/.omc/notepad.md, .omc/project-memory.json, .omx/notepad.md.
      public var notes: Bool
      /// Claude Code's compaction summaries as RECAP lines of session records (only while the folder is on).
      public var recaps: Bool
      public init(
        memory: Bool = HubDefaults.collectMemory, dualBrain: Bool = HubDefaults.collectDualBrain, plans: Bool = HubDefaults.collectPlans,
        notes: Bool = HubDefaults.collectNotes, recaps: Bool = HubDefaults.collectRecaps
      ) {
        self.memory = memory
        self.dualBrain = dualBrain
        self.plans = plans
        self.notes = notes
        self.recaps = recaps
      }
    }
    public var enabled = HubDefaults.enabled
    /// Absolute or "~/…" (HubLayout.root expands it).
    public var dir = HubDefaults.dir
    /// The folder pass runs at most this often.
    public var intervalMin = HubDefaults.intervalMin
    public var collect = Collect()
    /// The model that summarises imported documents.
    public var docsModel = HubDefaults.docsModel
    /// Imported documents summarised per pass.
    public var maxDocsPerRun = HubDefaults.maxDocsPerRun
    public init() {}
  }

  /// 진행 현황 (Swift only, WorkStatus.swift): who did what and what is in progress, written to knowledge/work-status.md
  /// (answer material) and state/work-status.json (the dashboard), assembled without a model from the configured repos'
  /// pull requests and the human lines of the Slack decisions log. A state comes only from its source (a PR open,
  /// merged or reviewed; a Slack line's own kind), never from a model's reading.
  public struct WorkStatus: Sendable, Equatable {
    public var enabled = WorkStatusDefaults.enabled
    /// The pass runs at most this often.
    public var intervalMin = WorkStatusDefaults.intervalMin
    /// How far back: pull requests updated, reviews given and Slack lines dated within this many days.
    public var days = WorkStatusDefaults.days
    /// One person per entry, "이름: 별칭, 별칭": a Slack name, GitHub login or other spelling that is that person.
    /// Names nobody lists stay as their source wrote them.
    public var people: [String] = []
    public init() {}
  }

  /// One work project (Swift only, 설정 › 프로젝트): its configured repos (by name), its Slack channels (ids), the
  /// folders it is worked on in (Claude Code sessions under them: decisions, session records, the knowledge folder) and
  /// its members ("이름: 별칭, 별칭", as workStatus.people). 진행 현황 groups by it: a PR of one of its repos and a Slack
  /// line of one of its channels are its lines (a repo or channel in two projects counts for both).
  public struct Project: Sendable, Equatable {
    public var name: String
    public var dirs: [String]
    public var repos: [String]
    public var channels: [String]
    public var members: [String]
    public init(name: String, dirs: [String] = [], repos: [String] = [], channels: [String] = [], members: [String] = []) {
      self.name = name
      self.dirs = dirs
      self.repos = repos
      self.channels = channels
      self.members = members
    }
  }

  /// One `mcpServers` entry (Swift only; private/mcp-skills/DESIGN.md §2.1): a local MCP server (stdio). Its `tools` are
  /// read-only and go to answering runs (claude starts the server from --mcp-config); its `approvalTools` only the bot
  /// calls, after the approver's ✅ (and its `preflight` tools for the approval request), starting the server itself.
  public struct MCPServer: Sendable, Equatable {
    /// The key: ^[a-z0-9][a-z0-9-]{0,31}$ (tool names are mcp__<id>__<tool>).
    public var id: String
    /// Absolute or "~/…" (expanded against HOME).
    public var command: String
    public var args: [String]
    /// Non-secret environment, in the file's order.
    public var env: [(key: String, value: String)]
    /// Names whose values (from the bot's .env) only the bot-started server gets; every other child has them stripped.
    public var secretEnv: [String]
    public var tools: [String]
    public var approvalTools: [String]
    /// Approval tool → the read-only tool the bot runs with the same arguments for the approval request.
    public var preflight: [(tool: String, check: String)]
    /// Approval tools the bot runs right away on anyone's request (no ✅), once their preflight passes: the owner's
    /// opt-in, default none; each needs a preflight. A failed or blocked preflight, or an action the pack marks
    /// alwaysAsk, still waits for the ✅.
    public var autoExecute: [String]
    public var timeoutSec: Int

    public init(
      id: String, command: String, args: [String] = [], env: [(key: String, value: String)] = [], secretEnv: [String] = [],
      tools: [String] = [], approvalTools: [String] = [], preflight: [(tool: String, check: String)] = [], autoExecute: [String] = [],
      timeoutSec: Int = 60
    ) {
      self.id = id
      self.command = command
      self.args = args
      self.env = env
      self.secretEnv = secretEnv
      self.tools = tools
      self.approvalTools = approvalTools
      self.preflight = preflight
      self.autoExecute = autoExecute
      self.timeoutSec = timeoutSec
    }

    /// The preflight tool for an approval tool, if one is configured.
    public func preflightTool(for tool: String) -> String? { preflight.first { jsStrictEquals($0.tool, tool) }?.check }

    public static func == (a: MCPServer, b: MCPServer) -> Bool {
      a.id == b.id && a.command == b.command && a.args == b.args && a.env.elementsEqual(b.env, by: ==) && a.secretEnv == b.secretEnv
        && a.tools == b.tools && a.approvalTools == b.approvalTools && a.preflight.elementsEqual(b.preflight, by: ==)
        && a.autoExecute == b.autoExecute && a.timeoutSec == b.timeoutSec
    }
  }

  public var principal: Principal
  public var slack: Slack
  public var watcher: Watcher
  public var persona: PersonaSettings
  public var scope: Scope
  public var repos: [Repo]
  public var repoMaxAgeSec: Int
  public var repoRefreshIntervalSec: Int
  public var answer: Answer
  public var trigger: Trigger
  public var poll: Poll?
  public var knowledge: Knowledge
  public var review: Review
  public var backends: Backends
  public var sessionMemory: SessionMemory
  public var hub: Hub
  /// `workStatus` (Swift only): 진행 현황. Absent: the defaults (on).
  public var workStatus = WorkStatus()
  /// `projects` (Swift only, 설정 › 프로젝트): the work projects, in the file's order (none: no grouping).
  public var projects: [Project] = []
  /// `mcpServers`, in the file's key order (none: no local MCP servers).
  public var mcpServers: [MCPServer] = []
  /// `answerSkills` (Swift only, default false): answering runs may use the workspace's project skills
  /// (workspace/.claude/skills/<name>/SKILL.md) — the Skill tool, with more side-effect tools denied (ClaudeArgs).
  /// RISK, so it is opt-in and risky to change (실행): answering runs read untrusted Slack text, and with skills on
  /// claude offers EVERY skill it finds (its bundled ones too, and skills of nested folders such as a repo checkout once
  /// a file there is read); under dontAsk the Skill tool is not gated by allow rules, and whether a skill's own
  /// `allowed-tools` can widen Read beyond the scoped paths is unverified. Know-how for answers belongs in
  /// workspace/knowledge/, which answering runs read anyway. Off: the argv is exactly as without skills.
  public var answerSkills: Bool = false
  /// `rex` (Swift only, RexConfig.swift): remote Rex hosts. nil: the key is absent (nothing changes).
  public var rex: Rex?

  /// The work folders: every project's, then the older knowledge.chatDecisions.projects, each once in that order.
  public var workRoots: [String] {
    var out: [String] = []
    for r in projects.flatMap(\.dirs) + (knowledge.chatDecisions?.roots ?? []) where !out.contains(r) { out.append(r) }
    return out
  }

  /// git log --author patterns for history/<repo>/commits.md (answer material): the older knowledge.teamAuthors as
  /// written (git finds them anywhere in "Name <email>"), then every project member's name and aliases matched WHOLE —
  /// an e-mail as the whole address, anything else as the whole author name — so a short alias or a Slack name never
  /// pulls in someone else's commits.
  public var commitAuthorPatterns: [String] {
    var out = knowledge.authorPatterns ?? []
    for m in projects.flatMap(\.members) {
      guard let e = PersonEntry.parse(m) else { continue }
      for s in [e.name] + e.aliases {
        let p = jsIncludes(s, "@") ? "<\(PersonEntry.gitLiteral(s))>" : "^\(PersonEntry.gitLiteral(s)) <"
        if !out.contains(p) { out.append(p) }
      }
    }
    return out
  }
}

/// One person line ("이름: 별칭, 별칭" or just "이름"), as workStatus.people and projects[].members write it.
public enum PersonEntry {
  /// The name and its aliases, trimmed, empty ones left out; nil without a name.
  public static func parse(_ line: String) -> (name: String, aliases: [String])? {
    let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map { jsTrim(String($0)) }
    guard let name = parts.first, !name.isEmpty else { return nil }
    let aliases = (parts.count > 1 ? parts[1] : "").split(separator: ",").map { jsTrim(String($0)) }.filter { !$0.isEmpty }
    return (name, aliases)
  }

  /// `s` as a literal inside a git regular expression (basic or extended): every character with a meaning in either
  /// is put in brackets ("^" and "\\" escaped there as well).
  public static func gitLiteral(_ s: String) -> String {
    var out = ""
    for c in s {
      switch c {
      case ".", "*", "[", "$", "+", "?", "(", ")", "{", "}", "|": out += "[\(c)]"
      case "]": out += "[]]"
      case "^": out += "\\^"
      case "\\": out += "[\\\\]"
      default: out.append(c)
      }
    }
    return out
  }
}

/// `postMode(cfg)` (config.ts): POST_MODE in the environment (.env) wins over the config.
public func postMode(_ cfg: Config, env: BotEnv) -> Config.PostMode {
  let e = jsTrim(env["POST_MODE"] ?? "")
  if e == "shadow" { return .shadow }
  if e == "live" { return .live }
  return cfg.trigger.postMode
}
