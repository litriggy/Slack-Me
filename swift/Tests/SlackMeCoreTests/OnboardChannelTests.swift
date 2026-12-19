// `slackme-bot onboard channel <link-or-id>…`: the link table (local, no model), the name lookup over the connector (the
// stub claude of slackme-test-stub, which runs the REAL send guard on each simulated read) or the Web API (a URLProtocol
// stub: nothing reaches Slack), and every way a lookup fails. Invented workspaces and ids only.
import Foundation
@testable import SlackMeCore
import SlackMeGuards
import SlackMeKit
import SlackMeSlack
import SlackMeTesting
import Testing
import os

private let NOT_A_CHANNEL = "채널 링크가 아니에요 · Slack에서 채널을 우클릭해 링크를 복사해 주세요"
private let DM = "DM은 채널로 추가할 수 없어요"
private let NOT_FOUND = "이름을 못 찾았어요 · ID로 저장해요"

/// The Slack Web API as a URLProtocol: every request is answered in-process by the rig's handler (the default refuses
/// everything), so no test can reach Slack.
private final class ChannelHTTP: URLProtocol, @unchecked Sendable {
  struct Seen: Sendable {
    var method: String
    var authorization: String
    var form: [String: String]
  }
  struct Answer: Sendable {
    var status = 200
    var headers: [String: String] = ["Content-Type": "application/json"]
    var body: JSONValue
  }
  typealias Handler = @Sendable (Seen) -> Answer
  static let refuse: Handler = { _ in Answer(body: ["ok": false, "error": "not_in_this_test"]) }
  private static let routes = OSAllocatedUnfairLock<[String: (handler: Handler, seen: [Seen])]>(initialState: [:])

  static func session(_ handler: @escaping Handler) -> (session: URLSession, id: String) {
    let id = UUID().uuidString
    routes.withLock { $0[id] = (handler, []) }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [ChannelHTTP.self]
    cfg.httpAdditionalHeaders = ["X-Stub-Id": id]
    return (URLSession(configuration: cfg), id)
  }
  static func seen(_ id: String) -> [Seen] { routes.withLock { $0[id]?.seen ?? [] } }
  static func drop(_ id: String) { routes.withLock { _ = $0.removeValue(forKey: id) } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    var body = request.httpBody ?? Data()
    if body.isEmpty, let stream = request.httpBodyStream {
      stream.open()
      var buf = [UInt8](repeating: 0, count: 65536)
      while true {
        let n = stream.read(&buf, maxLength: buf.count)
        if n <= 0 { break }
        body.append(contentsOf: buf[0..<n])
      }
      stream.close()
    }
    var form: [String: String] = [:]
    for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
      let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
      form[kv[0]] = kv.count > 1 ? kv[1] : ""
    }
    let seen = Seen(method: request.url?.lastPathComponent ?? "", authorization: request.value(forHTTPHeaderField: "Authorization") ?? "", form: form)
    let id = request.value(forHTTPHeaderField: "X-Stub-Id") ?? ""
    let handler = Self.routes.withLock { r -> Handler? in
      r[id]?.seen.append(seen)
      return r[id]?.handler
    }
    guard let handler else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    let a = handler(seen)
    let resp = HTTPURLResponse(url: request.url!, statusCode: a.status, httpVersion: "HTTP/1.1", headerFields: a.headers)!
    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(JSONWriter.stringify(a.body).utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

/// Progress lines a run reports.
private final class ProgressLines: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  var all: [String] { lock.withLock { stored } }
  func add(_ s: String) { lock.withLock { stored.append(s) } }
}

/// A data root (empty: before setup; or the fixture's, whose config has slack.workspaceUrl), stub CLIs first on PATH, a
/// fixture HOME, the Web API behind ChannelHTTP. The base env has no SLACK_USER_TOKEN: only `envFile` brings one.
private struct ChannelRig {
  let root: TempDataRoot
  let stub: StubCLI
  let home: String
  let session: URLSession
  let httpId: String
  let progress = ProgressLines()
  var extra: [String: String] = [:]

  init(fixture: Bool = false, envFile: String? = nil, http: @escaping ChannelHTTP.Handler = ChannelHTTP.refuse) throws {
    root = try TempDataRoot(copyFixture: fixture)
    stub = try StubCLI()
    home = JSPath.join(root.base, "home")
    try FS.mkdirp(home)
    if let envFile { try FS.writeFile(root.paths.envFile, envFile, mode: 0o600) }
    (session, httpId) = ChannelHTTP.session(http)
  }

  var env: BotEnv {
    var base = ["PATH": stub.path(), "HOME": home, "LANG": "en_US.UTF-8"]
    for (k, v) in extra { base[k] = v }
    return BotEnv.load(paths: root.paths, base: base)
  }

  func ctx(guardBinary: String = "/nonexistent/slackme-guard", timeout: Duration = .seconds(60)) -> OnboardContext {
    var c = OnboardContext(
      paths: root.paths, env: env, home: home, guardBinary: guardBinary, systemDirs: [], clock: FakeClock(0), timeZone: TimeZone(identifier: "UTC")!,
      progress: { [progress] in progress.add($0) })
    c.session = URLSessionBox(session)
    c.channelTimeout = timeout
    return c
  }

