// `slackme-bot onboard status|discover` before any config exists: stub claude/gh first on PATH (they answer by argv and
// env, and record every call), a fixture HOME, an empty data root, a fixed clock; the repo scan on a temp tree of real
// git repos with a fixture HOME and no system git config. Invented data only.
import Foundation
@testable import SlackMeCore
import SlackMeGuards
import SlackMeKit
import SlackMeLLM
import SlackMeTesting
import Testing

/// 2026-12-01T00:00:00Z: the Slack window starts 2026-11-01, the commit window 2026-09-02.
private let NOW = 1_796_083_200_000

/// The stub claude for status: `--version`; `auth status` answers by env like the real one (a token in env wins, the
/// sandbox's config dir has no login, the owner's normal HOME is logged in to claude.ai).
private let statusClaude = """
  case "$1" in
    --version) echo "2.1.352 (Claude Code)"; exit 0;;
    auth)
      if [ -n "${CLAUDE_CODE_OAUTH_TOKEN-}" ]; then echo '{"loggedIn":true,"authMethod":"oauth_token","apiProvider":"firstParty"}'; exit 0; fi
      if [ -n "${CLAUDE_CONFIG_DIR-}" ]; then echo '{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}'; exit 1; fi
      echo '{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.com","orgName":"Example Org"}'; exit 0;;
  esac
  exit 99
  """

private let ghLoggedIn = #"[ "$*" = "auth status --hostname github.com" ] && exit 0; exit 1"#

/// An empty data root (onboarding runs before setup), stub CLIs, a fixture HOME.
private struct OnboardRig {
  let root: TempDataRoot
  let stub: StubCLI
  let home: String
  var extra: [String: String] = [:]

  init(claude: String? = nil, gh: String? = nil, envFile: String? = nil) throws {
    root = try TempDataRoot(copyFixture: false)
    stub = try StubCLI()
    home = JSPath.join(root.base, "home")
    try FS.mkdirp(home)
    if let claude { try stub.install("claude", extraScript: claude) }
    if let gh { try stub.install("gh", extraScript: gh) }
    if let envFile { try FS.writeFile(root.paths.envFile, envFile, mode: 0o600) }
  }

  /// What main.swift builds: the process env (with a secret the connector env must strip) + the data root's .env.
  var env: BotEnv {
    var base = ["PATH": stub.path(), "HOME": home, "LANG": "en_US.UTF-8", "SLACK_USER_TOKEN": "xoxp-FAKE-from-the-shell"]
    for (k, v) in extra { base[k] = v }
    return BotEnv.load(paths: root.paths, base: base)
  }

  func ctx(guardBinary: String = "/nonexistent/slackme-guard") -> OnboardContext {
    OnboardContext(
      paths: root.paths, env: env, home: home, guardBinary: guardBinary, systemDirs: [], clock: FakeClock(NOW),
      timeZone: TimeZone(identifier: "UTC")!)
  }

  func calls(_ name: String) -> [StubCall] { stub.calls(name) }
  var claude: String { JSPath.join(stub.binDir, "claude") }
  var gh: String { JSPath.join(stub.binDir, "gh") }

  /// The -p run's output (stream-json lines), read by the discover stub.
  func setRun(_ lines: [JSONValue], raw: String = "") throws {
    try FS.writeFile(JSPath.join(stub.root, "run.out"), lines.map { JSONWriter.stringify($0) + "\n" }.joined() + raw)
  }

  /// The stub claude for discover: the owner is logged in (unless `loggedOut`), `-p` prints run.out (after `sleep`).
  func discoverClaude(loggedOut: Bool = false, sleep: Int = 0) -> String {
    let out = "'" + JSPath.join(stub.root, "run.out").replacingOccurrences(of: "'", with: "'\\''") + "'"
    return """
      case "$1" in
        auth) \(loggedOut ? #"echo '{"loggedIn":false,"authMethod":"none"}'; exit 1"# : #"echo '{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.com"}'; exit 0"#);;
        -p) \(sleep > 0 ? "sleep \(sleep); " : "")cat \(out); exit 0;;
      esac
      exit 99
      """
  }

  func remove() {
    root.remove()
    stub.remove()
  }
}

/// The stub claude for login: `auth login --claudeai` prints what the real one prints (the link inside a terminal
/// hyperlink), then ends by `mode`; `auth status` is logged in once the login left its marker in CLAUDE_CONFIG_DIR.
private func loginClaude(_ mode: String) -> String {
  let finish =
    switch mode {
    case "ok": #"touch "$CLAUDE_CONFIG_DIR/stub-login"; exit 0"#
    case "fail": "exit 1"
    case "noStore": "exit 0"
    case "slow": #"echo $$ > "$STUB_CALL_DIR/pid"; exec sleep 30"#
    case "cancel": "kill -TERM $$"
    default: "exit 99"
    }
  return """
    case "$1 $2" in
      "auth login")
        echo "Opening browser to sign in…"
        echo "If the browser didn't open, visit:"
        printf '\\033]8;;https://claude.ai/oauth/authorize?code=true&client_id=FAKE&state=FAKE\\007https://claude.ai/oauth/authorize?code=true&client_id=FAKE&state=FAKE\\033]8;;\\007\\n'
        printf 'Paste code here if prompted > '
        \(finish);;
      "auth status")
        if [ -f "$CLAUDE_CONFIG_DIR/stub-login" ]; then echo '{"loggedIn":true,"authMethod":"claude.ai"}'; exit 0; fi
        echo '{"loggedIn":false,"authMethod":"none"}'; exit 1;;
    esac
    exit 99
    """
}

/// Progress lines a run reports.
private final class Lines: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  var all: [String] { lock.withLock { stored } }
  func add(_ s: String) { lock.withLock { stored.append(s) } }
}

/// The recorded env is the given one plus only what the stub's own shell adds.
private func sameEnv(_ recorded: [String: String], _ expected: [String: String]) -> Bool {
  let shell: Set<String> = ["PWD", "SHLVL", "_", "OLDPWD", "__CF_USER_TEXT_ENCODING"]
  return expected.allSatisfy { recorded[$0.key] == $0.value } && recorded.keys.allSatisfy { expected[$0] != nil || shell.contains($0) }
}

private func real(_ path: String) -> String { OnboardRepos.realPath(path) ?? path }

// MARK: stream-json pieces

private let slackTools = [
  "slack_read_user_profile", "slack_search_public_and_private", "slack_search_public", "slack_send_message", "slack_read_channel",
].map { "mcp__claude_ai_Slack__" + $0 }

private func initEvent(tools: [String] = ["ToolSearch"] + slackTools, slack: String = "connected") -> JSONValue {
  ["type": "system", "subtype": "init", "tools": .array(tools.map { .string($0) }), "mcp_servers": [["name": "claude.ai Slack", "status": .string(slack), "source": "claudeai"]]]
}

