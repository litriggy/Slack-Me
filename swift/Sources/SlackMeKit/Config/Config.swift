import Foundation

/// config/slackme.json, parsed exactly as config.ts `loadConfig` does (zod schema, defaults, validation messages, the
/// allowlist filtering), plus the Swift-only top-level keys `backends`, `importers`, `sessionMemory`, `hub`,
/// `mcpServers`, `answerSkills` and `rex` (TS keeps them as unknown keys).
///
/// `json` is what TS `loadConfig()` returns, byte for byte when stringified: known blocks in schema order with
/// defaults, unknown nested keys dropped, unknown TOP-LEVEL keys (pack blocks, backends, importers) kept as given.
/// Mutable on purpose (tests change fields as TS tests do); `json` is re-derived from the typed fields.
public struct Config: Sendable {
  public enum Pronoun: String, Sendable, CaseIterable { case he, she, they }
  public enum Effort: String, Sendable, CaseIterable { case low, medium, high, xhigh, max }
  public enum CodeReviewLevel: String, Sendable, CaseIterable { case low, medium, high, xhigh }
  public enum Poster: String, Sendable, CaseIterable { case mcp, bot }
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
    public var poster: Poster
    public var posterModel: String
    public var postMode: PostMode
    public var markPosts: Bool
    public var maxRepliesPerThread: Int
    public init(channels: [String], questionChannels: [String], dms: Bool, poster: Poster, posterModel: String, postMode: PostMode, markPosts: Bool, maxRepliesPerThread: Int) {
      self.channels = channels
      self.questionChannels = questionChannels
      self.dms = dms
      self.poster = poster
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
    public var projects: [String]
    public var intervalMin: Int
    public var model: String
    public init(projects: [String], intervalMin: Int, model: String) {
      self.projects = projects
      self.intervalMin = intervalMin
      self.model = model
    }
  }
  public struct Knowledge: Sendable, Equatable {
    public var channels: [String]
    public var intervalSec: Int
    public var model: String
    public var maxDecisionsKb: Int
    public var teamAuthors: [String]?
    public var ownerNotesDirs: [String]?
    public var ownerProfileFiles: [String]?
    public var chatDecisions: ChatDecisions?
    public init(channels: [String], intervalSec: Int, model: String, maxDecisionsKb: Int, teamAuthors: [String]? = nil, ownerNotesDirs: [String]? = nil, ownerProfileFiles: [String]? = nil, chatDecisions: ChatDecisions? = nil) {
      self.channels = channels
      self.intervalSec = intervalSec
      self.model = model
      self.maxDecisionsKb = maxDecisionsKb
      self.teamAuthors = teamAuthors
      self.ownerNotesDirs = ownerNotesDirs
      self.ownerProfileFiles = ownerProfileFiles
      self.chatDecisions = chatDecisions
    }
  }
  public struct ReviewDoc: Sendable, Equatable {
    public var id: String
    public var bodyId: String
    public var anchorId: String?
    public var url: String
    public init(id: String, bodyId: String, anchorId: String? = nil, url: String) {
      self.id = id
      self.bodyId = bodyId
      self.anchorId = anchorId
      self.url = url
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
    public var doc: ReviewDoc?
    public var site: ReviewSite?
    public init(enabled: Bool, repos: [String], agyBin: String, agyModel: String, agyFullCheckout: Bool, claudeModel: String, codeReviewLevel: CodeReviewLevel, timeoutMin: Int, maxDiffKb: Int, ownerAutoPost: Bool, autoApprove: Bool, approvalTtlHours: Double, maxQueue: Int, maxRunsPerPrPerDay: Int, doc: ReviewDoc? = nil, site: ReviewSite? = nil) {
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
      self.doc = doc
      self.site = site
    }
  }

  // MARK: Swift-only top-level blocks (plan §3, §10, §11). TS keeps them as unknown keys and never reads them.

  /// The model CLIs. Gemini CLI is NOT supported (owner, plan §10): Antigravity (agy) is the only Gemini-family
  /// backend, so there is no gemini id, detection row, config key or importer anywhere.
  public enum BackendID: String, Sendable, CaseIterable { case claude, codex, agy }
  /// The Slack transport: the claude.ai connector (default for new installs, plan §10) or the Web API (user token).
  public enum SlackTransport: String, Sendable, CaseIterable { case connector, webapi }