  func resolve(_ inputs: [String], guardBinary: String = "/nonexistent/slackme-guard", timeout: Duration = .seconds(60)) async -> String {
    JSONWriter.stringify(await Onboard.run(Onboard.Options(sub: .channel, inputs: inputs), ctx(guardBinary: guardBinary, timeout: timeout)))
  }

  var requests: [ChannelHTTP.Seen] { ChannelHTTP.seen(httpId) }
  func calls(_ name: String) -> [StubCall] { stub.calls(name) }

  /// A stub claude whose -p run prints run.out, after sleep.txt's seconds when it says some. Installed once per test:
  /// every new executable is checked by macOS on its first run, which is slow under a busy test run (and slows every
  /// other test's fresh stubs), so the cases change the files, not the stub.
  func installClaude() throws {
    func q(_ name: String) -> String { "'" + JSPath.join(stub.root, name).replacingOccurrences(of: "'", with: "'\\''") + "'" }
    try stub.install("claude", extraScript: #"[ "$1" = "-p" ] && { s=$(cat "# + q("sleep.txt") + #" 2>/dev/null); [ -n "$s" ] && sleep "$s"; cat "# + q("run.out") + "; exit 0; }; exit 99")
  }

  /// What the next -p run prints (stream-json lines, then `raw`), after `sleep` seconds.
  func setRun(_ lines: [JSONValue], raw: String = "", sleep: Int = 0) throws {
    try FS.writeFile(JSPath.join(stub.root, "run.out"), lines.map { JSONWriter.stringify($0) + "\n" }.joined() + raw)
    try FS.writeFile(JSPath.join(stub.root, "sleep.txt"), sleep > 0 ? "\(sleep)" : "")
  }

  func remove() {
    root.remove()
    stub.remove()
    ChannelHTTP.drop(httpId)
  }
}

private func initEvent(_ tools: [String] = ["ToolSearch", "mcp__claude_ai_Slack__slack_read_channel", "mcp__claude_ai_Slack__slack_search_public_and_private"]) -> JSONValue {
  ["type": "system", "subtype": "init", "tools": .array(tools.map { .string($0) })]
}

private func result(_ rows: [JSONValue]?, isError: Bool = false) -> JSONValue {
  var o: JSObject = ["type": "result", "subtype": isError ? "error_during_execution" : "success", "is_error": .bool(isError), "result": "", "total_cost_usd": 0.01]
  if let rows { o["structured_output"] = ["channels": .array(rows)] }
  return .object(o)
}

private func row(_ id: String, _ name: JSONValue, _ via: String = "read_channel") -> JSONValue {
  ["id": .string(id), "name": name, "via": .string(via)]
}

/// One contract entry, as the line prints it.
private func entry(_ input: String, id: String? = nil, name: String? = nil, team: String? = nil, problem: String? = nil) -> String {
  func s(_ v: String?) -> String { v.map { JSONWriter.stringify(.string($0)) } ?? "null" }
  let link = id.flatMap { id in team.map { "\($0)archives/\(id)" } }
  return #"{"input":\#(s(input)),"id":\#(s(id)),"name":\#(s(name)),"link":\#(s(link)),"teamUrl":\#(s(team)),"problem":\#(s(problem))}"#
}

private func line(_ entries: [String]) -> String { #"{"ok":true,"channels":["# + entries.joined(separator: ",") + "]}" }

/// The recorded env is the given one plus only what the stub's own shell adds.
private func sameEnv(_ recorded: [String: String], _ expected: [String: String]) -> Bool {
  let shell: Set<String> = ["PWD", "SHLVL", "_", "OLDPWD", "__CF_USER_TEXT_ENCODING"]
  return expected.allSatisfy { recorded[$0.key] == $0.value } && recorded.keys.allSatisfy { expected[$0] != nil || shell.contains($0) }
}

private func real(_ path: String) -> String { OnboardRepos.realPath(path) ?? path }

/// One test at a time: they start stub CLIs, and a burst of new executables at the start of a full run slows every
/// other test's first stub run (macOS checks each new executable).
@Suite("onboard channel", .serialized)
struct OnboardChannelTests {
  // MARK: the input

  @Test("links and ids: every Slack shape gives the id (and the workspace when the link shows it); DMs and the rest a problem")
  func linkTable() {
    let ex = "https://example.slack.com/"
    let table: [(String, String?, String?, String?)] = [
      // The desktop and web app's links: a channel, a message, a thread reply.
      ("https://example.slack.com/archives/C0FAKECHAN1", "C0FAKECHAN1", ex, nil),
      ("https://example.slack.com/archives/C0FAKECHAN1/", "C0FAKECHAN1", ex, nil),
      ("https://example.slack.com/archives/C0FAKECHAN1/p1764000000000100", "C0FAKECHAN1", ex, nil),
      ("https://example.slack.com/archives/C0FAKECHAN1/p1764000000000100?thread_ts=1764000000.000050&cid=C0FAKECHAN1", "C0FAKECHAN1", ex, nil),
      ("https://Example-Team.slack.com/archives/G0FAKEPRIV1#top", "G0FAKEPRIV1", "https://example-team.slack.com/", nil),
      ("https://example.enterprise.slack.com/archives/C0FAKECHAN1", "C0FAKECHAN1", "https://example.enterprise.slack.com/", nil),
      ("http://example.slack.com/archives/C0FAKECHAN1", "C0FAKECHAN1", ex, nil),
      ("example.slack.com/archives/C0FAKECHAN1", "C0FAKECHAN1", ex, nil),
      ("  https://example.slack.com/archives/C0FAKECHAN1 \n", "C0FAKECHAN1", ex, nil),
      ("<https://example.slack.com/archives/C0FAKECHAN1>", "C0FAKECHAN1", ex, nil),
      ("<https://example.slack.com/archives/C0FAKECHAN1|#team-backend>", "C0FAKECHAN1", ex, nil),
      ("https://slack.com/archives/C0FAKECHAN1", "C0FAKECHAN1", nil, nil),
      ("https://www.slack.com/archives/C0FAKECHAN1", "C0FAKECHAN1", nil, nil),
      // The browser client: no workspace address in it.
      ("https://app.slack.com/client/T0FAKETEAM/C0FAKECHAN1", "C0FAKECHAN1", nil, nil),
      ("https://app.slack.com/client/T0FAKETEAM/C0FAKECHAN1/thread/C0FAKECHAN1-1764000000.000100", "C0FAKECHAN1", nil, nil),
      ("https://app.slack.com/client/E0FAKEGRID/G0FAKEPRIV1?cdn_fallback=1", "G0FAKEPRIV1", nil, nil),
      // Slack's redirect and the desktop app's own link.
      ("https://slack.com/app_redirect?channel=C0FAKECHAN1", "C0FAKECHAN1", nil, nil),
      ("https://example.slack.com/app_redirect?team=T0FAKETEAM&channel=C0FAKECHAN1", "C0FAKECHAN1", ex, nil),
      ("slack://channel?team=T0FAKETEAM&id=C0FAKECHAN1", "C0FAKECHAN1", nil, nil),
      // Bare ids, SaveInit's shape.
      ("C0FAKECHAN1", "C0FAKECHAN1", nil, nil),
      ("G0FAKEPRIV1", "G0FAKEPRIV1", nil, nil),
      ("C0FAKEX", "C0FAKEX", nil, nil),
      // DMs.
      ("D0FAKEDM001", nil, nil, DM),
      ("https://example.slack.com/archives/D0FAKEDM001", nil, nil, DM),
      ("https://example.slack.com/archives/D0FAKEDM001/p1764000000000100", nil, nil, DM),
      ("https://app.slack.com/client/T0FAKETEAM/D0FAKEDM001", nil, nil, DM),
      ("slack://channel?team=T0FAKETEAM&id=D0FAKEDM001", nil, nil, DM),
      // Anything else.
      ("", nil, nil, NOT_A_CHANNEL),
      ("general", nil, nil, NOT_A_CHANNEL),
      ("#general", nil, nil, NOT_A_CHANNEL),
      ("c0fakechan1", nil, nil, NOT_A_CHANNEL),
      ("C0FAK", nil, nil, NOT_A_CHANNEL),
      ("C0FAKECHAN1C0FAKECHAN1X", nil, nil, NOT_A_CHANNEL),
      ("U0FAKEUSER1", nil, nil, NOT_A_CHANNEL),
      ("C0FAKECHAN1 C0FAKECHAN2", nil, nil, NOT_A_CHANNEL),
      ("https://example.slack.com/archives/U0FAKEUSER1", nil, nil, NOT_A_CHANNEL),
      ("https://example.slack.com/archives/C0FAKECHAN1x", nil, nil, NOT_A_CHANNEL),
      ("https://example.slack.com/archives/C0FAKECHAN1/details", nil, nil, NOT_A_CHANNEL),
      ("https://example.slack.com/team/U0FAKEUSER1", nil, nil, NOT_A_CHANNEL),
      ("https://example.slack.com/files/U0FAKEUSER1/F0FAKEFILE1/notes.txt", nil, nil, NOT_A_CHANNEL),
      ("https://evil.example.com/archives/C0FAKECHAN1", nil, nil, NOT_A_CHANNEL),
      ("https://slack.com.evil.example/archives/C0FAKECHAN1", nil, nil, NOT_A_CHANNEL),
      ("https://evil.example/slack.com/archives/C0FAKECHAN1", nil, nil, NOT_A_CHANNEL),
      ("https://a.example.slack.com/archives/C0FAKECHAN1", nil, nil, NOT_A_CHANNEL),
      ("ftp://example.slack.com/archives/C0FAKECHAN1", nil, nil, NOT_A_CHANNEL),
      ("https://app.slack.com/client/T0FAKETEAM/unreads", nil, nil, NOT_A_CHANNEL),
      ("https://app.slack.com/client/T0FAKETEAM", nil, nil, NOT_A_CHANNEL),
      ("<#C0FAKECHAN1|general>", nil, nil, NOT_A_CHANNEL),
      ("https://example.slack.com/archives/" + String(repeating: "C", count: 3000), nil, nil, NOT_A_CHANNEL),
    ]
    for (input, id, team, problem) in table {
      #expect(OnboardChannel.parse(input) == OnboardChannel.Parsed(input: input, id: id, teamUrl: team, problem: problem), "\(input)")
    }
    // The workspace address in SaveInit's workspaceUrl shape (it trims trailing slashes and wants lower case).
    #expect(OnboardChannel.teamUrl(workspaceUrl: "https://example.slack.com") == "https://example.slack.com/")
    #expect(OnboardChannel.teamUrl(workspaceUrl: " https://Example.slack.com// ") == "https://example.slack.com/")
    for bad in ["", "http://example.slack.com", "https://app.slack.com", "https://evil.example.com", "https://example.slack.com/archives", "https://x.slack.com.evil.example"] {
      #expect(OnboardChannel.teamUrl(workspaceUrl: bad) == nil, "\(bad)")
    }
  }

  @Test("names as SaveInit stores them: one line, no \"#\", trimmed, at most 80; nil when it cannot be a channel's name")
  func names() {
    #expect(OnboardChannel.name("#team-backend", id: "C0FAKECHAN1") == "team-backend")
    #expect(OnboardChannel.name("  # dev-help \n", id: "C0FAKECHAN1") == "dev-help")
    #expect(OnboardChannel.name("개발-질문", id: "C0FAKECHAN1") == "개발-질문")
    #expect(OnboardChannel.name(String(repeating: "a", count: 90), id: "C0FAKECHAN1") == String(repeating: "a", count: 80))
    for bad in ["", "  ", "#", "C0FAKECHAN1", "#C0FAKECHAN1", "team backend", "line\nbreak", "##x", "a#b", "tab\tx", "bell\u{7}"] {
      #expect(OnboardChannel.name(bad, id: "C0FAKECHAN1") == nil, "\(bad)")
    }
    // What the name rule gives back, SaveInit stores unchanged.
    let n = OnboardChannel.name("  #proj-x ", id: "C0FAKECHAN1") ?? ""
    #expect(n == jsTrim(n) && !jsStartsWith(n, "#") && jsLength(n) <= 80)
  }

  @Test("arguments: channel takes one or more links or ids (no upper bound) and no option")
  func parseArgs() throws {
    #expect(try Onboard.parse(["channel", "C0FAKECHAN1", "https://example.slack.com/archives/G0FAKEPRIV1"])
      == .init(sub: .channel, inputs: ["C0FAKECHAN1", "https://example.slack.com/archives/G0FAKEPRIV1"]))
    #expect(try Onboard.parse(["channel", "", "-x"]).inputs == ["", "-x"], "an empty or odd input is the entry's problem, not a usage error")
    #expect(try Onboard.parse(["channel"] + Array(repeating: "C0FAKECHAN1", count: 50)).inputs.count == 50)
    for bad in [["channel"], ["channel", "--model", "haiku"], ["channel", "C0FAKECHAN1", "--no-slack"], ["channel", "--"]] {
      #expect(throws: Onboard.UsageError.self, "\(bad)") { try Onboard.parse(bad) }
    }
  }

  // MARK: the connector

  @Test("connector: ONE read-only run for the unique ids (argv, env, cwd, prompt); the real guard lets each read through")
  func connectorRun() async throws {
    guard let stubBin = TestProducts.executable("slackme-test-stub"), let guardBin = TestProducts.executable("slackme-guard") else {
      Issue.record("slackme-test-stub / slackme-guard are not built (swift build first)")
      return
    }
    var r = try ChannelRig()
    defer { r.remove() }
    // Secrets in the shell's env: the run must not see them, and a bot token is no reason for the Web API.
    r.extra = ["CLAUDE_CODE_OAUTH_TOKEN": "FAKE-shell-token", "SLACK_BOT_TOKEN": "xoxb-FAKE-shell"]
    let world = JSPath.join(r.stub.root, "world")
    try FS.mkdirp(world)
    try FS.writeFile(
      JSPath.join(world, "world.json"),
      JSONWriter.stringify(["channelNames": ["C0FAKECHAN1": "team-backend", "G0FAKEPRIV1": "proj-secret", "C0FAKEKOR01": "개발-질문"]]))
    try r.stub.install("claude", extraScript: "exec '\(stubBin)' claude '\(world)' \"$c\"")

    let link = "https://example.slack.com/archives/C0FAKECHAN1/p1764000000000100?thread_ts=1764000000.000050&cid=C0FAKECHAN1"
    let app = "https://app.slack.com/client/T0FAKETEAM/C0FAKEKOR01"
    let gone = "https://example.slack.com/archives/C0FAKEGONE1"
    let out = await r.resolve([link, "G0FAKEPRIV1", app, gone, "D0FAKEDM001", "#general", " C0FAKECHAN1 "], guardBinary: guardBin)
    let ex = "https://example.slack.com/"
    #expect(
      out
        == line([
          entry(link, id: "C0FAKECHAN1", name: "team-backend", team: ex), entry("G0FAKEPRIV1", id: "G0FAKEPRIV1", name: "proj-secret"),
          entry(app, id: "C0FAKEKOR01", name: "개발-질문"), entry(gone, id: "C0FAKEGONE1", team: ex, problem: NOT_FOUND),
          entry("D0FAKEDM001", problem: DM), entry("#general", problem: NOT_A_CHANNEL), entry(" C0FAKECHAN1 ", id: "C0FAKECHAN1", name: "team-backend"),
        ]))

    let calls = r.calls("claude")
    #expect(calls.count == 1, "one run for every id")
    let run = try #require(calls.first)
    let settings = HookCommand.settingsJSON([HookCommand.guardHook(.send, matcher: "mcp__claude_ai_Slack__.*", binary: guardBin, dataRoot: r.root.paths.dataRoot)])
    let denied = [
      "Bash", "Edit", "Write", "MultiEdit", "NotebookEdit", "WebFetch", "WebSearch", "Agent", "Task", "Skill", "TodoWrite", "Read", "Grep", "Glob", "LS",
      "CronCreate", "CronDelete", "CronList", "EnterWorktree", "ExitWorktree", "ListAgents", "McpTaskCheck", "PushNotification", "RemoteTrigger",
      "ReportFindings", "ScheduleWakeup", "SendMessage", "TaskStop", "Workflow",
    ]
    #expect(
      run.arguments
        == ["-p", "--model", "haiku", "--output-format", "stream-json", "--verbose", "--permission-mode", "dontAsk", "--allowedTools",
          "mcp__claude_ai_Slack__slack_read_channel", "mcp__claude_ai_Slack__slack_search_public_and_private", "--disallowedTools"] + denied
        + ["--settings", settings, "--setting-sources", "project", "--no-session-persistence", "--json-schema", JSONWriter.stringify(OnboardChannel.schema)])
    // Only Slack reads the send guard already lets through; nothing that writes.
    #expect(OnboardChannel.tools.allSatisfy { SendPolicy.reads.contains($0) })
    // The owner's normal login: every secret stripped, their HOME; waits for the connectors; the empty state/mcp.
    var env = ChildEnvs.connector(env: r.env)
    env["PATH"] = "\(r.stub.binDir):\(r.env["PATH"] ?? "")"
    env["MCP_CONNECTION_NONBLOCKING"] = "false"
    #expect(sameEnv(run.environment, env), "\(run.environment)")
    #expect(run.environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil && run.environment["SLACK_BOT_TOKEN"] == nil && run.environment["HOME"] == r.home)
    #expect(real(run.cwd) == real(r.root.paths.state("mcp")))
    var st = Darwin.stat()
    #expect(lstat(r.root.paths.state("mcp"), &st) == 0 && st.st_mode & 0o777 == 0o700)
    #expect(run.stdinText == OnboardChannel.prompt(ids: ["C0FAKECHAN1", "G0FAKEPRIV1", "C0FAKEKOR01", "C0FAKEGONE1"]))
    #expect(run.stdinText.contains("slack_read_channel with channel_id <the id>, limit 1") && run.stdinText.contains(#"filters "in:<#ID>""#))
    // The REAL hook (slackme-guard, no config here) ran on the simulated reads and let them through.
    #expect(jsTrim((try? FS.readText(JSPath.join(r.stub.root, "calls", "claude", "0", "hook.code"))) ?? "") == "0")
    #expect(r.requests.isEmpty, "no Web API without a user token")
    #expect(r.progress.all.contains("onboard: 채널 이름 3/4개 (read_channel 3 · search 0)"), "\(r.progress.all)")
    #expect(!FS.exists(r.root.paths.configFile), "onboarding writes no config")

