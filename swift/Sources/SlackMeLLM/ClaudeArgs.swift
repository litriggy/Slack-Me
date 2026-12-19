import SlackMeKit

/// claude.ts buildClaudeArgs, byte for byte (vectors llm-args): `claude -p` with JSON output, the system prompt
/// appended, dontAsk, no MCP but the pack's read-only servers, the secrets deny list, no saved session, the denied
/// tools, path-scoped read tools, and the auth tail (--bare with an API key, else --setting-sources project). The
/// prompt is not here: it goes on stdin.
public enum ClaudeArgs {
  /// A read-only code tool (claude.ts ClaudeRunOptions.tools).
  public enum Tool: String, Sendable, CaseIterable {
    case read = "Read"
    case grep = "Grep"
    case glob = "Glob"
  }

  /// What every answering run gets (core.ts, cli.ts ask/probe).
  public static let readTools: [Tool] = [.read, .grep, .glob]

  /// DENIED_TOOLS: never available to a Slack-triggered run (no shell, writes, network, sub-agents).
  public static let deniedTools = ["Bash", "Edit", "Write", "MultiEdit", "NotebookEdit", "WebFetch", "WebSearch", "Agent", "Task", "Skill", "TodoWrite"]

  /// SETTINGS: secrets under the working dir that Read/Grep must not touch.
  public static let settings = #"{"permissions":{"deny":["Read(./.env)","Read(./.env.*)","Read(./state/**)","Read(**/*.key)","Read(**/.env)","Grep(./state/**)"]}}"#

  /// READ_SCOPES: the only paths the answering model may read (relative to its cwd, the workspace).
  public static let readScopes = ["./repos/**", "./knowledge/**", "./AGENTS.md"]

  static let noMCP = #"{"mcpServers":{}}"#

  /// `buildClaudeArgs(o, cfg)`. `mcp`: the pack's read-only servers when the run asks for pack tools (TS
  /// `o.packTools ? packMcp(cfg) : undefined`; nil and an empty bundle give the same argv). `bare`: the bot has an
  /// ANTHROPIC_API_KEY (TS `process.env.ANTHROPIC_API_KEY` truthy). `schema` (Swift only, no TS original): appended
  /// as `--json-schema <JSON>` at the very end, so a run without one is exactly today's argv. `skills` (Swift only):
  /// the workspace's project skills — "Skill" leaves the denied list and joins the allowed one (after the MCP tools);
  /// a run without file tools never gets it, nor a `--bare` one (bare skips the project's settings and skills), and
  /// without `skills` the argv is exactly today's.
  public static func build(
    system: String, model: String, effort: Effort? = nil, tools: [Tool], scopes: [String] = readScopes, mcp: MCPBundle? = nil,
    bare: Bool, schema: JSONValue? = nil, skills: Bool = false
  ) -> [String] {
    let skills = skills && !tools.isEmpty && !bare
    var args = ["-p", "--output-format", "json", "--model", model]
    if let effort { args += ["--effort", effort.rawValue] }
    args += ["--append-system-prompt", system, "--permission-mode", "dontAsk", "--strict-mcp-config", "--mcp-config"]
    args.append(mcp.map { JSONWriter.stringify(["mcpServers": .object($0.servers)]) } ?? noMCP)
    args += ["--settings", settings, "--no-session-persistence", "--disallowedTools"]
    args += skills ? deniedTools.filter { $0 != skillTool } + skillRunDenied : deniedTools
    if let mcp { args += mcp.deniedTools }
    // Pure text tasks (scope gate, digest) get no file tools at all.
    if tools.isEmpty { args += ["Read", "Grep", "Glob", "LS"] }
    // Path-scoped allow rules: a bare "Read" would allow any absolute path; under dontAsk the rest is denied.
    var allowed = tools.flatMap { t in scopes.map { "\(t.rawValue)(\($0))" } }
    if let mcp { allowed += mcp.allowedTools }
    if skills { allowed.append(skillTool) }
    if !allowed.isEmpty { args += ["--allowedTools"] + allowed }
    // --bare skips hooks/plugins/CLAUDE.md discovery but requires API-key auth.
    if bare { args.append("--bare") } else { args += ["--setting-sources", "project"] }
    if let schema { args += ["--json-schema", JSONWriter.stringify(schema)] }
    return args
  }

  /// The tool that loads project skills.
  public static let skillTool = "Skill"

  /// Denied as well when skills are on. Under dontAsk the Skill tool is not gated by allow rules, every discovered skill
  /// (the bundled ones too) is offered, and a skill's own `allowed-tools` can pre-approve a tool the run would never get
  /// otherwise; only the deny list beats that. These are the tools claude offers such a run besides Read/Grep/Glob, the
  /// pack's MCP tools, Skill and ToolSearch (claude 2.1.351's list). A run without skills keeps today's argv.
  public static let skillRunDenied = [
    "CronCreate", "CronDelete", "CronList", "EnterWorktree", "ExitWorktree", "ListAgents", "McpTaskCheck", "PushNotification",
    "RemoteTrigger", "ReportFindings", "ScheduleWakeup", "SendMessage", "TaskStop", "Workflow",
  ]

  /// Does the workspace (an answering run's cwd) have project skills: some `.claude/skills/<name>/SKILL.md`? Asked per
  /// run, so adding or removing one needs no restart. claude also loads `.claude/skills` of every parent folder up to
  /// the git repository root (and, after it reads a file there, of folders below cwd); this only decides whether the
  /// Skill tool is offered.
  public static func hasProjectSkills(workspace: String) -> Bool {
    let dir = JSPath.join(workspace, ".claude", "skills")
    guard let names = try? FS.readdir(dir) else { return false }
    return names.contains { n in !jsStartsWith(n, ".") && FS.exists(JSPath.join(dir, n, "SKILL.md")) }
  }

  /// TS `process.env.ANTHROPIC_API_KEY` truthy, read from the bot's environment.
  public static func bare(_ env: BotEnv) -> Bool { !(env["ANTHROPIC_API_KEY"] ?? "").isEmpty }
}