  /// Which backend runs each model role (RoleRouter, agent A). Every value is within RoleEligibility (the loader
  /// refuses anything else).
  public struct Roles: Sendable, Equatable {
    public var answer: BackendID = .claude
    public var router: BackendID = .claude
    public var scope: BackendID = .claude
    public var text: BackendID = .claude
    public var reviewA: BackendID = .agy
    public var reviewB: BackendID = .claude
    public var reviewVerify: BackendID = .claude
    public init() {}
    public subscript(role: ModelRole) -> BackendID {
      get {
        switch role {
        case .answer: answer
        case .router: router
        case .scope: scope
        case .text: text
        case .reviewA: reviewA
        case .reviewB: reviewB
        case .reviewVerify: reviewVerify
        }
      }
      set {
        switch role {
        case .answer: answer = newValue
        case .router: router = newValue
        case .scope: scope = newValue
        case .text: text = newValue
        case .reviewA: reviewA = newValue
        case .reviewB: reviewB = newValue
        case .reviewVerify: reviewVerify = newValue
        }
      }
    }
  }

  /// One optional string per backend (backends.models, backends.bins): no other key is accepted.
  public struct PerBackend: Sendable, Equatable {
    public var claude: String?
    public var codex: String?
    public var agy: String?
    public init(claude: String? = nil, codex: String? = nil, agy: String? = nil) {
      self.claude = claude
      self.codex = codex
      self.agy = agy
    }
    public subscript(id: BackendID) -> String? {
      switch id {
      case .claude: claude
      case .codex: codex
      case .agy: agy
      }
    }
  }

  public struct Backends: Sendable, Equatable {
    public var roles = Roles()
    /// Model overrides per backend (meaning defined by agent A).
    public var models = PerBackend()
    /// Executable paths per backend (config bins come first in CLI detection; risky like review.agyBin).
    public var bins = PerBackend()
    public var slack: SlackTransport = .connector
    public init() {}
  }

  /// One session importer (plan §5): opt-in per (source, processing backend).
  public struct Importer: Sendable, Equatable {
    public var enabled: Bool
    public var processWith: BackendID
    public init(enabled: Bool, processWith: BackendID = .claude) {
      self.enabled = enabled
      self.processWith = processWith
    }
  }

  /// Session sources: claude (Claude Code, on by default), codex and agy (off; later wave, plan §11.A).
  public struct Importers: Sendable, Equatable {
    /// The importers this build has; the loader refuses enabling any other.
    public static let implemented: [BackendID] = [.claude]
    public var claude = Importer(enabled: true)
    public var codex = Importer(enabled: false)
    public var agy = Importer(enabled: false)
    public init() {}
  }

  /// Per-session work memory (plan §11.G). Projects stay in knowledge.chatDecisions.projects.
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
    public var timeoutSec: Int

    public init(
      id: String, command: String, args: [String] = [], env: [(key: String, value: String)] = [], secretEnv: [String] = [],
      tools: [String] = [], approvalTools: [String] = [], preflight: [(tool: String, check: String)] = [], timeoutSec: Int = 60
    ) {
      self.id = id
      self.command = command
      self.args = args
      self.env = env
      self.secretEnv = secretEnv
      self.tools = tools
      self.approvalTools = approvalTools
      self.preflight = preflight
      self.timeoutSec = timeoutSec
    }

    /// The preflight tool for an approval tool, if one is configured.
    public func preflightTool(for tool: String) -> String? { preflight.first { jsStrictEquals($0.tool, tool) }?.check }

    public static func == (a: MCPServer, b: MCPServer) -> Bool {
      a.id == b.id && a.command == b.command && a.args == b.args && a.env.elementsEqual(b.env, by: ==) && a.secretEnv == b.secretEnv
        && a.tools == b.tools && a.approvalTools == b.approvalTools && a.preflight.elementsEqual(b.preflight, by: ==)
        && a.timeoutSec == b.timeoutSec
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
  public var importers: Importers
  public var sessionMemory: SessionMemory
  public var hub: Hub
  /// `mcpServers`, in the file's key order (none: no local MCP servers; the block also stays raw in `extra`).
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
  /// Unknown top-level keys as given, in order (pack blocks, and `backends`/`importers` raw).
  public var extra: JSObject

  /// The block a pack owns (or any unknown top-level key), raw.
  public subscript(block key: String) -> JSONValue? { extra[key] }
}

extension Config {
  /// `loadConfig` of an empty object `{}`: every default.
  public static var defaults: Config { try! ConfigLoader.parse(text: "{}") }

