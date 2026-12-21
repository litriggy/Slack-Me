// What every claude.ai-connector run shares (mcpfetch.ts runMcp, poster.ts postViaMcp): the `claude` executable
// (ClaudeCLI.executable), the owner's normal login with every secret stripped (ChildEnvs.connector: an auth token in
// env would hide the Slack connector), an EMPTY cwd (state/mcp: no project files or instructions get picked up, and no
// private state file is under it), --setting-sources project, no saved session, and the send guard as the run's only
// hook. The argv and prompts are byte-identical to TS (vectors).
import Foundation
import SlackMeGuards
import SlackMeKit

public struct ConnectorSetup: Sendable {
  public var paths: Paths
  /// The bot's environment (BotEnv.load); children get the connector env BUILT from it.
  public var env: BotEnv
  /// ClaudeCLI.executable(cfg).
  public var claude: String
  /// slackme-guard (HookCommand.binary(besides: the bot's executable)).
  public var guardBinary: String
  /// The pack's stripEnv fragments.
  public var stripEnv: [String]
  /// cfg.trigger.posterModel (reads and posts).
  public var model: String
  /// The data root the send hook reads (config, outbox); the canary points it at its own scratch root.
  public var hookDataRoot: String

  public init(paths: Paths, env: BotEnv, cfg: Config, guardBinary: String, stripEnv: [String] = [], home: String = NSHomeDirectory()) {
    self.paths = paths
    self.env = env
    claude = ClaudeCLI.executable(cfg, home: home)
    self.guardBinary = guardBinary
    self.stripEnv = stripEnv
    model = cfg.trigger.posterModel
    hookDataRoot = paths.dataRoot
  }

  /// The only Slack tools any connector run may name.
  public static let slackPrefix = SendPolicy.toolPrefix
  public static let slackMatcher = "mcp__claude_ai_Slack__.*"

  /// `--settings`: the send guard on every Slack tool (mcpfetch.ts / poster.ts SETTINGS).
  public var settings: String {
    HookCommand.settingsJSON([HookCommand.guardHook(.send, matcher: Self.slackMatcher, binary: guardBinary, dataRoot: hookDataRoot)])
  }

  /// mcpfetch.ts runMcp argv: one kind of read tool allowed, everything else that touches files or the web denied.
  public func readArgs(tools: [String]) -> [String] {
    ["-p", "--model", model, "--output-format", "json", "--permission-mode", "dontAsk", "--allowedTools"]
      + tools.map { Self.slackPrefix + $0 }
      + [
        "--disallowedTools", "Bash", "Read", "Write", "Edit", "Grep", "Glob", "WebFetch", "WebSearch", "Agent",
        "--settings", settings, "--setting-sources", "project", "--no-session-persistence",
      ]
  }

  /// poster.ts argv: slack_send_message only.
  public var postArgs: [String] {
    [
      "-p", "--model", model, "--output-format", "json", "--permission-mode", "dontAsk", "--allowedTools",
      Self.slackPrefix + SendPolicy.sendTool, "--disallowedTools", "Bash", "Read", "Grep", "Glob", "LS", "Write", "Edit",
      "NotebookEdit", "WebFetch", "WebSearch", "Agent", "Task", "--settings", settings, "--setting-sources", "project",
      "--no-session-persistence",
    ]
  }

  /// The 🤖 reaction's argv: slack_add_reaction only (the send guard lets it through for a sealed message only).
  public var reactArgs: [String] {
    [
      "-p", "--model", model, "--output-format", "json", "--permission-mode", "dontAsk", "--allowedTools",
      Self.slackPrefix + SendPolicy.reactTool, "--disallowedTools", "Bash", "Read", "Grep", "Glob", "LS", "Write", "Edit",
      "NotebookEdit", "WebFetch", "WebSearch", "Agent", "Task", "--settings", settings, "--setting-sources", "project",
      "--no-session-persistence",
    ]
  }

  /// The run's environment (connector-env.ts connectorEnv(extra)). When the hook reads another data root (the
  /// canary's scratch root), a test build's state dir must not redirect its state away from that root.
  public func childEnv(extra: [String: String] = [:]) -> [String: String] {
    var e = ChildEnvs.connector(env: env, stripEnv: stripEnv, extra: extra)
    if let v = Paths.testStateVariable, !jsStrictEquals(hookDataRoot, paths.dataRoot) { e[v] = nil }
    // claude 2.1.35x connects claude.ai connectors in the background in -p mode, so the Slack tools were sometimes not
    // there on the first turn and a read failed ("MCP 호출 실패"). This makes the run wait for them (as onboard does).
    e["MCP_CONNECTION_NONBLOCKING"] = "false"
    return e
  }

  /// `claude --version` of the executable these runs use, with their env (hookcmd.ts claudeVersionText).
  public func claudeVersionText() async -> String? { await ClaudeVersion.text(executable: claude, env: childEnv()) }

  /// The connector transport as the bot wires it: the reader, the live poster behind the version gate, and the gate.
  /// The composition root (SlackMeCore BotAssembly) calls this once at start (guardBinary = HookCommand.binary(besides:
  /// the bot's absolute executable path), stripEnv = the pack's) and hands the SAME gate to GuardSelfChecker.
  public func transport(clock: any Clock = SystemClock()) -> (reader: ConnectorReader, poster: ConnectorPoster, gate: ClaudeVersionGate) {
    let me = self
    let gate = ClaudeVersionGate(stateDir: paths.stateDir, clock: clock, versionText: { await me.claudeVersionText() }, canary: ConnectorCanary(setup: self))
    return (ConnectorReader(setup: self), ConnectorPoster(setup: self, gate: gate, clock: clock), gate)
  }

  /// state/mcp, the runs' empty working directory.
  public var cwd: String { paths.state("mcp") }

  /// One run: prompt on stdin, SIGTERM at `timeout` (then SIGKILL after the grace period). `cwdMode`: mcpfetch.ts
  /// creates state/mcp with the default mode, poster.ts with 700 (whichever runs first wins, as in TS).
  func run(args: [String], prompt: String, timeout: Duration, extraEnv: [String: String] = [:], cwdMode: mode_t) async throws -> ProcessResult {
    try FS.mkdirp(cwd, mode: cwdMode)
    let spec = ProcessSpec(claude, args, environment: childEnv(extra: extraEnv), cwd: cwd, stdin: Array(prompt.utf8), timeout: timeout)
    return try await ProcessRunner.run(spec)
  }
}

/// How a connector run ended, read the way mcpfetch.ts / poster.ts read it.
enum ConnectorOutput {
  /// TS concatenated stdout and stderr as they arrived and parsed the last line. Swift keeps the streams apart, so the
  /// result line is the last line of stdout (claude writes it there); the error texts quote stdout then stderr.
  static func combined(_ r: ProcessResult) -> String { r.stdoutText + r.stderrText }

  /// The last JSON line, nil when there is none or it is `null` (TS: `j.is_error` on null throws → the failure path).
  static func resultLine(_ r: ProcessResult) -> ClaudeResultLine? {
    guard let j = ClaudeResultLine.last(in: r.stdoutText), !j.value.isNull else { return nil }
    return j
  }

  /// `String(j.result).slice(0, 300)` — the is_error text (an absent result prints "undefined", as TS).
  static func errorText(_ j: ClaudeResultLine) -> String { jsSlice(jsToString(j.value["result"]), 0, 300) }
}