    // The same world without the Slack connector: the init line lists no Slack tool, so no name counts.
    try FS.writeFile(JSPath.join(world, "world.json"), JSONWriter.stringify(["slackConnected": false, "channelNames": ["C0FAKECHAN1": "team-backend"]]))
    #expect(await r.resolve(["C0FAKECHAN1"], guardBinary: guardBin) == line([entry("C0FAKECHAN1", id: "C0FAKECHAN1", problem: NOT_FOUND)]))
    #expect(r.calls("claude").count == 2 && r.progress.all.contains("onboard channel: claude.ai 설정 › 커넥터에서 Slack을 연결해 주세요"))
  }

  @Test("connector: the model's rows are checked: asked ids only, the first row of each, names that can be names; mpdm- is a DM")
  func connectorRows() async throws {
    let r = try ChannelRig()
    defer { r.remove() }
    try r.installClaude()
    try r.setRun([
      initEvent(),
      result([
        row(" C0FAKECHAN1 ", "#team-backend"), row("C0FAKECHAN1", "other", "search"), row("C0FAKECHAN2", "C0FAKECHAN2"), row("C0FAKECHAN3", "team backend"),
        row("G0FAKEMPDM1", "mpdm-alex--kim-1"), row("C0FAKEUNASK", "secret-room"), row("C0FAKECHAN4", 7, "search"), row("C0FAKECHAN5", "  #dev-help\n", "search"),
      ]),
    ])
    let ids = ["C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN3", "G0FAKEMPDM1", "C0FAKECHAN4", "C0FAKECHAN5"]
    let out = await r.resolve(ids)
    #expect(
      out
        == line([
          entry("C0FAKECHAN1", id: "C0FAKECHAN1", name: "team-backend"), entry("C0FAKECHAN2", id: "C0FAKECHAN2", problem: NOT_FOUND),
          entry("C0FAKECHAN3", id: "C0FAKECHAN3", problem: NOT_FOUND), entry("G0FAKEMPDM1", problem: DM),
          entry("C0FAKECHAN4", id: "C0FAKECHAN4", problem: NOT_FOUND), entry("C0FAKECHAN5", id: "C0FAKECHAN5", name: "dev-help"),
        ]))
    #expect(!out.contains("secret-room") && !out.contains("other"))
    #expect(r.progress.all.last == "onboard: 채널 이름 2/6개 (read_channel 1 · search 1)", "\(r.progress.all)")
  }

  @Test("connector: the config's workspace places a bare id; a link's own workspace wins")
  func connectorConfigTeam() async throws {
    let r = try ChannelRig(fixture: true)
    defer { r.remove() }
    #expect(try r.root.config().slack.workspaceUrl == "https://example.slack.com")
    try r.installClaude()
    try r.setRun([initEvent(), result([row("C0FAKECHAN1", "team-backend"), row("C0FAKECHAN2", "")])])
    let other = "https://example-other.slack.com/archives/C0FAKECHAN2"
    #expect(
      await r.resolve(["C0FAKECHAN1", other])
        == line([
          entry("C0FAKECHAN1", id: "C0FAKECHAN1", name: "team-backend", team: "https://example.slack.com/"),
          entry(other, id: "C0FAKECHAN2", team: "https://example-other.slack.com/", problem: NOT_FOUND),
        ]))
  }

  @Test("connector: Slack not connected, an error, garbage, a timeout, no claude: every name null with the problem, never a failure")
  func connectorFailures() async throws {
    let inputs = ["https://example.slack.com/archives/C0FAKECHAN1", "G0FAKEPRIV1", "nope"]
    let expected = line([
      entry(inputs[0], id: "C0FAKECHAN1", team: "https://example.slack.com/", problem: NOT_FOUND), entry("G0FAKEPRIV1", id: "G0FAKEPRIV1", problem: NOT_FOUND),
      entry("nope", problem: NOT_A_CHANNEL),
    ])
    let names = [row("C0FAKECHAN1", "team-backend"), row("G0FAKEPRIV1", "proj-secret")]
    let r = try ChannelRig()
    defer { r.remove() }
    try r.installClaude()
    func check(_ lines: [JSONValue], raw: String = "", sleep: Int = 0, timeout: Duration = .seconds(60), cause: String) async throws {
      let (calls, said) = (r.calls("claude").count, r.progress.all.count)
      try r.setRun(lines, raw: raw, sleep: sleep)
      #expect(await r.resolve(inputs, timeout: timeout) == expected, "\(cause)")
      // Under a busy test run the stub may not get to record the call before a short timeout stops it.
      let ran = r.calls("claude").count - calls
      #expect(sleep > 0 ? ran <= 1 : ran == 1, "\(cause)")
      let progress = Array(r.progress.all.dropFirst(said))
      #expect(progress.contains("onboard channel: \(cause)"), "\(progress)")
      #expect(!progress.joined().contains("secret-ish"), "stderr never quotes the run")
    }
    // The init event says the Slack tool is not there: whatever names the model gives are not real.
    try await check([initEvent(["ToolSearch"]), result(names)], cause: "claude.ai 설정 › 커넥터에서 Slack을 연결해 주세요")
    try await check([initEvent(), result(nil, isError: true)], cause: "Slack에서 채널 이름을 가져오지 못했어요")
    try await check([initEvent(), result(nil)], cause: "Slack에서 채널 이름을 가져오지 못했어요")
    try await check([], raw: "not json\nTraceback: secret-ish stderr text\n", cause: "Slack에서 채널 이름을 가져오지 못했어요")
    try await check([initEvent(), result(names)], sleep: 5, timeout: .seconds(1), cause: "Slack에서 채널 이름을 가져오는 데 시간이 너무 걸렸어요")

    // No claude anywhere: no run, the same entries.
    let none = try ChannelRig()
    defer { none.remove() }
    #expect(await none.resolve(inputs) == expected)
    #expect(none.progress.all == ["onboard channel: Claude Code(claude)를 찾지 못했어요 · 설치한 뒤 다시 해 주세요"])

    // Nothing to look up: no run at all.
    try r.setRun([initEvent(), result(names)])
    let (calls, said) = (r.calls("claude").count, r.progress.all.count)
    #expect(await r.resolve(["D0FAKEDM001", "nope"]) == line([entry("D0FAKEDM001", problem: DM), entry("nope", problem: NOT_A_CHANNEL)]))
    #expect(r.calls("claude").count == calls && r.progress.all.count == said)
  }

  @Test("more than 20 distinct ids: names for the first 20 (one run, one request each); the rest keep their id, without a name")
  func lookupBound() async throws {
    let ids = (1...22).map { "C0FAKE\(String(format: "%05d", $0))" }
    let r = try ChannelRig()
    defer { r.remove() }
    try r.installClaude()
    try r.setRun([initEvent(), result(ids.map { row($0, .string("ch-\($0.suffix(2))")) })])
    let out = try JSONParser.parse(await r.resolve(["https://example.slack.com/archives/C0FAKE00022"] + ids))
    let entries = out["channels"]?.arrayValue ?? []
    #expect(entries.count == 23)
    // The first 20 distinct ids in input order: C0FAKE00022 (the link) and C0FAKE00001…C0FAKE00019.
    let asked = ["C0FAKE00022"] + ids.prefix(19)
    #expect(try #require(r.calls("claude").first).stdinText == OnboardChannel.prompt(ids: asked))
    #expect(entries[0]["name"] == "ch-22" && entries[1]["name"] == "ch-01" && entries[19]["name"] == "ch-19")
    #expect(entries[20]["id"] == "C0FAKE00020" && entries[20]["name"] == .null && entries[20]["problem"] == .string(NOT_FOUND))
    #expect(entries[22]["name"] == "ch-22", "a repeat of an id looked up gets its name")
    #expect(r.progress.all.first == "onboard channel: 이름은 한 번에 20개까지 찾아요 · 나머지 2개는 ID로 저장해요", "\(r.progress.all)")

    // The Web API the same way: one conversations.info per looked-up id.
    let web = try ChannelRig(envFile: "SLACK_USER_TOKEN=xoxp-FAKE-0000-bound\n") { req in
      .init(body: ["ok": true, "channel": ["id": .string(req.form["channel"] ?? ""), "name": .string("ch-" + (req.form["channel"] ?? "").suffix(2))]])
    }
    defer { web.remove() }
    let line = try JSONParser.parse(await web.resolve(ids))
    #expect(web.requests.filter { $0.method == "conversations.info" }.compactMap { $0.form["channel"] } == Array(ids.prefix(20)))
    #expect(line["channels"]?.arrayValue?.last?["name"] == .null)
  }

  // MARK: the Web API

  @Test("Web API: with the owner's user token, conversations.info per id (no model run); auth.test places a bare id it found")
  func webAPI() async throws {
    let token = "xoxp-FAKE-0000-onboard-channel"
    let r = try ChannelRig(envFile: "SLACK_USER_TOKEN=\(token)\n") { req in
      switch (req.method, req.form["channel"]) {
      case ("conversations.info", "C0FAKECHAN1"?):
        return .init(body: ["ok": true, "channel": ["id": "C0FAKECHAN1", "name": "team-backend", "is_channel": true, "is_private": false]])
      case ("conversations.info", "G0FAKEPRIV1"?):
        return .init(body: ["ok": true, "channel": ["id": "G0FAKEPRIV1", "name": "개발-질문", "is_group": true, "is_private": true]])
      case ("conversations.info", "G0FAKEMPDM1"?):
        return .init(body: ["ok": true, "channel": ["id": "G0FAKEMPDM1", "name": "mpdm-alex--kim-1", "is_mpim": true]])
      case ("conversations.info", "C0FAKESLOW1"?):
        return .init(status: 429, headers: ["Retry-After": "30"], body: ["ok": false, "error": "ratelimited"])
      case ("conversations.info", _):
        return .init(body: ["ok": false, "error": "channel_not_found"])
      case ("auth.test", _):
        return .init(body: ["ok": true, "url": "https://example.slack.com/", "team_id": "T0FAKETEAM", "user_id": "U0FAKEOWNER"])
      default:
        return .init(body: ["ok": false, "error": "unknown_method"])
      }
    }
    defer { r.remove() }
    let gone = "https://example-team.slack.com/archives/C0FAKEGONE1"
    let started = Date()
    let out = await r.resolve(["C0FAKECHAN1", gone, "G0FAKEMPDM1", "https://app.slack.com/client/T0FAKETEAM/G0FAKEPRIV1", "C0FAKESLOW1", "D0FAKEDM001"])
    let ex = "https://example.slack.com/"
    #expect(
      out
        == line([
          entry("C0FAKECHAN1", id: "C0FAKECHAN1", name: "team-backend", team: ex),
          entry(gone, id: "C0FAKEGONE1", team: "https://example-team.slack.com/", problem: NOT_FOUND), entry("G0FAKEMPDM1", problem: DM),
          entry("https://app.slack.com/client/T0FAKETEAM/G0FAKEPRIV1", id: "G0FAKEPRIV1", name: "개발-질문", team: ex),
          entry("C0FAKESLOW1", id: "C0FAKESLOW1", problem: NOT_FOUND), entry("D0FAKEDM001", problem: DM),
        ]))
    #expect(Date().timeIntervalSince(started) < 10, "a 429 past the short budget is not waited out")
    #expect(r.progress.all == ["onboard: Slack Web API로 채널 이름을 찾는 중… (5개)"], "no model run: \(r.progress.all)")
    #expect(r.requests.map(\.method) == ["conversations.info", "conversations.info", "conversations.info", "conversations.info", "conversations.info", "auth.test"])
    #expect(r.requests.compactMap { $0.form["channel"] } == ["C0FAKECHAN1", "C0FAKEGONE1", "G0FAKEMPDM1", "G0FAKEPRIV1", "C0FAKESLOW1"])
    #expect(r.requests.allSatisfy { $0.authorization == "Bearer \(token)" })
    #expect(!out.contains(token) && !r.progress.all.joined().contains(token))

    // Every channel placed by its link (or found by nobody): no auth.test.
    let placed = try ChannelRig(envFile: "SLACK_USER_TOKEN=\(token)\n") { req in
      req.method == "conversations.info" ? .init(body: ["ok": true, "channel": ["id": "C0FAKECHAN1", "name": "team-backend"]]) : .init(body: ["ok": false, "error": "invalid_auth"])
    }
    defer { placed.remove() }
    _ = await placed.resolve(["https://example.slack.com/archives/C0FAKECHAN1"])
    #expect(placed.requests.map(\.method) == ["conversations.info"])
  }

  @Test("Web API: a revoked token or no network is a name not found; a token that is no user token means the connector run")
  func webAPIFailures() async throws {
    let r = try ChannelRig(envFile: "SLACK_USER_TOKEN=xoxp-FAKE-revoked\n") { _ in .init(body: ["ok": false, "error": "token_revoked"]) }
    defer { r.remove() }
    #expect(await r.resolve(["C0FAKECHAN1"]) == line([entry("C0FAKECHAN1", id: "C0FAKECHAN1", problem: NOT_FOUND)]))
    #expect(r.requests.map(\.method) == ["conversations.info"])

    let bot = try ChannelRig(envFile: "SLACK_USER_TOKEN=xoxb-FAKE-not-a-user-token\n")
    defer { bot.remove() }
    try bot.installClaude()
    try bot.setRun([initEvent(), result([row("C0FAKECHAN1", "team-backend")])])
    #expect(await bot.resolve(["C0FAKECHAN1"]) == line([entry("C0FAKECHAN1", id: "C0FAKECHAN1", name: "team-backend")]))
    #expect(bot.requests.isEmpty && bot.calls("claude").count == 1)
    #expect(bot.calls("claude").first?.environment.keys.contains { $0.hasPrefix("SLACK_") } == false)
  }

  // MARK: the built binary

  @Test("the built slackme-bot: onboard channel prints exactly one JSON line (exit 0); usage errors exit 2 with nothing on stdout")
  func builtBinary() async throws {
    guard let bot = LaunchTests.builtBot else {
      Issue.record("slackme-bot is not built (swift build first)")
      return
    }
    let r = try ChannelRig()
    defer { r.remove() }
    let code = JSPath.join(r.root.base, "code")
    try FS.mkdirp(code)
    let env = ["PATH": r.stub.path(), "HOME": r.home, "SLACKME_CODE_ROOT": code, "LANG": "en_US.UTF-8"]
    func run(_ args: [String]) async throws -> ProcessResult {
      try await ProcessRunner.run(ProcessSpec(bot, args + ["--data-root", r.root.paths.dataRoot], environment: env, cwd: r.root.base, timeout: .seconds(60), registry: nil))
    }
    // Inputs that need no lookup: nothing is run, the line comes back at once.
    let ok = try await run(["onboard", "channel", "https://example.slack.com/archives/D0FAKEDM001", "nope"])
    #expect(ok.exitCode == 0, "\(ok.stderrText)")
    #expect(
      ok.stdoutText
        == line([entry("https://example.slack.com/archives/D0FAKEDM001", problem: DM), entry("nope", problem: NOT_A_CHANNEL)]) + "\n")
    #expect(!FS.exists(JSPath.join(r.root.paths.dataRoot, "config")), "onboarding writes no config")
    for args in [["onboard", "channel"], ["onboard", "channel", "--model", "haiku"]] {
      let u = try await run(args)
      #expect(u.exitCode == 2 && u.stdoutText.isEmpty && u.stderrText.contains("onboard channel"), "\(args): \(u.stderrText)")
    }
    // Many inputs are no usage error (an older bot without `channel` is the one that exits 2).
    let many = try await run(["onboard", "channel"] + Array(repeating: "nope", count: 25))
    #expect(many.exitCode == 0 && jsSplit(many.stdoutText, "\n").count == 2)
    #expect(try JSONParser.parse(many.stdoutText)["channels"]?.arrayValue?.count == 25)
    let help = try await ProcessRunner.run(ProcessSpec(bot, ["help"], environment: env, cwd: r.root.base, timeout: .seconds(60), registry: nil))
    #expect(help.stdoutText.contains("| login | channel <link-or-id>…"))
  }
}
