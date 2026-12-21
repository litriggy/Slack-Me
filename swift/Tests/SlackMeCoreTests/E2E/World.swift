// One scratch install driven through the REAL composition root (BotAssembly → BotParts → PollLoop): the staged code
// root (templates), a temp data root with its own config (stub MCP servers in mcpServers: LocalPack) and .env, stub
// claude/gh first on the bot's PATH, the built slackme-guard beside a pretend executable, and (Web API) the
// URLProtocol Slack. Only the review ANALYSIS is stood in (WorkerImpl.runReview: a clean result); the GitHub poster,
// the Docs writer and the site publisher are the real ones, talking to the stubs.
import Foundation
import os
@testable import SlackMeCore
import SlackMeKit
import SlackMePack
import SlackMeReview
import SlackMeSlack
import SlackMeTesting
import Testing

let E2E_OWNER = "UFAKE00001"
let E2E_COLLEAGUE = "UFAKE00002"

@BotActor
final class E2EWorld {
  enum Transport: String { case connector, webapi }

  let shadow: Bool
  let transport: Transport
  let root: TempDataRoot
  let stub: StubCLI
  let home: String
  /// What the stub MCP servers received (one JSON line per message, with the server's environment).
  let packLog: String
  /// The stub MCP servers' script.
  let mcpScript: String
  /// The tx server's key file (its secretEnv, from .env).
  let keyFile: String
  /// The world's start: real time (whole seconds), because the send guard checks the outbox window against the real
  /// clock (slackme-guard, and the Web API poster in-process). Cursors begin here; world messages come after it.
  let t0: Int
  let clock: FakeClock
  let logs = LogLines()
  var world = SlackWorld()
  private(set) var httpId = ""
  private(set) var parts: BotParts?
  private(set) var loop: PollLoop?

  init(shadow: Bool, transport: Transport = .connector, configure: (inout JSObject) -> Void = { _ in }) throws {
    self.shadow = shadow
    self.transport = transport
    t0 = Int(Date().timeIntervalSince1970) * 1000
    clock = FakeClock(t0)
    root = try TempDataRoot()
    stub = try StubCLI()
    home = JSPath.join(root.base, "home")
    packLog = JSPath.join(root.base, "mcp-received.jsonl")
    mcpScript = JSPath.join(root.base, "mcp-e2e.json")
    keyFile = JSPath.join(root.base, "e2e-tx.key")
    try FS.mkdirp(home)
    let stubBin = try #require(E2EStage.testStub, "slackme-test-stub is not built (swift build first)")
    try FS.writeFile(mcpScript, JSONWriter.stringify(Self.mcpScript(log: packLog)))
    try FS.writeFile(keyFile, "0xFAKEKEY-e2e-00112233445566778899\n", mode: 0o600)
    let review: JSObject = [
      "enabled": true, "repos": ["example-org/*"], "ownerAutoPost": true,
      "site": ["slug": "site-FAKE", "url": "https://claude.ai/artifact/FAKE-SITE"],
    ]
    var cfg: JSObject = [
      "principal": ["name": "Alex", "role": "a backend engineer", "roleShort": "a backend engineer", "pronoun": "they", "patterns": []],
      "slack": ["workspaceUrl": "https://example.slack.com"],
      "watcher": ["enabled": false],
      "persona": ["learnVoice": false],
      "repos": [],
      "trigger": ["channels": ["C0FAKECHAN1", "C0FAKECHAN2"], "questionChannels": [], "dms": true, "postMode": shadow ? "shadow" : "live", "markPosts": false],
      "knowledge": ["channels": []],
      "review": .object(review),
      "backends": ["slack": .string(transport.rawValue)],
      "mcpServers": [
        "e2e-chain": ["command": .string(stubBin), "args": ["mcp", .string(mcpScript)], "env": ["E2E_CHAIN_NET": "fakenet"], "tools": ["chain_status"]],
        "e2e-tx": [
          "command": .string(stubBin), "args": ["mcp", .string(mcpScript)], "secretEnv": ["E2E_TX_KEY_FILE"], "approvalTools": ["fake_ping"],
          "preflight": ["fake_ping": "fake_check"], "timeoutSec": 30,
        ],
      ],
    ]
    configure(&cfg)
    try FS.writeFile(root.paths.configFile, JSONWriter.stringify(.object(cfg), indent: 2) + "\n", mode: 0o600)
    try FS.writeFile(
      root.paths.envFile,
      "APPROVER_USER_ID=\(E2E_OWNER)\nAPPROVER_NAME=Alex\nE2E_TX_KEY_FILE=\(keyFile)\nSLACK_USER_TOKEN=xoxp-FAKE-0000-e2e\n", mode: 0o600)
    let w = "'\(stub.root.replacingOccurrences(of: "'", with: "'\\''"))'"
    for name in ["claude", "gh"] {
      try stub.install(name, extraScript: "exec '\(stubBin)' \(name) \(w) \"$c\"")
    }
    try stub.install("git")  // never expected here: exit 99, recorded
    try save()
  }