private func result(_ structured: JSONValue?, isError: Bool = false) -> JSONValue {
  var o: JSObject = ["type": "result", "subtype": isError ? "error_during_execution" : "success", "is_error": .bool(isError), "result": "", "total_cost_usd": 0.01]
  if let structured { o["structured_output"] = structured }
  return .object(o)
}

private func work(_ id: String, _ name: String, _ mine: Int, _ asked: Int, kind: String = "work") -> JSONValue {
  ["id": .string(id), "name": .string(name), "myMessages": .number(Double(mine)), "askedMe": .number(Double(asked)), "kind": .string(kind)]
}

/// What a model run might return: every rule has a case here.
private let modelOutput: JSONValue = [
  "slackAvailable": true,
  "profile": ["userId": "U0FAKEOWNER", "name": "alex", "realName": "Alex Example", "title": "Backend\nengineer"],
  "samplePermalink": "https://example.slack.com/archives/C0FAKECHAN1/p1764000000000100",
  "channels": [
    work("C0FAKECHAN1", "#team-backend", 14, 3),
    work("C0FAKECHAN2", "dev-help", 2, 6),
    work("C0FAKERAND1", "random", 30, 0, kind: "social"),
    work("C0FAKEANNC1", "announcements", 1, 0, kind: "announcement"),
    work("D0FAKEDM001", "kim", 9, 4, kind: "dm"),
    work("D0FAKEDM002", "lee", 9, 4),
    work("G0FAKEPRIV1", "proj-secret", 1, 0),
    work("C0FAKECHAN1", "dup", 99, 0),
    work("not-an-id", "x", 5, 0),
    work("G0FAKEMPDM1", "mpdm-a--b--c-1", 5, 0),
    work("C0FAKEZERO1", "quiet", 0, 0),
    work("C0FAKECHAN3", "  ", 3, 0),
  ],
]