  /// What TS `loadConfig()` returns (JSON.stringify of it is byte-identical).
  public var json: JSONValue {
    func strs(_ a: [String]) -> JSONValue { .array(a.map { .string($0) }) }
    func int(_ i: Int) -> JSONValue { .number(Double(i)) }
    var o = JSObject()
    o["principal"] = [
      "name": .string(principal.name), "role": .string(principal.role), "roleShort": .string(principal.roleShort),
      "pronoun": .string(principal.pronoun.rawValue), "patterns": strs(principal.patterns),
    ]
    o["slack"] = ["workspaceUrl": .string(slack.workspaceUrl)]
    o["watcher"] = ["enabled": .bool(watcher.enabled)]
    o["persona"] = ["learnVoice": .bool(persona.learnVoice)]
    o["scope"] = ["refusal": .string(scope.refusal), "offTopicRefusal": .string(scope.offTopicRefusal)]
    o["repos"] = .array(repos.map { ["name": .string($0.name), "slug": .string($0.slug), "branch": .string($0.branch)] })
    o["repoMaxAgeSec"] = int(repoMaxAgeSec)
    o["repoRefreshIntervalSec"] = int(repoRefreshIntervalSec)
    o["answer"] = [
      "model": .string(answer.model), "deepEffort": .string(answer.deepEffort.rawValue), "quickModel": .string(answer.quickModel),
      "quickEffort": .string(answer.quickEffort.rawValue), "routerModel": .string(answer.routerModel),
      "timeoutSec": int(answer.timeoutSec), "maxConcurrent": int(answer.maxConcurrent), "threadMessages": int(answer.threadMessages),
    ]
    o["trigger"] = [
      "channels": strs(trigger.channels), "questionChannels": strs(trigger.questionChannels), "dms": .bool(trigger.dms),
      "poster": .string(trigger.poster.rawValue), "posterModel": .string(trigger.posterModel),
      "postMode": .string(trigger.postMode.rawValue), "markPosts": .bool(trigger.markPosts),
      "maxRepliesPerThread": int(trigger.maxRepliesPerThread),
    ]
    if let p = poll {
      o["poll"] = [
        "daySec": int(p.daySec), "nightSec": int(p.nightSec), "dayMaxSec": int(p.dayMaxSec),
        "dayStartHour": int(p.dayStartHour), "dayEndHour": int(p.dayEndHour),
      ]
    }
    var k = JSObject()
    k["channels"] = strs(knowledge.channels)
    k["intervalSec"] = int(knowledge.intervalSec)
    k["model"] = .string(knowledge.model)
    k["maxDecisionsKb"] = int(knowledge.maxDecisionsKb)
    if let t = knowledge.teamAuthors { k["teamAuthors"] = strs(t) }
    if let t = knowledge.ownerNotesDirs { k["ownerNotesDirs"] = strs(t) }
    if let t = knowledge.ownerProfileFiles { k["ownerProfileFiles"] = strs(t) }
    if let c = knowledge.chatDecisions {
      k["chatDecisions"] = ["projects": strs(c.projects), "intervalMin": int(c.intervalMin), "model": .string(c.model)]
    }
    o["knowledge"] = .object(k)
    var r = JSObject()
    r["enabled"] = .bool(review.enabled)
    r["repos"] = strs(review.repos)
    r["agyBin"] = .string(review.agyBin)
    r["agyModel"] = .string(review.agyModel)
    r["agyFullCheckout"] = .bool(review.agyFullCheckout)
    r["claudeModel"] = .string(review.claudeModel)
    r["codeReviewLevel"] = .string(review.codeReviewLevel.rawValue)
    r["timeoutMin"] = int(review.timeoutMin)
    r["maxDiffKb"] = int(review.maxDiffKb)
    r["ownerAutoPost"] = .bool(review.ownerAutoPost)
    r["autoApprove"] = .bool(review.autoApprove)
    r["approvalTtlHours"] = .number(review.approvalTtlHours)
    r["maxQueue"] = int(review.maxQueue)
    r["maxRunsPerPrPerDay"] = int(review.maxRunsPerPrPerDay)
    if let d = review.doc {
      var doc = JSObject()
      doc["id"] = .string(d.id)
      doc["bodyId"] = .string(d.bodyId)
      if let a = d.anchorId { doc["anchorId"] = .string(a) }
      doc["url"] = .string(d.url)
      r["doc"] = .object(doc)
    }
    if let s = review.site { r["site"] = ["slug": .string(s.slug), "url": .string(s.url)] }
    o["review"] = .object(r)
    for (key, v) in extra where o[key] == nil { o[key] = v }
    return .object(o)
  }
}

/// `postMode(cfg)` (config.ts): POST_MODE in the environment (.env) wins over the config.
public func postMode(_ cfg: Config, env: BotEnv) -> Config.PostMode {
  let e = jsTrim(env["POST_MODE"] ?? "")
  if e == "shadow" { return .shadow }
  if e == "live" { return .live }
  return cfg.trigger.postMode
}