  /// The stub MCP servers: e2e-chain's read tool, e2e-tx's approval tool fake_ping (a requestId in its schema) and its
  /// preflight fake_check.
  static func mcpScript(log: String) -> JSONValue {
    [
      "log": .string(log),
      "tools": [
        ["name": "chain_status", "inputSchema": ["type": "object"]],
        [
          "name": "fake_ping",
          "inputSchema": [
            "type": "object", "properties": ["n": ["type": "integer"], "summary": ["type": "string"], "requestId": ["type": "string"]],
            "required": ["n", "requestId"], "additionalProperties": false,
          ],
        ],
        ["name": "fake_check", "inputSchema": ["type": "object"]],
      ],
      "calls": [
        "fake_ping": ["result": [
          "content": [["type": "text", "text": "실행했어요 https://example.com/tx/{{n}}\ntx `0xFAKE{{n}}` · 블록 7"]],
          "structuredContent": ["hash": "0xFAKE{{n}}", "status": "success", "blockNumber": 7, "url": "https://example.com/tx/{{n}}"],
        ]],
        "fake_check": ["result": ["content": [["type": "text", "text": "preflight ok for {{n}}"]]]],
      ],
    ]
  }

  /// The model's mcp_call for fake_ping `n`.
  static func ping(_ n: Int) -> String {
    #"<action>{"type":"mcp_call","server":"e2e-tx","tool":"fake_ping","args":{"n":\#(n),"summary":"ping \#(n)"}}</action>"#
  }

  /// What the bot posts when fake_ping `n` ran as approval `id` (the stub answers as the real tx server does).
  static func pinged(_ n: Int, id: String) -> String {
    "`#\(id)` 실행했어요 https://example.com/tx/\(n)\ntx `0xFAKE\(n)` · 블록 7\nping \(n) (e2e-tx.fake_ping)"
  }

  /// The world the stubs serve.
  func save() throws {
    try FS.writeFile(JSPath.join(stub.root, "world.json"), JSONWriter.stringify(world.json))
    if !httpId.isEmpty { SlackHTTP.update(httpId, world) }
  }

  var paths: Paths { Paths(codeRoot: E2EStage.codeRoot, dataRoot: root.paths.dataRoot, stateDir: root.paths.stateDir) }

  /// The bot's env: .env merged (BotEnv.load), stubs first on PATH, the fixture HOME.
  var env: BotEnv {
    BotEnv.load(paths: paths, base: [
      "PATH": stub.path(), "HOME": home, "POST_MODE": shadow ? "shadow" : "live", "LANG": "en_US.UTF-8",
      "SLACKME_DATA_ROOT": root.paths.dataRoot, "SLACKME_TEST_STATE_DIR": root.paths.stateDir,
    ])
  }