private let expectedSlack = #"""
  "profile":{"userId":"U0FAKEOWNER","name":"alex","realName":"Alex Example","title":"Backend engineer","teamUrl":"https://example.slack.com/"},"channels":[{"id":"C0FAKECHAN1","name":"team-backend","link":"https://example.slack.com/archives/C0FAKECHAN1","reason":"최근 30일 내가 쓴 글 14개 · 나에게 온 질문 3개","suggested":true},{"id":"C0FAKECHAN2","name":"dev-help","link":"https://example.slack.com/archives/C0FAKECHAN2","reason":"최근 30일 내가 쓴 글 2개 · 나에게 온 질문 6개","suggested":true},{"id":"C0FAKECHAN3","name":"C0FAKECHAN3","link":"https://example.slack.com/archives/C0FAKECHAN3","reason":"최근 30일 내가 쓴 글 3개","suggested":true},{"id":"G0FAKEPRIV1","name":"proj-secret","link":"https://example.slack.com/archives/G0FAKEPRIV1","reason":"최근 30일 내가 쓴 글 1개","suggested":false}]
  """#

@Suite("onboard")
struct OnboardTests {
  @Test("arguments: a subcommand, discover's own options once each; anything else is a usage error")
  func parse() throws {
    #expect(try Onboard.parse(["status"]) == .init(sub: .status))
    #expect(try Onboard.parse(["login"]) == .init(sub: .login))
    #expect(try Onboard.parse(["discover"]) == .init(sub: .discover))
    #expect(try Onboard.parse(["discover", "--no-slack", "--model", "sonnet", "--no-repos"]) == .init(sub: .discover, slack: false, repos: false, model: "sonnet"))
    #expect(try Onboard.parse(["discover", "--model", "claude-sonnet-4-5"]).model == "claude-sonnet-4-5")
    for bad in [[], ["nope"], ["status", "--no-slack"], ["login", "--model", "x"], ["discover", "--model"], ["discover", "--model", "--no-slack"],
                ["discover", "--model", "a b"], ["discover", "--no-repos", "--no-repos"], ["discover", "extra"], ["--no-slack"]] {
      #expect(throws: Onboard.UsageError.self, "\(bad)") { try Onboard.parse(bad) }
    }
  }

  // MARK: status

  @Test("status: the owner's login with the connector env, the bot's with the sandbox env, gh; no token in .env")
  func statusNoToken() async throws {
    let r = try OnboardRig(claude: statusClaude, gh: ghLoggedIn, envFile: "APPROVER_USER_ID=U0FAKEOWNER\n")
    defer { r.remove() }
    let line = JSONWriter.stringify(await Onboard.status(r.ctx()))
    #expect(
      line
        == #"{"ok":true,"claude":{"path":"\#(r.claude)","version":"2.1.352 (Claude Code)","user":{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.com"},"bot":{"loggedIn":false,"authMethod":"none","token":false}},"gh":{"path":"\#(r.gh)","loggedIn":true}}"#)
    let auth = r.calls("claude").filter { $0.arguments == ["auth", "status", "--json"] }
    #expect(auth.count == 2 && r.calls("claude").filter { $0.arguments == ["--version"] }.count == 1)
    let user = try #require(auth.first { $0.environment["CLAUDE_CONFIG_DIR"] == nil })
    let bot = try #require(auth.first { $0.environment["CLAUDE_CONFIG_DIR"] != nil })
    // The owner's: their HOME, every secret stripped, the CLI's folder first on PATH.
    var userEnv = ChildEnvs.connector(env: r.env)
    userEnv["PATH"] = "\(r.stub.binDir):\(r.env["PATH"] ?? "")"
    #expect(sameEnv(user.environment, userEnv), "\(user.environment)")
    #expect(user.environment["HOME"] == r.home && user.environment["SLACK_USER_TOKEN"] == nil && real(user.cwd) == real(r.home))
    // The bot's: exactly the env answering runs get (ChildEnvs.bot), in the empty dir. No token here, so login mode:
    // the owner's HOME (macOS finds the keychain there) with the bot's own CLAUDE_CONFIG_DIR.
    #expect(sameEnv(bot.environment, ChildEnvs.bot(paths: r.root.paths, env: r.env)), "\(bot.environment)")
    #expect(bot.environment["HOME"] == r.env["HOME"] && bot.environment["CLAUDE_CONFIG_DIR"] == JSPath.join(r.root.paths.sandboxHome, ".claude"))
    #expect(real(bot.cwd) == real(JSPath.join(r.root.paths.sandboxHome, "empty")))
    #expect(r.calls("gh").map(\.arguments) == [["auth", "status", "--hostname", "github.com"]])
    #expect(r.calls("gh").first.map { $0.environment["SLACK_USER_TOKEN"] == nil } == true)
  }

  @Test("status: a token in .env is reported as a boolean only, and the bot's claude sees it; the owner's does not")
  func statusToken() async throws {
    let token = "sk-ant-oat01-FAKE-onboard-token-0123456789"
    let r = try OnboardRig(claude: statusClaude, gh: "exit 1", envFile: "CLAUDE_CODE_OAUTH_TOKEN=\(token)\n")
    defer { r.remove() }
    let line = JSONWriter.stringify(await Onboard.status(r.ctx()))
    #expect(
      line
        == #"{"ok":true,"claude":{"path":"\#(r.claude)","version":"2.1.352 (Claude Code)","user":{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.com"},"bot":{"loggedIn":true,"authMethod":"oauth_token","token":true}},"gh":{"path":"\#(r.gh)","loggedIn":false}}"#)
    #expect(!line.contains("FAKE-onboard-token"))
    let auth = r.calls("claude").filter { $0.arguments.first == "auth" }
    #expect(auth.contains { $0.environment["CLAUDE_CODE_OAUTH_TOKEN"] == token && $0.environment["CLAUDE_CONFIG_DIR"] != nil })
    #expect(auth.contains { $0.environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil && $0.environment["CLAUDE_CONFIG_DIR"] == nil })
    // An API key counts too; a token only in the process env does not (it is not the data root's).
    try FS.writeFile(r.root.paths.envFile, "ANTHROPIC_API_KEY=sk-ant-api03-FAKE\n")
    #expect(r.ctx().envFileHasToken())
    try FS.writeFile(r.root.paths.envFile, "CLAUDE_CODE_OAUTH_TOKEN=\n# ANTHROPIC_API_KEY=x\n")
    var shell = r
    shell.extra = ["CLAUDE_CODE_OAUTH_TOKEN": "FAKE-shell-token"]
    #expect(!shell.ctx().envFileHasToken())
  }

  @Test("status: no claude and no gh anywhere: nulls, never logged in")
  func statusNothing() async throws {
    let r = try OnboardRig()
    defer { r.remove() }
    #expect(
      JSONWriter.stringify(await Onboard.status(r.ctx()))
        == #"{"ok":true,"claude":{"path":null,"version":null,"user":{"loggedIn":false,"authMethod":"none","email":null},"bot":{"loggedIn":false,"authMethod":"none","token":false}},"gh":{"path":null,"loggedIn":false}}"#)
  }

  @Test("status: an answer without JSON reads by its exit code; anything else is unknown, never logged in")
  func statusUnclear() async throws {
    let r = try OnboardRig(claude: #"[ "$1" = "--version" ] && exit 1; [ -n "${CLAUDE_CONFIG_DIR-}" ] && { echo "Not logged in"; exit 1; }; echo "boom"; exit 3"#)
    defer { r.remove() }
    #expect(
      JSONWriter.stringify(await Onboard.status(r.ctx()))
        == #"{"ok":true,"claude":{"path":"\#(r.claude)","version":null,"user":{"loggedIn":false,"authMethod":"unknown","email":null},"bot":{"loggedIn":false,"authMethod":"none","token":false}},"gh":{"path":null,"loggedIn":false}}"#)
    #expect(OnboardCLI.parseAuthStatus(stdout: "{\n  \"loggedIn\": true\n}\n", exitCode: 0) == .init(loggedIn: true, authMethod: "unknown", email: nil))
    #expect(OnboardCLI.parseAuthStatus(stdout: "", exitCode: 0) == .init(loggedIn: true, authMethod: "unknown", email: nil))
    #expect(OnboardCLI.parseAuthStatus(stdout: "", exitCode: nil) == nil, "killed")
  }

  // MARK: discover (Slack)

  @Test("discover: one read-only connector run (argv, env, cwd, prompt), the model's facts checked into the contract")
  func discoverSlack() async throws {
    var r = try OnboardRig()
    defer { r.remove() }
    try r.stub.install("claude", extraScript: r.discoverClaude())
    try r.setRun([initEvent(), ["type": "assistant", "message": ["content": []]], result(modelOutput)])
    r.extra = ["CLAUDE_CODE_OAUTH_TOKEN": "FAKE-shell-token"]
    let guardBin = TestProducts.executable("slackme-guard") ?? "/nonexistent/slackme-guard"
    let line = JSONWriter.stringify(await Onboard.discover(r.ctx(guardBinary: guardBin), slack: true, repos: false, model: "haiku"))
    #expect(line == #"{"ok":true,"# + expectedSlack + #","repos":[],"problems":[]}"#)

    let calls = r.calls("claude")
    #expect(calls.map { $0.arguments.first ?? "" } == ["auth", "-p"], "the owner's login first, then one run")
    let run = try #require(calls.last)
    let settings = HookCommand.settingsJSON([HookCommand.guardHook(.send, matcher: "mcp__claude_ai_Slack__.*", binary: guardBin, dataRoot: r.root.paths.dataRoot)])
    let denied = [
      "Bash", "Edit", "Write", "MultiEdit", "NotebookEdit", "WebFetch", "WebSearch", "Agent", "Task", "Skill", "TodoWrite", "Read", "Grep", "Glob", "LS",
      "CronCreate", "CronDelete", "CronList", "EnterWorktree", "ExitWorktree", "ListAgents", "McpTaskCheck", "PushNotification", "RemoteTrigger",
      "ReportFindings", "ScheduleWakeup", "SendMessage", "TaskStop", "Workflow",
    ]
    #expect(
      run.arguments
        == ["-p", "--model", "haiku", "--output-format", "stream-json", "--verbose", "--permission-mode", "dontAsk", "--allowedTools",
          "mcp__claude_ai_Slack__slack_read_user_profile", "mcp__claude_ai_Slack__slack_search_public_and_private", "mcp__claude_ai_Slack__slack_search_public",
          "--disallowedTools"] + denied
        + ["--settings", settings, "--setting-sources", "project", "--no-session-persistence", "--json-schema", JSONWriter.stringify(OnboardSlack.schema)])
    // The owner's normal login: every secret stripped, their HOME; waits for the connectors; the empty state/mcp.
    var env = ChildEnvs.connector(env: r.env)
    env["PATH"] = "\(r.stub.binDir):\(r.env["PATH"] ?? "")"
    env["MCP_CONNECTION_NONBLOCKING"] = "false"
    #expect(sameEnv(run.environment, env), "\(run.environment)")
    #expect(run.environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil && run.environment["SLACK_USER_TOKEN"] == nil && run.environment["HOME"] == r.home)
    #expect(real(run.cwd) == real(r.root.paths.state("mcp")))
    var st = Darwin.stat()
    #expect(lstat(r.root.paths.state("mcp"), &st) == 0 && st.st_mode & 0o777 == 0o700)
    #expect(run.stdinText == OnboardSlack.prompt(after: "2026-11-01"))
    #expect(run.stdinText.contains(#"filters "from:<@OWNER> after:2026-11-01""#) && run.stdinText.contains(#"filters "with:<@OWNER> after:2026-11-01""#))

    // No write tool is ever allowed, and the run's own hook lets exactly its tools through (the built guard, no config).
    #expect(!OnboardSlack.tools.contains { $0.contains("send") || $0.contains("draft") || $0.contains("canvas") || $0.contains("list") || $0.contains("reaction") })
    if let bin = TestProducts.executable("slackme-guard") {
      let pre = try JSONParser.parse(settings)["hooks"]?["PreToolUse"]?.arrayValue?.first?["hooks"]?.arrayValue?.first?["command"]?.stringValue
      let preCommand = try #require(pre)
      let hook = try #require(HookCommand.parse(preCommand))
      #expect(hook.binary == bin && hook.sub == .send && hook.dataRoot == r.root.paths.dataRoot)
      let command = HookCommand.guardCommand(.send, binary: bin, dataRoot: r.root.paths.dataRoot)
      for t in OnboardSlack.tools {
        let h = try await ProcessRunner.run(ProcessSpec("/bin/sh", ["-c", command], environment: env, input: JSONWriter.stringify(["tool_name": .string("mcp__claude_ai_Slack__" + t), "tool_input": [:]]), timeout: .seconds(30)))
        #expect(h.exitCode == 0, "\(t): \(h.stderrText)")
      }
      for t in ["slack_send_message", "slack_send_message_draft", "slack_list_user_channels", "slack_create_canvas"] {
        let h = try await ProcessRunner.run(ProcessSpec("/bin/sh", ["-c", command], environment: env, input: JSONWriter.stringify(["tool_name": .string("mcp__claude_ai_Slack__" + t), "tool_input": ["channel_id": "C0FAKECHAN1", "message": "x"]]), timeout: .seconds(30)))
        #expect(h.exitCode == 2, "\(t)")
      }
    } else {
      Issue.record("slackme-guard is not built (swift build first)")
    }
  }

  @Test("discover: --model reaches the run; the window follows the owner's time zone")
  func discoverModel() async throws {
    let r = try OnboardRig()
    defer { r.remove() }
    try r.stub.install("claude", extraScript: r.discoverClaude())
    try r.setRun([initEvent(), result(modelOutput)])
    _ = await Onboard.run(try Onboard.parse(["discover", "--no-repos", "--model", "sonnet"]), r.ctx())
    #expect(r.calls("claude").last?.arguments.prefix(3) == ["-p", "--model", "sonnet"])
    _ = await Onboard.run(try Onboard.parse(["discover", "--no-repos"]), r.ctx())
    #expect(r.calls("claude").last?.arguments.prefix(3) == ["-p", "--model", OnboardSlack.defaultModel])
    #expect(OnboardSlack.after(nowMs: NOW, timeZone: TimeZone(identifier: "Asia/Seoul")!) == "2026-11-01")
    #expect(OnboardSlack.after(nowMs: NOW, timeZone: TimeZone(identifier: "America/Los_Angeles")!) == "2026-10-31")
  }

  @Test("discover: Slack not connected (init without the tools), not logged in, timeout, errors: fixed problem lines only")
  func discoverFailures() async throws {
    func discover(_ r: OnboardRig, timeout: Duration = .seconds(60)) async -> String {
      var c = r.ctx()
      c.discoverTimeout = timeout
      return JSONWriter.stringify(await Onboard.discover(c, slack: true, repos: false, model: "haiku"))
    }
    func expected(_ problem: String) -> String { #"{"ok":true,"profile":null,"channels":[],"repos":[],"problems":["\#(problem)"]}"# }
    let none: JSONValue = ["slackAvailable": false, "profile": ["userId": "", "name": "", "realName": "", "title": ""], "samplePermalink": "", "channels": []]

    let r = try OnboardRig()
    defer { r.remove() }
    try r.stub.install("claude", extraScript: r.discoverClaude())
    // The connector is not there: the init event says so, whatever the model claims.
    try r.setRun([initEvent(tools: ["ToolSearch"], slack: "needs-auth"), result(none)])
    #expect(await discover(r) == expected("claude.ai 설정 › 커넥터에서 Slack을 연결해 주세요"))
    try r.setRun([initEvent(tools: ["ToolSearch"])], raw: "")
    #expect(await discover(r) == expected("claude.ai 설정 › 커넥터에서 Slack을 연결해 주세요"), "init, then nothing")
    // Connected, but the run failed or said nothing usable.
    try r.setRun([initEvent(), result(nil, isError: true)])
    #expect(await discover(r) == expected("Slack에서 정보를 가져오지 못했어요 · 잠시 뒤 다시 해 주세요"))
    try r.setRun([], raw: "not json at all\nTraceback: secret-ish stderr text\n")
    #expect(await discover(r) == expected("Slack에서 정보를 가져오지 못했어요 · 잠시 뒤 다시 해 주세요"))
    try r.setRun([initEvent(), result(none)])
    #expect(await discover(r) == expected("Slack에서 정보를 가져오지 못했어요 · 잠시 뒤 다시 해 주세요"))
    try r.setRun([initEvent(), result("a string, not an object")])
    #expect(await discover(r) == expected("Slack에서 정보를 가져오지 못했어요 · 잠시 뒤 다시 해 주세요"))
    // A profile without a member id: the channels still come back, with a note.
    var noId = modelOutput.objectValue!
    noId["profile"] = ["userId": "alex", "name": "alex", "realName": "", "title": ""]
    try r.setRun([initEvent(), result(.object(noId))])
    let partial = try JSONParser.parse(await discover(r))
    #expect(partial["profile"] == .null && partial["channels"]?.arrayValue?.count == 4)
    #expect(partial["problems"] == ["Slack 프로필을 읽지 못했어요 · Slack 멤버 ID는 직접 넣어 주세요"])

    // Timeout.
    let slow = try OnboardRig()
    defer { slow.remove() }
    try slow.stub.install("claude", extraScript: slow.discoverClaude(sleep: 5))
    try slow.setRun([initEvent(), result(modelOutput)])
    #expect(await discover(slow, timeout: .seconds(1)) == expected("Slack에서 정보를 가져오는 데 시간이 너무 걸렸어요 · 잠시 뒤 다시 해 주세요"))

    // The owner is not logged in: no model run at all.
    let out = try OnboardRig()
    defer { out.remove() }
    try out.stub.install("claude", extraScript: out.discoverClaude(loggedOut: true))
    try out.setRun([initEvent(), result(modelOutput)])
    #expect(await discover(out) == expected("Claude Code에 로그인돼 있지 않아요 · 터미널에서 claude를 실행해 claude.ai 계정으로 로그인해 주세요"))
    #expect(out.calls("claude").map { $0.arguments.first ?? "" } == ["auth"])

    // No claude at all.
    let missing = try OnboardRig()
    defer { missing.remove() }
    #expect(await discover(missing) == expected("Claude Code(claude)를 찾지 못했어요 · 설치한 뒤 다시 해 주세요"))
  }

  @Test("discover: 12 channels listed at most, 5 suggested at most; no workspace address → Slack's redirect links")
  func discoverCaps() throws {
    var channels: [JSONValue] = []
    for i in 0..<15 { channels.append(work("C0FAKE\(String(format: "%04d", i))", "ch-\(i)", 20 - i, 0)) }
    let f = OnboardSlack.fromModel(["profile": ["userId": "W0FAKEOWNER", "name": "", "realName": "", "title": ""], "samplePermalink": "https://app.slack.com/client/T0FAKE/C0FAKE0000", "channels": .array(channels)])
    #expect(f.channels.count == 12 && f.channels.filter(\.suggested).count == 5 && f.channels.prefix(5).allSatisfy(\.suggested))
    #expect(f.channels.map(\.id) == (0..<12).map { "C0FAKE\(String(format: "%04d", $0))" })
    #expect(f.profile?.teamUrl == "" && f.channels[0].link == "https://slack.com/app_redirect?channel=C0FAKE0000")
    #expect(OnboardSlack.teamUrl(fromPermalink: "https://Example-Team.enterprise.slack.com/archives/C1/p1") == "https://example-team.enterprise.slack.com/")
    #expect(OnboardSlack.teamUrl(fromPermalink: "https://evil.example.com/https://x.slack.com/") == nil)
    #expect(OnboardSlack.channelName("# general", id: "C1") == " general" && OnboardSlack.channelName("##x", id: "C1") == "#x")
    #expect(OnboardSlack.count(.number(3.9)) == 3 && OnboardSlack.count(.number(-2)) == 0 && OnboardSlack.count(.string("7")) == 0 && OnboardSlack.count(.number(1e9)) == 9999)
    // Ties keep the model's order; questions to the owner weigh double.
    let t = OnboardSlack.fromModel(["channels": [work("C0FAKEAAAA1", "a", 4, 0), work("C0FAKEBBBB1", "b", 0, 2), work("C0FAKECCCC1", "c", 2, 1)]])
    #expect(t.channels.map(\.id) == ["C0FAKEBBBB1", "C0FAKECCCC1", "C0FAKEAAAA1"] && t.channels[0].reason == "최근 30일 나에게 온 질문 2개")
  }

  // MARK: discover (repos)

  @Test("repos: GitHub remotes in every shape normalise to https://github.com/<owner>/<repo>, which SaveInit and the app accept")
  func githubURLs() {
    let ok = [
      "git@github.com:example-org/alpha.git", "git@github.com:example-org/alpha", "https://github.com/example-org/alpha",
      "https://github.com/example-org/alpha.git/", "http://github.com/example-org/alpha", "https://fake-user:fake-token@github.com/example-org/alpha.git",
      "ssh://git@github.com/example-org/alpha.git", "ssh://git@ssh.github.com:443/example-org/alpha.git", "git://github.com/example-org/alpha.git",
      "git@github.com-work:example-org/alpha.git", "https://www.github.com/example-org/alpha", "github.com:example-org/alpha.git", "  git@GitHub.com:example-org/alpha.git\n",
    ]
    let saveInit = JSRegex(#"^https:\/\/github\.com\/([A-Za-z0-9._-]+)\/([A-Za-z0-9._-]+?)(?:\.git)?\/?$"#)
    for u in ok {
      let n = OnboardRepos.githubURL(u)
      #expect(n == "https://github.com/example-org/alpha", "\(u)")
      #expect(n.map(saveInit.test) == true)
    }
    for u in [
      "https://gitlab.com/example-org/alpha.git", "git@bitbucket.org:example-org/alpha.git", "https://github.com/example-org",
      "https://github.com/example-org/alpha/tree/main", "/srv/git/alpha", "https://github.example.com/example-org/alpha",
      "https://evil.example.com/github.com/example-org/alpha", "git@evilgithub.com:example-org/alpha", "https://github.com/../alpha", "",
    ] {
      #expect(OnboardRepos.githubURL(u) == nil, "\(u)")
    }
    #expect(OnboardRepos.pickRemote("remote.fork.url git@github.com:someone/alpha.git\nremote.origin.url https://github.com/example-org/alpha\n") == "https://github.com/example-org/alpha")
    #expect(OnboardRepos.pickRemote("remote.origin.url https://gitlab.example.com/x/alpha.git\nremote.up.stream.url git@github.com:example-org/alpha.git\n") == "https://github.com/example-org/alpha")
    #expect(OnboardRepos.pickRemote("remote.origin.url https://gitlab.example.com/x/alpha.git\n") == nil)
  }

  @Test("repos: 12 listed at most, the top 5 with own commits suggested; one per URL")
  func repoRanking() {
    let all = (0..<14).map { OnboardRepos.Repo(url: "https://github.com/example-org/r\($0)", localPath: "/x/r\($0)", commits: $0 < 6 ? 14 - $0 : 0, lastCommit: 100 - $0) }
    let ranked = OnboardRepos.rank(all + [OnboardRepos.Repo(url: "https://github.com/Example-Org/R0", localPath: "/x/clone-of-r0", commits: 1, lastCommit: 999)])
    #expect(ranked.count == 12 && ranked.filter(\.suggested).count == 5 && ranked[0].localPath == "/x/r0")
    #expect(ranked.map(\.reason).prefix(2) == ["최근 90일 내 커밋 14개", "최근 90일 내 커밋 13개"] && ranked[11].reason == "최근 90일 내 커밋 없음")
    #expect(!ranked[5].suggested && ranked[5].commits == 9, "the 6th with commits is listed, not suggested")
  }

  @Test("repos: a temp tree of real git repos: depth, skipped folders, remotes, the owner's commits by user.email, ranking")
  func repoScan() async throws {
    let t = try GitTree.make()
    defer { t.remove() }
    let owner = "owner@example.com"
    try FS.writeFile(JSPath.join(t.home, ".gitconfig"), "[user]\n\temail = \(owner)\n\tname = FAKE Owner\n")
    let alpha = try await t.repo("code/alpha", remotes: [("origin", "git@github.com:example-org/alpha.git")], commits: [(owner, 200), (owner, 40), (owner, 20), (owner, 10), ("other@example.com", 5)])
    _ = try await t.repo("code/alpha-copy", remotes: [("origin", "https://github.com/example-org/alpha")], commits: [(owner, 30)])
    let beta = try await t.repo("code/beta", remotes: [("origin", "https://github.com/Example-Org/beta.git/")], commits: [("other@example.com", 3), ("other@example.com", 1)])
    let gamma = try await t.repo(
      "dev/gamma", remotes: [("origin", "https://gitlab.example.com/x/gamma.git"), ("upstream", "ssh://git@github.com/example-org/gamma.git")],
      commits: [(owner, 60), (owner, 50)])
    let delta = try await t.repo("projects/team/sub/delta", remotes: [("origin", "git@github.com-work:example-org/delta.git")], commits: [(owner, 80)])
    let kappa = try await t.repo(
      "code/kappa", remotes: [("origin", "https://fake-user:fake-secret-token@github.com/example-org/kappa.git")],
      commits: [("me.alt@example.com", 15), ("me.alt@example.com", 14), (owner, 13)], email: "me.alt@example.com")
    // Never found: too deep, private, skipped, hidden, no remote, not GitHub, behind a link.
    _ = try await t.repo("deep/a/b/c", remotes: [("origin", "git@github.com:example-org/too-deep.git")], commits: [(owner, 1)])
    _ = try await t.repo("Documents/zeta", remotes: [("origin", "git@github.com:example-org/zeta.git")], commits: [(owner, 1)])
    _ = try await t.repo("code/node_modules/eta", remotes: [("origin", "git@github.com:example-org/eta.git")], commits: [(owner, 1)])
    _ = try await t.repo(".hidden/theta", remotes: [("origin", "git@github.com:example-org/theta.git")], commits: [(owner, 1)])
    _ = try await t.repo("Library/iota", remotes: [("origin", "git@github.com:example-org/iota.git")], commits: [(owner, 1)])
    _ = try await t.repo("code/lambda", remotes: [], commits: [(owner, 1)])
    _ = try await t.repo("code/mu", remotes: [("origin", "git@bitbucket.org:example-org/mu.git")], commits: [(owner, 1)])
    let outside = try await t.repo("../outside/omicron", remotes: [("origin", "git@github.com:example-org/omicron.git")], commits: [(owner, 1)])
    try FileManager.default.createSymbolicLink(atPath: JSPath.join(t.home, "code", "omicron-link"), withDestinationPath: outside)
    // A worktree: `.git` is a file there. Found, and the same remote as beta.
    try await t.git(beta, ["worktree", "add", "--quiet", JSPath.join(t.home, "work", "beta-wt")])
    // home itself as a dotfiles repo does not hide what is below it.
    try await t.git(t.home, ["init", "--quiet"])

    let trees = OnboardRepos.workTrees(roots: OnboardRepos.roots(home: t.home), home: t.home)
    #expect(Set(trees.map { real($0) }) == Set([alpha, JSPath.join(t.home, "code/alpha-copy"), beta, gamma, delta, kappa, JSPath.join(t.home, "code/lambda"), JSPath.join(t.home, "code/mu"), JSPath.join(t.home, "work/beta-wt")].map { real($0) }))

    var ctx = OnboardContext(
      paths: t.paths, env: BotEnv(["PATH": "/usr/bin:/bin", "HOME": t.home, "GIT_CONFIG_NOSYSTEM": "1"]), home: t.home, guardBinary: "/nonexistent",
      systemDirs: [], clock: FakeClock(NOW), timeZone: TimeZone(identifier: "UTC")!)
    ctx.progress = { _ in }
    let line = JSONWriter.stringify(await Onboard.discover(ctx, slack: false, repos: true, model: "haiku"))
    func repo(_ url: String, _ path: String, _ reason: String, _ suggested: Bool) -> String {
      #"{"url":"\#(url)","localPath":"\#(path)","reason":"\#(reason)","suggested":\#(suggested)}"#
    }
    let expected = [
      repo("https://github.com/example-org/alpha", alpha, "최근 90일 내 커밋 3개", true),
      repo("https://github.com/example-org/kappa", kappa, "최근 90일 내 커밋 2개", true),
      repo("https://github.com/example-org/gamma", gamma, "최근 90일 내 커밋 2개", true),
      repo("https://github.com/example-org/delta", delta, "최근 90일 내 커밋 1개", true),
      repo("https://github.com/Example-Org/beta", beta, "최근 90일 내 커밋 없음", false),
    ]
    #expect(line == #"{"ok":true,"profile":null,"channels":[],"repos":[\#(expected.joined(separator: ","))],"problems":[]}"#)
    #expect(!line.contains("fake-secret-token") && !line.contains("fake-user"))
  }

  @Test("repos: work trees but no git → a problem line; no work trees → nothing, and git is never needed")
  func repoNoGit() async throws {
    let t = try GitTree.make()
    defer { t.remove() }
    _ = try await t.repo("code/alpha", remotes: [("origin", "git@github.com:example-org/alpha.git")], commits: [("owner@example.com", 1)])
    let ctx = OnboardContext(paths: t.paths, env: BotEnv(["PATH": "/nonexistent", "HOME": t.home]), home: t.home, guardBinary: "/x", systemDirs: [], clock: FakeClock(NOW))
    #expect(JSONWriter.stringify(await Onboard.discover(ctx, slack: false, repos: true, model: "haiku")) == #"{"ok":true,"profile":null,"channels":[],"repos":[],"problems":["\#(OnboardRepos.noGit)"]}"#)
    var empty = ctx
    empty.repoRoots = [JSPath.join(t.base, "nothing-here")]
    #expect(JSONWriter.stringify(await Onboard.discover(empty, slack: false, repos: true, model: "haiku")) == #"{"ok":true,"profile":null,"channels":[],"repos":[],"problems":[]}"#)
  }

  @Test("discover: the Slack part failing still returns the repos, and the other way round")
  func discoverPartsIndependent() async throws {
    let t = try GitTree.make()
    defer { t.remove() }
    try FS.writeFile(JSPath.join(t.home, ".gitconfig"), "[user]\n\temail = owner@example.com\n")
    let alpha = try await t.repo("code/alpha", remotes: [("origin", "git@github.com:example-org/alpha.git")], commits: [("owner@example.com", 2)])
    let stub = try StubCLI()
    defer { stub.remove() }
    try stub.install("claude", extraScript: #"[ "$1" = "auth" ] && { echo '{"loggedIn":true,"authMethod":"claude.ai"}'; exit 0; }; echo garbage; exit 1"#)
    let ctx = OnboardContext(
      paths: t.paths, env: BotEnv(["PATH": stub.path(), "HOME": t.home, "GIT_CONFIG_NOSYSTEM": "1"]), home: t.home, guardBinary: "/x", systemDirs: [],
      clock: FakeClock(NOW))
    let both = try JSONParser.parse(JSONWriter.stringify(await Onboard.discover(ctx, slack: true, repos: true, model: "haiku")))
    #expect(both["profile"] == .null && both["problems"] == ["Slack에서 정보를 가져오지 못했어요 · 잠시 뒤 다시 해 주세요"])
    let first = both["repos"]?.arrayValue?.first
    #expect(first?["localPath"]?.stringValue == alpha && first?["suggested"] == true)
    let noSlack = try JSONParser.parse(JSONWriter.stringify(await Onboard.discover(ctx, slack: false, repos: true, model: "haiku")))
    #expect(noSlack["problems"] == [] && noSlack["repos"]?.arrayValue?.count == 1)
    #expect(stub.calls("claude").count == 2, "--no-slack runs no claude")
  }

  // MARK: login

  @Test("login: `claude auth login --claudeai` with the bot's sandbox env, its lines as progress, then auth status decides")
  func loginOK() async throws {
    let r = try OnboardRig(claude: loginClaude("ok"))
    defer { r.remove() }
    let lines = Lines()
    var ctx = r.ctx()
    ctx.progress = { lines.add($0) }
    #expect(JSONWriter.stringify(await Onboard.login(ctx)) == #"{"ok":true,"bot":{"loggedIn":true,"authMethod":"claude.ai"}}"#)
    let calls = r.calls("claude")
    #expect(calls.map(\.arguments) == [["auth", "login", "--claudeai"], ["auth", "status", "--json"]])
    let botEnv = ChildEnvs.bot(paths: r.root.paths, env: r.env)
    for c in calls {
      #expect(sameEnv(c.environment, botEnv), "\(c.environment)")
      #expect(real(c.cwd) == real(JSPath.join(r.root.paths.sandboxHome, "empty")) && c.stdin.isEmpty)
    }
    #expect(botEnv["HOME"] == r.env["HOME"] && botEnv["CLAUDE_CONFIG_DIR"] == JSPath.join(r.root.paths.sandboxHome, ".claude"))
    #expect(
      lines.all == [
        "onboard: 봇의 Claude 로그인 — 브라우저에서 승인해 주세요 (최대 5분)", "Opening browser to sign in…", "If the browser didn't open, visit:",
        "https://claude.ai/oauth/authorize?code=true&client_id=FAKE&state=FAKE", "Paste code here if prompted >",
      ])
    // Where the login landed is where the bot's `.login` runs (and `onboard status`) look.
    let status = try JSONParser.parse(JSONWriter.stringify(await Onboard.status(r.ctx())))
    #expect(status["claude"]?["bot"] == ["loggedIn": true, "authMethod": "claude.ai", "token": false])
  }

  @Test("login: a token in .env never reaches the login or its check (it would mask the stored login)")
  func loginWithToken() async throws {
    let r = try OnboardRig(claude: loginClaude("ok"), envFile: "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-FAKE-login-0123456789\n")
    defer { r.remove() }
    #expect(JSONWriter.stringify(await Onboard.login(r.ctx())) == #"{"ok":true,"bot":{"loggedIn":true,"authMethod":"claude.ai"}}"#)
    var noToken = r.env
    noToken["CLAUDE_CODE_OAUTH_TOKEN"] = nil
    for c in r.calls("claude") {
      #expect(c.environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil && sameEnv(c.environment, ChildEnvs.bot(paths: r.root.paths, env: noToken)))
    }
  }

  @Test("login: failed, finished without a login, timed out, cancelled, no claude: ok false with a fixed line")
  func loginFailures() async throws {
    func login(_ mode: String, timeout: Duration = .seconds(60)) async throws -> String {
      let r = try OnboardRig(claude: loginClaude(mode))
      defer { r.remove() }
      var ctx = r.ctx()
      ctx.loginTimeout = timeout
      return JSONWriter.stringify(await Onboard.login(ctx))
    }
    #expect(try await login("fail") == #"{"ok":false,"error":"로그인하지 못했어요 · 다시 해 주세요"}"#)
    #expect(try await login("noStore") == #"{"ok":false,"error":"로그인은 끝났지만 봇의 Claude가 로그인 상태가 아니에요 · 다시 해 주세요"}"#)
    #expect(try await login("slow", timeout: .seconds(1)) == #"{"ok":false,"error":"로그인이 시간 안에 끝나지 않았어요 · 다시 해 주세요"}"#)
    #expect(try await login("cancel") == #"{"ok":false,"error":"로그인을 취소했어요"}"#)
    let none = try OnboardRig()
    defer { none.remove() }
    #expect(JSONWriter.stringify(await Onboard.login(none.ctx())) == #"{"ok":false,"error":"Claude Code(claude)를 찾지 못했어요 · 설치한 뒤 다시 해 주세요"}"#)
  }

  @Test("the boot's login check: only claude's own \"loggedIn\": false counts as missing; asked with the sandbox env")
  func botLoginMissing() async throws {
    let r = try OnboardRig()
    defer { r.remove() }
    // A fresh stub's first run can be slow under a busy test run (macOS checks a new executable): a roomy timeout, except
    // where the timeout itself is the case.
    func missing(_ script: String, timeout: Duration = .seconds(30)) async throws -> Bool {
      try r.stub.install("claude", extraScript: script)
      return await OnboardCLI.botLoginMissing(claude: "claude", paths: r.root.paths, env: r.env, timeout: timeout)
    }
    #expect(try await missing(#"echo '{"loggedIn":false,"authMethod":"none"}'; exit 1"#))
    #expect(!(try await missing(#"echo '{"loggedIn":true,"authMethod":"claude.ai"}'"#)))
    #expect(!(try await missing("echo 'Not logged in'; exit 1")), "no JSON: not known to be missing")
    #expect(!(try await missing("sleep 5", timeout: .seconds(1))), "no answer in time")
    #expect(!(await OnboardCLI.botLoginMissing(claude: "/nonexistent/claude", paths: r.root.paths, env: r.env)), "cannot start")
    let c = try #require(r.calls("claude").first)
    #expect(c.arguments == ["auth", "status", "--json"] && sameEnv(c.environment, ChildEnvs.bot(paths: r.root.paths, env: r.env)))
  }

  @Test("the composition root asks for the bot's login only when the env has no token")
  @BotActor
  func assemblyLoginCheck() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let a = BotAssembly(executablePath: "/nonexistent/slackme-bot", home: root.base, processEnv: ["PATH": "/usr/bin:/bin"])
    let cfg = try root.config()
    #expect(try await a.makeParts(cfg: cfg, paths: root.paths, env: root.env()).claudeLoginMissing != nil)
    #expect(try await a.makeParts(cfg: cfg, paths: root.paths, env: root.env(["CLAUDE_CODE_OAUTH_TOKEN": "FAKE"])).claudeLoginMissing == nil)
    #expect(try await a.makeParts(cfg: cfg, paths: root.paths, env: root.env(["ANTHROPIC_API_KEY": "FAKE"])).claudeLoginMissing == nil)
  }

  @Test("the boot row: said once, cleared after a login, then the hook check may start")
  @BotActor
  func bootRow() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let missing = Flag(true)
    let llm = FakeLLM()
    let parts = BotParts(
      reader: FakeSlack(), poster: FakeSlack(), quick: llm, answer: llm, pack: NoPack(), guardCheck: FakeGuardSelfCheck([]),
      knowledge: FakeKnowledgeService(), review: FakeReviewService(), clock: FakeClock(NOW), claudeLoginMissing: { missing.value })
    let logs = LogLines()
    let loop = try await PollLoop.boot(
      cfg: try root.config(), paths: root.paths, env: root.env(["APPROVER_USER_ID": "U0FAKEOWNER"]), parts: parts, log: logs.log)
    let first = await loop.checkClaudeLogin()
    let again = await loop.checkClaudeLogin()
    #expect(!first && !again)
    #expect(logs.lines.filter { $0 == "[boot] Claude 연결이 필요해요 (설정 › Claude 연결)" }.count == 1, "\(logs.lines)")
    let row = StatusLine(label: "Claude 연결", value: "Claude 연결이 필요해요 (설정 › Claude 연결)", warn: true)
    #expect(try JSONParser.parse(try FS.readText(root.paths.state("health.json")))["packStatus"]?.arrayValue?.first == row.json)
    missing.value = false
    #expect(await loop.checkClaudeLogin())
    #expect(loop.claudeLoginLine == nil && logs.lines.last == "[boot] Claude 연결됨")
    #expect(try JSONParser.parse(try FS.readText(root.paths.state("health.json")))["packStatus"] == [])
    loop.stop()
  }

  // MARK: the built binary

  @Test("the built slackme-bot: onboard prints exactly one JSON line (exit 0); usage errors exit 2 with nothing on stdout; help lists it")
  func builtBinary() async throws {
    guard let bot = LaunchTests.builtBot else {
      Issue.record("slackme-bot is not built (swift build first)")
      return
    }
    let r = try OnboardRig(claude: statusClaude, gh: ghLoggedIn)
    defer { r.remove() }
    let code = JSPath.join(r.root.base, "code")
    try FS.mkdirp(code)
    let env = ["PATH": r.stub.path(), "HOME": r.home, "SLACKME_CODE_ROOT": code, "LANG": "en_US.UTF-8"]
    func run(_ args: [String]) async throws -> ProcessResult {
      try await ProcessRunner.run(ProcessSpec(bot, args, environment: env, cwd: r.root.base, timeout: .seconds(60), registry: nil))
    }
    let status = try await run(["onboard", "status", "--data-root", r.root.paths.dataRoot])
    #expect(status.exitCode == 0, "\(status.stderrText)")
    #expect(jsSplit(status.stdoutText, "\n") == [jsTrimEnd(status.stdoutText), ""], "one line, newline-terminated: \(status.stdoutText)")
    let j = try JSONParser.parse(status.stdoutText)
    #expect(j["ok"] == true && j["claude"]?["user"]?["authMethod"] == "claude.ai" && j["claude"]?["bot"]?["token"] == false && j["gh"]?["loggedIn"] == true)
    #expect(!FS.exists(JSPath.join(r.root.paths.dataRoot, "config")), "onboarding writes no config")
    for args in [["onboard"], ["onboard", "nope"], ["onboard", "status", "--no-slack"], ["onboard", "discover", "--model"], ["onboard", "discover", "--no-repos", "--no-repos"]] {
      let u = try await run(args + ["--data-root", r.root.paths.dataRoot])
      #expect(u.exitCode == 2 && u.stdoutText.isEmpty && u.stderrText.contains("onboard"), "\(args): \(u.stderrText)")
    }
    let help = try await run(["help"])
    #expect(help.stdoutText.contains("  onboard  status | discover [--no-slack] [--no-repos] [--model <m>] | login"))
  }

  @Test("the built slackme-bot: SIGTERM during onboard login (the app's cancel) stops claude and still prints its one line, exit 0")
  func builtBinaryLoginCancel() async throws {
    guard let bot = LaunchTests.builtBot else {
      Issue.record("slackme-bot is not built (swift build first)")
      return
    }
    let r = try OnboardRig(claude: loginClaude("slow"))
    defer { r.remove() }
    let code = JSPath.join(r.root.base, "code")
    try FS.mkdirp(code)
    let p = try ProcessRunner.start(
      ProcessSpec(
        bot, ["onboard", "login", "--data-root", r.root.paths.dataRoot], environment: ["PATH": r.stub.path(), "HOME": r.home, "SLACKME_CODE_ROOT": code],
        cwd: r.root.base, timeout: .seconds(60), registry: nil))
    p.closeStdin()
    let pidFile = JSPath.join(r.stub.root, "calls", "claude", "0", "pid")
    for _ in 0..<600 where !FS.exists(pidFile) { try await Task.sleep(for: .milliseconds(50)) }
    let claudePid = try #require(Int32(jsTrim((try? FS.readText(pidFile)) ?? "")), "claude never started")
    kill(p.pid, SIGTERM)
    let out = await p.wait()
    #expect(out.exitCode == 0 && out.signal == nil, "\(out.stderrText)")
    #expect(out.stdoutText == #"{"ok":false,"error":"로그인을 취소했어요"}"# + "\n")
    #expect(kill(claudePid, 0) != 0, "claude is gone")
  }
}

/// A Bool the tests flip while a closure reads it.
private final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var v: Bool
  init(_ v: Bool) { self.v = v }
  var value: Bool {
    get { lock.withLock { v } }
    set { lock.withLock { v = newValue } }
  }
}

/// A fixture HOME with real git repos (oldest commit first, as real history is: --since stops at older commits).
private struct GitTree {
  let base: String
  var home: String { JSPath.join(base, "home") }
  var paths: Paths { Paths(codeRoot: base, dataRoot: JSPath.join(base, "data"), stateDir: JSPath.join(base, "state")) }

  static func make() throws -> GitTree {
    let t = GitTree(base: try TempDataRoot.makeTempDir("slackme-onboard-git-"))
    try FS.mkdirp(t.home)
    return t
  }

  func git(_ cwd: String, _ args: [String], author: String? = nil, daysAgo: Int? = nil) async throws {
    var e = ["PATH": "/usr/bin:/bin", "HOME": home, "GIT_CONFIG_NOSYSTEM": "1"]
    if let author {
      e["GIT_AUTHOR_NAME"] = "FAKE"
      e["GIT_AUTHOR_EMAIL"] = author
      e["GIT_COMMITTER_NAME"] = "FAKE"
      e["GIT_COMMITTER_EMAIL"] = author
    }
    if let daysAgo {
      e["GIT_AUTHOR_DATE"] = "@\(NOW / 1000 - daysAgo * 86_400) +0000"
      e["GIT_COMMITTER_DATE"] = e["GIT_AUTHOR_DATE"]
    }
    let r = try await ProcessRunner.run(ProcessSpec("/usr/bin/git", args, environment: e, cwd: cwd, timeout: .seconds(60), registry: nil))
    guard r.exitCode == 0 else { throw BotError("git \(args.joined(separator: " ")): \(r.stderrText)") }
  }

  /// A work tree at home/<rel> with these remotes and commits (`daysAgo` before NOW); its path as the scan walks it.
  func repo(_ rel: String, remotes: [(String, String)], commits: [(String, Int)], email: String? = nil) async throws -> String {
    let dir = JSPath.resolve([home, rel], cwd: "/")
    try FS.mkdirp(dir)
    try await git(dir, ["init", "--quiet", "--initial-branch=main"])
    if let email { try await git(dir, ["config", "user.email", email]) }
    for (name, url) in remotes { try await git(dir, ["remote", "add", name, url]) }
    for (author, days) in commits.sorted(by: { $0.1 > $1.1 }) {
      try await git(dir, ["commit", "--quiet", "--allow-empty", "-m", "change"], author: author, daysAgo: days)
    }
    return dir
  }

  func remove() { FS.rm(base, recursive: true) }
}