  /// The real composition root, the real boot; the review analysis stands in.
  func boot(review: ReviewResult? = nil) async throws -> PollLoop {
    let guardBin = try #require(E2EStage.guardBinary, "slackme-guard is not built (swift build first)")
    var session = URLSessionBox.default
    if transport == .webapi {
      let s = SlackHTTP.session(world: world, owner: E2E_OWNER)
      httpId = s.id
      session = URLSessionBox(s.session)
    }
    let assembly = BotAssembly(
      executablePath: JSPath.join(JSPath.dirname(guardBin), "slackme-bot"), home: home,
      processEnv: ["PATH": "/usr/bin:/bin", "HOME": home, "LANG": "en_US.UTF-8"], session: session, clock: clock)
    let cfg = try ConfigLoader.load(file: paths.configFile)
    let parts = try await assembly.makeParts(cfg: cfg, paths: paths, env: env)
    if let worker = parts.review as? ReviewWorker {
      let result = review ?? Self.cleanReview(headSha: world.headSha, at: Double(t0))
      worker.impl = WorkerImpl(runReview: { _, _ in result })
      worker.idleWait = .milliseconds(200)
    }
    self.parts = parts
    let loop = try await PollLoop.boot(cfg: cfg, paths: paths, env: env, parts: parts, log: logs.log)
    self.loop = loop
    return loop
  }

  /// A clean, fully checked review (APPROVE plan).
  static func cleanReview(headSha: String, at: Double) -> ReviewResult {
    ReviewResult(
      pr: PrInfo(
        title: "Fix the thing", url: "https://github.com/example-org/example-repo/pull/7", author: "colleague-FAKE", headSha: headSha,
        base: "main", additions: 3, deletions: 1, isDraft: false, files: ["src/a.ts"]),
      summaryKo: "깔끔해요", summaryEn: "Looks good.", findings: [], dropped: [], approveBlockers: [],
      stats: .init(agyOk: true, agyCandidates: 0, codeReviewOk: true, truncated: false, minutes: 1), reviewedAt: at)
  }

  // MARK: Slack

  /// A Slack ts `sec` seconds after the start.
  func ts(_ sec: Int) -> String { "\(t0 / 1000 + sec).000100" }

  @discardableResult
  func message(_ channel: String, ts: String, threadTs: String? = nil, user: String, text: String) throws -> SlackWorld.Message {
    let m = SlackWorld.Message(channel: channel, ts: ts, threadTs: threadTs, user: user, userName: user == E2E_OWNER ? "Alex" : "colleague-FAKE", text: text)
    world.messages.append(m)
    try save()
    return m
  }

  func react(_ ts: String, _ name: String, by user: String) throws {
    world.reactions[ts, default: []].append((name, [user]))
    try save()
  }

  /// An approval the TS bot left pending (bound to its posted request), as approvals.json holds it.
  func seedPendingApproval(id: String, n: Int, channel: String, threadTs: String, approvalMsgTs: String, requester: String, createdAt: Int) throws {
    let rec: JSONValue = [
      "id": .string(id), "intent": ["type": "mcp_call", "server": "e2e-tx", "tool": "fake_ping", "args": ["n": .number(Double(n)), "summary": .string("ping \(n)")]],
      "summary": .string("ping \(n) (e2e-tx.fake_ping)"),
      "channel": .string(channel), "threadTs": .string(threadTs), "requestMsgTs": .string(threadTs), "approvalMsgTs": .string(approvalMsgTs),
      "requester": .string(requester), "createdAt": .number(Double(createdAt)), "status": "pending",
    ]
    try FS.mkdirp(root.paths.stateDir)
    try FS.writeFile(root.paths.state("approvals.json"), JSONWriter.stringify(["approvals": [rec], "spent": [:]], indent: 2), mode: 0o600)
  }

  // MARK: what happened

  var claudeCalls: [(call: StubCall, kind: StubKind)] { stub.calls("claude").map { ($0, StubKind.claude($0)) } }
  var ghCalls: [(call: StubCall, kind: StubKind)] { stub.calls("gh").map { ($0, StubKind.gh($0)) } }
  var gitCalls: [StubCall] { stub.calls("git") }

  /// One connector send the stub claude received: target, text, and whether the REAL send guard let it through.
  struct Sent: Equatable {
    var channel: String
    var threadTs: String?
    var text: String
    var guardPassed: Bool
  }

  /// Every live connector send (the boot canary excluded), in order.
  var sent: [Sent] {
    stub.calls("claude").enumerated().compactMap { n, c -> Sent? in
      guard StubKind.claude(c) == .slackSend else { return nil }
      let p = c.stdinText
      let channel = JSRegex("^channel_id: (\\S+)$", "m").exec(p)?[1] ?? ""
      let thread = JSRegex("^thread_ts: (\\d+\\.\\d+)$", "m").exec(p)?[1]
      let a = jsIndexOf(p, "<<<MSG\n")
      let b = jsLastIndexOf(p, "\nMSG>>>")
      let code = (try? FS.readText(JSPath.join(stub.root, "calls", "claude", "\(n)", "hook.code"))).map(jsTrim)
      return Sent(channel: channel, threadTs: thread, text: a >= 0 && b > a ? jsSlice(p, a + 7, b) : "", guardPassed: code == "0")
    }
  }
  /// One connector reaction run: where, which emoji, and whether the REAL send guard let it through.
  struct Reacted: Equatable {
    var channel: String
    var ts: String
    var emoji: String
    var guardPassed: Bool
  }

  /// Every connector reaction run, in order.
  var reacted: [Reacted] {
    stub.calls("claude").enumerated().compactMap { n, c -> Reacted? in
      guard StubKind.claude(c) == .slackReact else { return nil }
      let p = c.stdinText
      let field = { (k: String) in JSRegex("^\(k): (\\S+)$", "m").exec(p)?[1] ?? "" }
      let code = (try? FS.readText(JSPath.join(stub.root, "calls", "claude", "\(n)", "hook.code"))).map(jsTrim)
      return Reacted(channel: field("channel_id"), ts: field("message_ts"), emoji: field("emoji"), guardPassed: code == "0")
    }
  }
  var http: [SlackHTTP.Seen] { httpId.isEmpty ? [] : SlackHTTP.seen(httpId) }
  /// Every message the stub MCP servers received ({msg, env, pid}).
  var mcpReceived: [JSONValue] {
    ((try? FS.readText(packLog)) ?? "").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
  }
  /// The pack executes: fake_ping calls, as {n, id (the requestId), env}.
  var packExecutes: [JSONValue] {
    mcpReceived.filter { $0["msg"]?["method"] == "tools/call" && $0["msg"]?["params"]?["name"] == "fake_ping" }.map { r in
      let a = r["msg"]?["params"]?["arguments"]
      return ["n": a?["n"] ?? .null, "id": a?["requestId"] ?? .null, "env": r["env"] ?? .null]
    }
  }
  func state(_ name: String) -> String { (try? FS.readText(root.paths.state(name))) ?? "" }
  var activity: [JSONValue] { state("activity.jsonl").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) } }
  var reviewJobs: [ReviewJob] { ReviewStore(stateDir: root.paths.stateDir).jobs() }
  var approvals: [JSONValue] { (try? JSONParser.parse(state("approvals.json")))?["approvals"]?.arrayValue ?? [] }

  /// Waits (real time) until `done` holds, up to `timeout`.
  func wait(_ what: String, timeout: Duration = .seconds(30), _ done: () -> Bool) async throws {
    let until = ContinuousClock.now + timeout
    while !done() {
      if ContinuousClock.now >= until { Issue.record("timed out waiting for \(what)"); return }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  func teardown() async {
    loop?.stop()
    loop?.signalServer?.stop()
    (parts?.review as? ReviewWorker)?.stop()
    if !httpId.isEmpty { SlackHTTP.drop(httpId) }
    stub.remove()
    root.remove()
  }
}
