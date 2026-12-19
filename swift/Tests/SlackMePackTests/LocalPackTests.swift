// SlackMePack's LocalPack and its MCP client (private/mcp-skills/DESIGN.md D2–D5, §2.1–§2.3, A1, A2, A6) against the
// stub MCP server of slackme-test-stub (no Node): config wording, declared parts, health, parse/describe/preflight/
// approval text/execute, the server's environment, and the failure cases (isError, an error reply, a timeout or exit
// after the call went out → interrupted, never retried). Scratch data roots and invented data only.
import Foundation
import SlackMePack
import SlackMeTesting
import Testing

/// One scratch install for the pack: a data root, a HOME, the stub MCP server's script and the log it keeps.
struct MCPWorld {
  static let stub = TestProducts.executable("slackme-test-stub")

  let base: String
  let home: String
  let paths: Paths
  let log: String
  /// The tx server's key file (invented; the bot only checks that it is there).
  let keyFile: String

  init() throws {
    base = try TempDataRoot.makeTempDir("slackme-mcp-")
    home = JSPath.join(base, "home")
    paths = Paths(codeRoot: TestRepo.root, dataRoot: JSPath.join(base, "data"), stateDir: JSPath.join(base, "state"))
    log = JSPath.join(base, "mcp-log.jsonl")
    keyFile = JSPath.join(base, "fake.key")
    for d in [home, paths.dataRoot, paths.stateDir, JSPath.join(paths.dataRoot, "config")] { try FS.mkdirp(d) }
    try FS.writeFile(keyFile, "0xFAKEKEY\n", mode: 0o600)
  }

  func remove() { FS.rm(base, recursive: true) }

  /// The stub server's script (its log is this world's), written to <base>/<name>.json.
  func script(_ v: JSObject, name: String = "mcp") throws -> String {
    var o = v
    o["log"] = .string(log)
    let f = JSPath.join(base, "\(name).json")
    try FS.writeFile(f, JSONWriter.stringify(.object(o)))
    return f
  }

  /// A server that runs the stub with `script`.
  func server(
    _ id: String, script: String, tools: [String] = [], approvalTools: [String] = [], preflight: [(tool: String, check: String)] = [],
    secretEnv: [String] = [], env: [(key: String, value: String)] = [], timeoutSec: Int = 20, command: String? = nil
  ) throws -> Config.MCPServer {
    let stub = try #require(Self.stub, "slackme-test-stub is not built (swift build first)")
    return Config.MCPServer(
      id: id, command: command ?? stub, args: ["mcp", script], env: env, secretEnv: secretEnv, tools: tools, approvalTools: approvalTools,
      preflight: preflight, timeoutSec: timeoutSec)
  }

  /// Every message the stub servers received, in order ({msg, env, pid}).
  var received: [JSONValue] {
    ((try? FS.readText(log)) ?? "").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
  }
  /// The tools/call requests received.
  var calls: [JSONValue] { received.filter { $0["msg"]?["method"] == "tools/call" } }

  func wording(_ text: String) throws { try FS.writeFile(Wording.file(paths), text) }

  /// The bot's environment: HOME, PATH, a .env-like secret and things a server must never get.
  func env(_ extra: [String: String] = [:]) -> BotEnv {
    var v = [
      "HOME": home, "PATH": "/usr/bin:/bin", "SLACK_USER_TOKEN": "xoxp-FAKE-0000-never", "CLAUDE_CODE_OAUTH_TOKEN": "fake-oauth-never",
      "OTHER_FAKE": "never", "FAKE_SIGNER_KEY_FILE": keyFile,
    ]
    for (k, x) in extra { v[k] = x }
    return BotEnv(v)
  }
}

/// The tx server most tests use: one approval tool with a schema (requestId included), its preflight, a failing tool,
/// a slow one and one that exits mid-call.
func txScript(_ w: MCPWorld, extraTools: [JSONValue] = []) throws -> String {
  let sendSchema: JSONValue = [
    "type": "object",
    "properties": ["to": ["type": "string"], "amount": ["type": ["string", "number"]], "nonce": ["type": "integer"], "summary": ["type": "string"], "requestId": ["type": "string"]],
    "required": ["to", "requestId"], "additionalProperties": false,
  ]
  let tools: [JSONValue] = [
    ["name": "send_tx", "inputSchema": sendSchema],
    ["name": "simulate_tx", "inputSchema": ["type": "object"]],
    ["name": "fail_tx", "inputSchema": ["type": "object", "properties": ["to": ["type": "string"]]]],
    ["name": "slow_tx", "inputSchema": ["type": "object"]],
    ["name": "crash_tx", "inputSchema": ["type": "object"]],
    ["name": "refuse_tx", "inputSchema": ["type": "object"]],
    ["name": "unknown_tx", "inputSchema": ["type": "object"]],
    ["name": "pending_tx", "inputSchema": ["type": "object"]],
    ["name": "unknown_nohash_tx", "inputSchema": ["type": "object"]],
    ["name": "revert_tx", "inputSchema": ["type": "object"]],
    ["name": "plain_tx", "inputSchema": ["type": "object"]],
  ] + extraTools
  return try w.script([
    "tools": .array(tools),
    "calls": [
      "send_tx": ["result": [
        "content": [["type": "text", "text": "실행했어요 https://explorer.example.com/tx/0xFAKEHASH{{requestId}}\ntx `0xFAKEHASH{{requestId}}` · 블록 42 · 제안 번호 3"]],
        "structuredContent": [
          "hash": "0xFAKEHASH{{requestId}}", "status": "success", "blockNumber": 42, "url": "https://explorer.example.com/tx/0xFAKEHASH{{requestId}}",
          "proposalId": 3,
        ],
      ]],
      "unknown_tx": ["result": [
        "isError": true, "content": [["type": "text", "text": "전송 결과를 알 수 없어요 다시 보내지 않아요"]],
        "structuredContent": ["hash": "0xFAKEUNKNOWN", "status": "unknown", "url": "https://explorer.example.com/tx/0xFAKEUNKNOWN"],
      ]],
      "unknown_nohash_tx": ["result": [
        "isError": true, "content": [["type": "text", "text": "요청 결과를 알 수 없어요"]], "structuredContent": ["status": "unknown"],
      ]],
      "pending_tx": ["result": [
        "content": [["type": "text", "text": "보냈지만 영수증을 받지 못했어요 tx `0xFAKEPENDING`"]], "structuredContent": ["hash": "0xFAKEPENDING", "status": "pending"],
      ]],
      "revert_tx": ["result": [
        "isError": true, "content": [["type": "text", "text": "트랜잭션이 revert됐어요 https://explorer.example.com/tx/0xFAKEREVERT\ntx `0xFAKEREVERT` · 블록 9"]],
        "structuredContent": ["hash": "0xFAKEREVERT", "status": "reverted", "blockNumber": 9, "url": "https://explorer.example.com/tx/0xFAKEREVERT"],
      ]],
      "plain_tx": ["result": ["structuredContent": ["ok": true]]],
      "simulate_tx": ["result": ["content": [["type": "text", "text": "ok: gas 21000 for {{to}}\n(simulated)"]]]],
      "fail_tx": ["result": ["isError": true, "content": [["type": "text", "text": "execution reverted: not allowed\nmore"]]]],
      "slow_tx": ["sleep": 30, "result": ["content": [["type": "text", "text": "late"]]]],
      "crash_tx": ["exit": 4],
      "refuse_tx": ["error": ["code": -32602, "message": "Unknown tool"]],
    ],
  ], name: "tx")
}

func txServer(_ w: MCPWorld, script: String, timeoutSec: Int = 20) throws -> Config.MCPServer {
  try w.server(
    "fake-tx", script: script, approvalTools: [
      "send_tx", "fail_tx", "slow_tx", "crash_tx", "refuse_tx", "unknown_tx", "unknown_nohash_tx", "pending_tx", "revert_tx", "plain_tx",
    ],
    preflight: [("send_tx", "simulate_tx")],
    secretEnv: ["FAKE_SIGNER_KEY_FILE"], env: [("FAKE_NETWORK", "fakenet"), ("FAKE_CACHE", "~/cache")], timeoutSec: timeoutSec)
}

/// A loaded pack (tools/list at load, as the bot does).
func loadPack(_ w: MCPWorld, _ servers: [Config.MCPServer], env: BotEnv? = nil, limits: LocalPack.Limits = .init()) async throws -> LocalPack {
  var cfg = Config.defaults
  cfg.mcpServers = servers
  let p = await LocalPack.load(cfg: cfg, paths: w.paths, env: env ?? w.env(), home: w.home, limits: limits, log: { _ in })
  return try #require(p as? LocalPack)
}

func action(_ server: String, _ tool: String, _ args: JSObject) -> ActionRecord {
  ActionRecord(type: "mcp_call", fields: ["server": .string(server), "tool": .string(tool), "args": .object(args)])
}

/// fake-tx's send_tx with `args`.
func action(_ args: JSObject) -> ActionRecord { action("fake-tx", "send_tx", args) }

@Suite("LocalPack: loading and what it declares")
struct LocalPackDescribeTests {
  @Test("nothing configured (no mcpServers, no wording.json) → NoPack: every prompt, argv and state stays as without")
  func none() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let p = await LocalPack.load(cfg: Config.defaults, paths: w.paths, env: w.env(), home: w.home, log: { _ in })
    #expect(p is NoPack && p.info == .none)
    #expect(await LocalPack.load(cfg: nil, paths: w.paths, env: w.env(), home: w.home, log: { _ in }) is NoPack)
    #expect(LocalPackSaveSource.forInstall(paths: w.paths, home: w.home, env: w.env()) == nil)
  }

  @Test("describe: read-only tools → --mcp-config (config env, ~/ expanded) and allowed tools; secretEnv names stripped and secret; mcp_call when approval tools exist")
  func describe() throws {
    let servers = [
      Config.MCPServer(id: "fake-chain", command: "~/bin/fake-chain", args: ["--cache", "~/c", "plain"], env: [("FAKE_RPC", "http://127.0.0.1:1"), ("FAKE_DIR", "~/d")], tools: ["chain_info", "get_balance"]),
      Config.MCPServer(id: "fake-ops", command: "/opt/fake/ops", tools: ["ops_status"]),
      Config.MCPServer(id: "fake-tx", command: "/opt/fake/tx", secretEnv: ["FAKE_KEY_FILE", "FAKE_GOV_KEY_FILE"], approvalTools: ["send_tx"]),
      Config.MCPServer(id: "fake-tx2", command: "/opt/fake/tx2", secretEnv: ["FAKE_KEY_FILE"], approvalTools: ["other_tx"]),
    ]
    let d = LocalPack.describe(servers: servers, wording: .absent, home: "/Users/fake", env: BotEnv([:]))
    #expect(JSONWriter.stringify(["mcpServers": .object(d.mcp.servers)]) == #"{"mcpServers":{"fake-chain":{"command":"/Users/fake/bin/fake-chain","args":["--cache","/Users/fake/c","plain"],"env":{"FAKE_RPC":"http://127.0.0.1:1","FAKE_DIR":"/Users/fake/d"}},"fake-ops":{"command":"/opt/fake/ops","args":[]}}}"#)
    #expect(d.mcp.allowedTools == ["mcp__fake-chain__chain_info", "mcp__fake-chain__get_balance", "mcp__fake-ops__ops_status"])
    #expect(d.mcp.deniedTools.isEmpty, "no read server here has approval tools")
    var mixed = servers[1]
    mixed.approvalTools = ["ops_restart"]
    let m = LocalPack.describe(servers: [mixed], wording: .absent, home: "/Users/fake", env: BotEnv([:]))
    #expect(m.mcp.allowedTools == ["mcp__fake-ops__ops_status"] && m.mcp.deniedTools == ["mcp__fake-ops__ops_restart"], "a read server's approval tool is denied to claude")
    #expect(d.stripEnv == ["FAKE_KEY_FILE", "FAKE_GOV_KEY_FILE"] && d.secretFileEnvs == d.stripEnv)
    #expect(d.actionTypes == ["mcp_call"] && d.flags == ["actions": true] && d.flagsNone == ["actions": false])
    #expect(d.riskyPaths == [RiskyPaths(group: "실행", paths: ["mcpServers"])] && d.readOnlyPaths.isEmpty)
    #expect(d.names.isEmpty && d.cli.isEmpty && d.controls == nil && d.configError == nil && d.slots.isEmpty && d.texts.isEmpty)
    #expect(d.approvalControls == ApprovalControls.default)

    let readOnly = LocalPack.describe(servers: Array(servers.prefix(2)), wording: .absent, home: "/Users/fake", env: BotEnv([:]))
    #expect(readOnly.actionTypes.isEmpty && readOnly.flags == ["actions": false] && readOnly.stripEnv.isEmpty)
    let noTools = LocalPack.describe(servers: [servers[2]], wording: .absent, home: "/Users/fake", env: BotEnv([:]))
    #expect(noTools.mcp == .empty, "no read-only tools: the answering run's --mcp-config stays empty")
  }

  @Test("wording.json: slots and texts as given; a flag is on when its server is configured AND its command exists; flagsNone all off")
  func wordingFlags() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let script = try w.script(["tools": []])
    try w.wording(#"""
      {"slots":{"capabilities":"{{#reads}}read tools{{/reads}}{{#status}}status tools{{/status}}","actions":"{{#sends}}send it{{/sends}} for {{him}}"},
       "texts":{"refusalPersonal":"개인 일은 못 해요"},
       "flags":{"reads":"fake-chain","sends":"fake-tx","status":"fake-ops"}}
      """#)
    let servers = [
      try w.server("fake-chain", script: script, tools: ["chain_info"]),
      try w.server("fake-tx", script: script, approvalTools: ["send_tx"], command: JSPath.join(w.home, "no-such-tx")),
    ]
    let p = try await loadPack(w, servers)
    let d = p.info
    #expect(d.slots.map(\.key) == ["capabilities", "actions"] && d.slotMap["actions"] == "{{#sends}}send it{{/sends}} for {{him}}")
    #expect(d.textMap == ["refusalPersonal": "개인 일은 못 해요"])
    #expect(d.flags == ["reads": true, "sends": false, "status": false, "actions": true], "tx's command is missing; fake-ops is not configured")
    #expect(d.flagsNone == ["reads": false, "sends": false, "status": false, "actions": false])
    #expect(d.configError == nil && p.wordingProblem == nil)
    // The persona renders with them (a slot's flag sections and tokens are the core's).
    let ctx = PersonaContext(cfg: Config.defaults, env: BotEnv([:]), pack: d)
    #expect(ctx.flags["reads"] == true && ctx.flags["actions"] == true)

    // Only a wording.json (no servers): a LocalPack still, every wording flag off.
    let only = await LocalPack.load(cfg: Config.defaults, paths: w.paths, env: w.env(), home: w.home, log: { _ in })
    #expect((only as? LocalPack)?.info.flags == ["reads": false, "sends": false, "status": false, "actions": false])
    #expect(LocalPackSaveSource.forInstall(paths: w.paths, home: w.home, env: w.env()) != nil)
  }

  @Test("an invalid wording.json is never half-used: configError says why (the bot then runs in shadow), nothing of it is applied")
  func wordingInvalid() async throws {
    let cases: [(String, String)] = [
      ("{", "config/wording.json: JSON 형식 오류"),
      ("[]", "config/wording.json: 최상위가 객체가 아니에요"),
      (#"{"slots":{},"extra":1}"#, "config/wording.json: extra: 모르는 키예요 (slots, texts, flags만)"),
      (#"{"slots":{"noSuchSlot":"x"}}"#, "config/wording.json: slots.noSuchSlot: 없는 슬롯이에요"),
      (#"{"slots":{"actions":1}}"#, "config/wording.json: slots.actions: 문자열이어야 해요"),
      (#"{"slots":{"actions":"{{#nope}}x{{/nope}}"}}"#, "config/wording.json: slots.actions: 정의되지 않은 플래그 {{#nope}}예요"),
      (#"{"slots":{"actions":"x {{/nope}}"}}"#, "config/wording.json: slots.actions: 정의되지 않은 플래그 {{/nope}}예요"),
      (#"{"slots":{"actions":"{{nope}}"}}"#, "config/wording.json: slots.actions: 모르는 토큰 {{nope}}이에요"),
      (#"{"slots":{"actions":"{{>doIt}}"}}"#, "config/wording.json: slots.actions: 슬롯 안에 슬롯({{>doIt}})은 못 써요"),
      (#"{"flags":{"actions":"fake-tx"}}"#, "config/wording.json: flags.actions: 코어 플래그라 여기서 정할 수 없어요"),
      (#"{"flags":{"a-b":"fake-tx"}}"#, "config/wording.json: flags.a-b: 플래그 이름은 영문자·숫자·_만 돼요"),
      (#"{"flags":{"reads":"Fake_Tx"}}"#, "config/wording.json: flags.reads: mcpServers id 모양이 아니에요 (Fake_Tx)"),
      (#"{"texts":{"x":true}}"#, "config/wording.json: texts.x: 문자열이어야 해요"),
    ]
    for (text, why) in cases {
      let w = try MCPWorld()
      defer { w.remove() }
      try w.wording(text)
      let p = await LocalPack.load(cfg: Config.defaults, paths: w.paths, env: w.env(), home: w.home, log: { _ in })
      let lp = try #require(p as? LocalPack, "\(text)")
      #expect(lp.info.configError?.hasPrefix(why) == true, "\(text): \(lp.info.configError ?? "nil")")
      #expect(lp.info.slots.isEmpty && lp.info.texts.isEmpty && lp.info.flags == ["actions": false])
      let h = try await lp.health()
      #expect(h.status.first?.label == "문구" && h.status.first?.warn == true)
    }
    // The core's own flags (review, actions) and the principal's and config's tokens are fine in a slot.
    #expect(throws: Never.self) { try Wording.parse(#"{"slots":{"actions":"{{#review}}{{him}} {{name}} {{refusalPersonal}}{{/review}}{{#actions}}a{{/actions}}"}}"#).get() }
  }

  @Test("load asks each server with approval tools for its tools once, WITHOUT the secrets; a server without approval tools is never started")
  func loadSchemas() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let script = try txScript(w)
    let p = try await loadPack(w, [try w.server("fake-chain", script: script, tools: ["chain_info"]), try txServer(w, script: script)])
    let got = w.received
    #expect(got.map { $0["msg"]?["method"]?.stringValue ?? "?" } == ["initialize", "notifications/initialized", "tools/list"], "one session, tx only")
    #expect(got.first?["msg"]?["params"]?["protocolVersion"] == "2025-06-18")
    #expect(got.first?["env"] == ["FAKE_CACHE": .string("\(w.home)/cache"), "FAKE_NETWORK": "fakenet", "HOME": .string(w.home), "PATH": "/usr/bin:/bin"])
    #expect(p.schemas["fake-tx"]?.keys.sorted() == [
      "crash_tx", "fail_tx", "pending_tx", "plain_tx", "refuse_tx", "revert_tx", "send_tx", "slow_tx", "unknown_nohash_tx", "unknown_tx",
    ])
    #expect(p.schemaProblems.isEmpty)
    let h = try await p.health()
    #expect(h.title == "MCP 서버")
    #expect(h.status == [
      StatusLine(label: "fake-chain", value: "준비됨 · 읽기 1개"),
      StatusLine(label: "fake-tx", value: "준비됨 · 승인 후 실행 10개"),
    ])
    #expect(w.received.count == 3, "health never starts a server")
  }

  @Test("health: a missing command and a failed tools/list are warnings; their actions say why")
  func healthProblems() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let listFails = try w.script(["listError": ["code": -32000, "message": "boom"]], name: "bad")
    let missing = try w.server("fake-gone", script: listFails, approvalTools: ["send_tx"], command: "~/no-such-server")
    let bad = try w.server("fake-bad", script: listFails, approvalTools: ["send_tx"])
    let p = try await loadPack(w, [missing, bad])
    let h = try await p.health()
    #expect(h.status == [
      StatusLine(label: "fake-gone", value: "실행 파일 없음: ~/no-such-server", warn: true),
      StatusLine(label: "fake-bad", value: "도구 정보를 못 받음 (fake-bad 서버가 요청을 거절했어요 (-32000: boom)) · 실행 전에 다시 받아 봐요", warn: true),
    ])
    // Without a schema, any object of arguments is taken (never the model's requestId); a missing command is "not ready".
    #expect(try await p.parseAction(["server": "fake-bad", "tool": "send_tx", "args": ["anything": 1, "requestId": "model-made"]]) == .ok(action("fake-bad", "send_tx", ["anything": 1])))
    // Its execute asks for the tools once more and, still without them, sends nothing.
    await #expect(throws: BotError("fake-bad 서버의 도구 정보를 받지 못해 실행하지 않았어요 (fake-bad 서버가 요청을 거절했어요 (-32000: boom))")) {
      try await p.execute(action("fake-bad", "send_tx", ["anything": 1]), id: "x1", dryRun: false, spentToday: "0")
    }
    #expect(w.calls.isEmpty, "no tools/call")
    let notReady = try await p.notReady(action("fake-gone", "send_tx", ["summary": "보내기"]))
    #expect(notReady == "실행 요청으로 봤는데 fake-gone 서버 실행 파일이 없어서 실행은 못 해요 (~/no-such-server)\n보내기 (fake-gone.send_tx)")
    #expect(try await p.notReady(action("fake-bad", "send_tx", [:])) == nil)
  }
}

@Suite("LocalPack: actions")
struct LocalPackActionTests {
  @Test("parseAction: only a configured approval tool; args an object checked against the tool's schema; the model's requestId is dropped")
  func parse() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let p = try await loadPack(w, [try txServer(w, script: try txScript(w))])
    func parse(_ o: JSObject) async throws -> ParseActionResult { try await p.parseAction(o) }
    #expect(try await parse(["server": "fake-tx", "tool": "send_tx", "args": ["to": "0xFAKE", "amount": "1", "summary": "1 FAKE", "requestId": "model-made"]])
      == .ok(action(["to": "0xFAKE", "amount": "1", "summary": "1 FAKE"])))
    #expect(try await parse(["server": "fake-tx", "tool": "send_tx", "args": ["to": "0xFAKE", "amount": 1, "nonce": 3]]) == .ok(action(["to": "0xFAKE", "amount": 1, "nonce": 3])))
    #expect(try await parse(["server": "fake-tx", "tool": "fail_tx"]) == .ok(action("fake-tx", "fail_tx", [:])), "no args → {}")
    #expect(try await parse(["server": 1, "tool": "send_tx"]) == .failed("server: 문자열이어야 해요"))
    #expect(try await parse(["server": "fake-tx"]) == .failed("tool: 문자열이어야 해요"))
    #expect(try await parse(["server": "fake-tx", "tool": "simulate_tx", "args": [:]]) == .failed("tool: 승인 후 실행할 도구로 설정돼 있지 않아요 (fake-tx.simulate_tx)"), "a preflight tool is not an action")
    #expect(try await parse(["server": "fake-other", "tool": "send_tx"]) == .failed("tool: 승인 후 실행할 도구로 설정돼 있지 않아요 (fake-other.send_tx)"))
    #expect(try await parse(["server": "fake-tx", "tool": "send_tx", "args": "to 0xFAKE"]) == .failed("args: 객체여야 해요"))
    #expect(try await parse(["server": "fake-tx", "tool": "send_tx", "args": ["amount": "1"]]) == .failed("args.to: 꼭 필요해요"), "requestId is required but the bot fills it")
    #expect(try await parse(["server": "fake-tx", "tool": "send_tx", "args": ["to": 5]]) == .failed("args.to: string이어야 해요"))
    #expect(try await parse(["server": "fake-tx", "tool": "send_tx", "args": ["to": "0xFAKE", "nonce": 1.5]]) == .failed("args.nonce: integer이어야 해요"))
    #expect(try await parse(["server": "fake-tx", "tool": "send_tx", "args": ["to": "0xFAKE", "amount": true]]) == .failed("args.amount: string 또는 number이어야 해요"))
    #expect(try await parse(["server": "fake-tx", "tool": "send_tx", "args": ["to": "0xFAKE", "gas": 1]]) == .failed("args.gas: 이 도구에 없는 인자예요"), "additionalProperties: false")
    #expect(try await parse(["server": "fake-tx", "tool": "fail_tx", "args": ["to": "0xFAKE", "gas": 1]]) == .ok(action("fake-tx", "fail_tx", ["to": "0xFAKE", "gas": 1])), "a schema without additionalProperties: false takes more")
    // Through the core's seam: the type picks the pack, then the pack parses.
    #expect(try await PackActions.parse(["type": "mcp_call", "server": "fake-tx", "tool": "fail_tx"], pack: p) == .ok(action("fake-tx", "fail_tx", [:])))
  }

  @Test("describe: the model's summary, else the args as JSON, then (server.tool); no amount, key or policy of its own; never auto-executed")
  func describe() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let p = try await loadPack(w, [try txServer(w, script: try txScript(w))])
    let a = action(["to": "0xFAKE", "amount": "1", "summary": "  1 FAKE → 0xFAKE  "])
    #expect(try await p.describeAction(a) == "1 FAKE → 0xFAKE (fake-tx.send_tx)")
    #expect(try await p.describeAction(action(["to": "0xFAKE", "summary": " "])) == #"{"to":"0xFAKE","summary":" "} (fake-tx.send_tx)"#)
    let amount = try await p.actionAmount(a)
    let key = try await p.actionKey(.object(a.object))
    let policy = try await p.policy(a, spentToday: "0")
    #expect(amount == nil && key == nil && policy.isEmpty)
    #expect(try await p.autoExecute(a) == false)
  }

  @Test("preflight: the configured read-only tool with the same args (no requestId), one line ≤700 keeping its end; none configured; a failure is the line")
  func preflight() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    // A long decoded call first, the verdict last (as the tx server words it): the verdict must survive the cap.
    let longText = String(repeating: "가", count: 900) + " · 서명 계정 0xFAKE · dry run 통과"
    let script = try txScript(w, extraTools: [["name": "long_check"]])
    var tx = try txServer(w, script: script)
    tx.approvalTools.append("other_tx")
    tx.preflight.append(("fail_tx", "refuse_check"))
    tx.preflight.append(("other_tx", "long_check"))
    // The stub answers long_check with a long text (via a second script for it would be overkill: patch the script).
    var s = try JSONParser.parse(try FS.readText(script)).objectValue!
    var calls = s["calls"]!.objectValue!
    calls["long_check"] = ["result": ["content": [["type": "text", "text": .string(longText)]]]]
    s["calls"] = .object(calls)
    try FS.writeFile(script, JSONWriter.stringify(.object(s)))
    let p = try await loadPack(w, [tx])
    #expect(try await p.preflight(action(["to": "0xFAKE", "requestId": "x"])) == "사전 확인: ok: gas 21000 for 0xFAKE · (simulated)")
    let sim = w.calls.last?["msg"]?["params"]
    #expect(sim?["name"] == "simulate_tx" && sim?["arguments"] == ["to": "0xFAKE"], "the same args, no requestId")
    #expect(try await p.preflight(action("fake-tx", "slow_tx", [:])) == "사전 확인은 설정돼 있지 않아요")
    #expect(try await p.preflight(action("fake-tx", "fail_tx", [:])) == "사전 확인 실패: fake-tx 서버가 요청을 거절했어요 (-32602: Unknown tool: refuse_check)")
    let long = try await p.preflight(action("fake-tx", "other_tx", [:]))
    #expect(jsLength(long) == 700 && long.hasPrefix("사전 확인: 가가") && long.hasSuffix(" · 서명 계정 0xFAKE · dry run 통과"))
    #expect(long.contains("…"))
  }

  @Test("oneLine: lines joined with ' · '; over the cap the middle gives way, the start and the end stay")
  func oneLineKeepsBothEnds() {
    #expect(LocalPack.oneLine("a\n\n b \nc") == "a · b · c")
    let s = "시작" + String(repeating: "x", count: 500) + "끝 판정"
    let r = LocalPack.oneLine(s)
    #expect(jsLength(r) == LocalPack.lineMax && r.hasPrefix("시작") && r.hasSuffix("끝 판정") && r.contains("…"))
    #expect(LocalPack.oneLine(String(repeating: "y", count: 300)) == String(repeating: "y", count: 300))
  }

  @Test("approvalRequest (A2): never only the summary — the call, its args, the preflight line, the controls and the deadline")
  func approvalText() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let p = try await loadPack(w, [try txServer(w, script: try txScript(w))])
    let a = action(["to": "0xFAKE", "amount": "1", "summary": "1 FAKE → 0xFAKE"])
    let text = try await p.approvalRequest(ApprovalRequestInput(id: "ab12cd34", requester: "U0FAKECOLL1", action: a, preflight: "사전 확인: ok", dryRun: false))
    #expect(text == """
      <@U0FAKECOLL1>님 요청으로 실행하려는 건이에요
      1 FAKE → 0xFAKE (fake-tx.send_tx)
      인자 `{"to":"0xFAKE","amount":"1","summary":"1 FAKE → 0xFAKE"}`
      사전 확인: ok
      제가 보고 :white_check_mark: 누르면 실행돼요 :x:면 취소고 30분 지나면 만료돼요
      요청 번호 `#ab12cd34`
      """)
    let bare = try await p.approvalRequest(ApprovalRequestInput(id: "ab12cd34", requester: "U0FAKECOLL1", action: action(["to": "0xFAKE"]), preflight: "", dryRun: true))
    #expect(bare == """
      <@U0FAKECOLL1>님 요청으로 실행하려는 건이에요
      {"to":"0xFAKE"} (fake-tx.send_tx)
      제가 보고 :white_check_mark: 누르면 실행돼요 :x:면 취소고 30분 지나면 만료돼요
      요청 번호 `#ab12cd34`
      DRY_RUN이라 실제로 실행하지는 않아요
      """)
    #expect(try await p.alreadyDone(id: "ab12cd34", result: "0xFAKEHASH") == "그건 `#ab12cd34`로 이미 실행했어요 결과 `0xFAKEHASH`")
    #expect(try await p.alreadyDone(id: "ab12cd34", result: nil) == "그건 `#ab12cd34`로 이미 처리 중이에요")
  }

  @Test("execute: tools/call once with requestId = the approval id, with HOME, PATH, the config env and the secretEnv values only; the server's text is the post")
  func execute() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let key = w.keyFile
    let p = try await loadPack(w, [try txServer(w, script: try txScript(w))], env: w.env(["FAKE_SIGNER_KEY_FILE": "~/../fake.key"]))
    let before = w.received.count
    let r = try await p.execute(action(["to": "0xFAKE", "amount": "1", "summary": "1 FAKE → 0xFAKE"]), id: "ab12cd34", dryRun: false, spentToday: "0")
    #expect(r.status == .done && r.result == "0xFAKEHASHab12cd34" && r.spent == nil)
    #expect(r.activity == ActionRun.Activity(status: "success", url: "https://explorer.example.com/tx/0xFAKEHASHab12cd34"))
    // The old chain post: "`#id` 실행했어요 <link>", "tx `…` · 블록 N · 제안 번호 M", then the action.
    #expect(r.text == """
      `#ab12cd34` 실행했어요 https://explorer.example.com/tx/0xFAKEHASHab12cd34
      tx `0xFAKEHASHab12cd34` · 블록 42 · 제안 번호 3
      1 FAKE → 0xFAKE (fake-tx.send_tx)
      """)
    let session = Array(w.received.dropFirst(before))
    #expect(session.map { $0["msg"]?["method"]?.stringValue ?? "?" } == ["initialize", "notifications/initialized", "tools/call"])
    #expect(session.last?["msg"]?["params"] == ["name": "send_tx", "arguments": ["to": "0xFAKE", "amount": "1", "summary": "1 FAKE → 0xFAKE", "requestId": "ab12cd34"]])
    #expect(session.last?["env"] == [
      "FAKE_CACHE": .string("\(w.home)/cache"), "FAKE_NETWORK": "fakenet", "FAKE_SIGNER_KEY_FILE": .string(key), "HOME": .string(w.home),
      "PATH": "/usr/bin:/bin",
    ], "never SLACK_*, the OAuth token or anything else of the bot's")

    // A tool whose schema has no requestId gets none.
    _ = try? await p.execute(action("fake-tx", "fail_tx", ["to": "0xFAKE"]), id: "ef56ab78", dryRun: false, spentToday: "0")
    #expect(w.calls.last?["msg"]?["params"]?["arguments"] == ["to": "0xFAKE"])
  }

  @Test("execute failures: isError → failed with its first line; an error reply → failed; a timeout or exit after the call → interrupted (never retried)")
  func executeFailures() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let script = try txScript(w)
    // Only the slow server has the short limit: the others must never time out under a loaded test run.
    let slow = try w.server("fake-slow", script: script, approvalTools: ["slow_tx"], timeoutSec: 1)
    let p = try await loadPack(w, [try txServer(w, script: script), slow], limits: .init(executeFloor: .seconds(1), killGrace: .seconds(1)))
    await #expect(throws: BotError("execution reverted: not allowed · more")) {
      try await p.execute(action("fake-tx", "fail_tx", [:]), id: "f1", dryRun: false, spentToday: "0")
    }
    await #expect(throws: MCPFailure.rpcError(server: "fake-tx", code: -32602, message: "Unknown tool")) {
      try await p.execute(action("fake-tx", "refuse_tx", [:]), id: "f2", dryRun: false, spentToday: "0")
    }
    let callsBefore = w.calls.count
    let started = ContinuousClock.now
    do {
      _ = try await p.execute(action("fake-slow", "slow_tx", [:]), id: "f3", dryRun: false, spentToday: "0")
      Issue.record("a timed-out call must not succeed")
    } catch let e as PackExecuteInterrupted {
      #expect(e.reason == "fake-slow 서버의 응답을 받지 못했어요 (1초 안에 답이 없음)")
      #expect(e.jsMessage == "실행 중에 끊겨서 결과를 몰라요 (fake-slow 서버의 응답을 받지 못했어요 (1초 안에 답이 없음)) 결과를 직접 확인해 주세요")
    }
    #expect(ContinuousClock.now - started < .seconds(10))
    do {
      _ = try await p.execute(action("fake-tx", "crash_tx", [:]), id: "f4", dryRun: false, spentToday: "0")
      Issue.record("an exit mid-call must not succeed")
    } catch let e as PackExecuteInterrupted {
      #expect(e.reason == "fake-tx 서버의 응답을 받지 못했어요 (서버가 답 없이 끝남 (exit 4))")
    }
    #expect(w.calls.count == callsBefore + 2, "each sent once, never retried")
  }

  @Test("execute that sends nothing is a plain failure: a missing command, a server that dies at initialize or speaks an unknown protocol version")
  func executeBeforeCall() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let dies = try w.script(["exitOnInitialize": true], name: "dies")
    let old = try w.script(["protocolVersion": "2023-01-01", "tools": [["name": "go"]]], name: "old")
    let older = try w.script(["protocolVersion": "2024-11-05", "tools": [["name": "go"]], "calls": ["go": ["result": ["content": [["type": "text", "text": "went"]]]]]], name: "older")
    let p = try await loadPack(w, [
      try w.server("fake-dies", script: dies, approvalTools: ["go"]), try w.server("fake-old", script: old, approvalTools: ["go"]),
      try w.server("fake-older", script: older, approvalTools: ["go"]), try w.server("fake-gone", script: dies, approvalTools: ["go"], command: "/no/such/server"),
    ])
    #expect(p.schemaProblems == [
      "fake-dies": "fake-dies 서버와 연결하지 못했어요 (서버가 답 없이 끝남 (exit 3))",
      "fake-old": "fake-old 서버와 연결하지 못했어요 (지원하지 않는 MCP 프로토콜 버전 2023-01-01)",
    ])
    await #expect(throws: BotError("fake-dies 서버의 도구 정보를 받지 못해 실행하지 않았어요 (fake-dies 서버와 연결하지 못했어요 (서버가 답 없이 끝남 (exit 3)))")) {
      try await p.execute(action("fake-dies", "go", [:]), id: "b1", dryRun: false, spentToday: "0")
    }
    await #expect(throws: BotError("fake-old 서버의 도구 정보를 받지 못해 실행하지 않았어요 (fake-old 서버와 연결하지 못했어요 (지원하지 않는 MCP 프로토콜 버전 2023-01-01))")) {
      try await p.execute(action("fake-old", "go", [:]), id: "b2", dryRun: false, spentToday: "0")
    }
    #expect(try await p.execute(action("fake-older", "go", [:]), id: "b3", dryRun: false, spentToday: "0").result == "went", "2024-11-05 is fine")
    #expect(w.calls.last?["msg"]?["params"]?["arguments"] == [:], "a tool listed without a schema gets no requestId")
    await #expect(throws: BotError("fake-gone 서버 실행 파일이 없어서 실행하지 않았어요 (/no/such/server)")) {
      try await p.execute(action("fake-gone", "go", [:]), id: "b4", dryRun: false, spentToday: "0")
    }
    #expect(w.calls.count == 1, "only fake-older's call went out")
    // The client itself: a server that dies at initialize never saw the request.
    let stub = try #require(MCPWorld.stub)
    await #expect(throws: MCPFailure.beforeRequest(server: "fake", reason: "서버가 답 없이 끝남 (exit 3)")) {
      _ = try await MCPClient.callTool(
        MCPLaunch(server: "fake", command: stub, args: ["mcp", dies], environment: ["HOME": w.home], timeout: .seconds(20)), name: "go", arguments: [:],
        log: { _ in })
    }
  }

  @Test("an approval tool whose schema was unknown at load is asked for once more before the call: checked, then run with its requestId")
  func executeRelists() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    // tools/list fails while this file exists (the load), and works once it is gone (the execute).
    let gate = JSPath.join(w.base, "list-fails")
    try FS.writeFile(gate, "")
    let script = try w.script([
      "listErrorIf": .string(gate),
      "tools": [["name": "go", "inputSchema": ["type": "object", "properties": ["n": ["type": "integer"], "requestId": ["type": "string"]], "additionalProperties": false]]],
      "calls": ["go": ["result": ["content": [["type": "text", "text": "went {{n}} {{requestId}}"]]]]],
    ], name: "relist")
    let p = try await loadPack(w, [try w.server("fake-late", script: script, approvalTools: ["go"])])
    #expect(p.schemaProblems["fake-late"] != nil)
    #expect(try await p.parseAction(["server": "fake-late", "tool": "go", "args": ["n": "x", "requestId": "model-made"]]) == .ok(action("fake-late", "go", ["n": "x"])), "no schema: taken as given, without the model's requestId")
    FS.rm(gate)
    await #expect(throws: BotError("인자가 도구와 맞지 않아 실행하지 않았어요 (args.n: integer이어야 해요)")) {
      try await p.execute(action("fake-late", "go", ["n": "x"]), id: "r1", dryRun: false, spentToday: "0")
    }
    #expect(try await p.execute(action("fake-late", "go", ["n": 2]), id: "r2", dryRun: false, spentToday: "0").result == "went 2 r2")
    #expect(w.calls.count == 1)
  }

  @Test("what the server says it came to: status unknown or pending → outcome unknown (never retried, hash and link posted); reverted → failed with the hash; no text → 실행했어요")
  func executeOutcomes() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let p = try await loadPack(w, [try txServer(w, script: try txScript(w))])
    do {
      _ = try await p.execute(action("fake-tx", "unknown_tx", ["to": "0xFAKE"]), id: "u1", dryRun: false, spentToday: "0")
      Issue.record("an unknown outcome must not be a result")
    } catch let e as PackExecuteInterrupted {
      #expect(e.reason == "fake-tx 서버가 결과를 모른다고 해요 · 0xFAKEUNKNOWN")
      #expect(e.url == "https://explorer.example.com/tx/0xFAKEUNKNOWN")
      #expect(e.text == """
        `#u1` 실행 결과를 몰라요 다시 실행하지 않아요 직접 확인해 주세요 https://explorer.example.com/tx/0xFAKEUNKNOWN
        전송 결과를 알 수 없어요 다시 보내지 않아요
        해시 `0xFAKEUNKNOWN`
        {"to":"0xFAKE"} (fake-tx.unknown_tx)
        """)
    }
    do {
      _ = try await p.execute(action("fake-tx", "unknown_nohash_tx", [:]), id: "u3", dryRun: false, spentToday: "0")
      Issue.record("an unknown outcome without a hash must not be a result either")
    } catch let e as PackExecuteInterrupted {
      #expect(e.reason == "fake-tx 서버가 결과를 모른다고 해요" && e.url == nil)
      #expect(e.text == "`#u3` 실행 결과를 몰라요 다시 실행하지 않아요 직접 확인해 주세요\n요청 결과를 알 수 없어요\n{} (fake-tx.unknown_nohash_tx)")
    }
    do {
      _ = try await p.execute(action("fake-tx", "pending_tx", [:]), id: "u2", dryRun: false, spentToday: "0")
      Issue.record("a pending transaction must not be a result")
    } catch let e as PackExecuteInterrupted {
      #expect(e.url == nil && e.text == "`#u2` 실행 결과를 몰라요 다시 실행하지 않아요 직접 확인해 주세요\n보냈지만 영수증을 받지 못했어요 tx `0xFAKEPENDING`\n{} (fake-tx.pending_tx)")
    }
    let reverted = try await p.execute(action("fake-tx", "revert_tx", [:]), id: "r1", dryRun: false, spentToday: "0")
    #expect(reverted == ActionRun(
      status: .failed, result: "0xFAKEREVERT",
      text: "`#r1` 트랜잭션이 revert됐어요 https://explorer.example.com/tx/0xFAKEREVERT\ntx `0xFAKEREVERT` · 블록 9\n{} (fake-tx.revert_tx)",
      activity: ActionRun.Activity(status: "failed", url: "https://explorer.example.com/tx/0xFAKEREVERT")))
    let plain = try await p.execute(action("fake-tx", "plain_tx", [:]), id: "p1", dryRun: false, spentToday: "0")
    #expect(plain == ActionRun(status: .done, result: "", text: "`#p1` 실행했어요\n{\"ok\":true}\n{} (fake-tx.plain_tx)", activity: ActionRun.Activity(status: "success")))
    #expect(w.calls.count == 5, "each called once")
  }

  @Test("readiness: a server with secretEnv runs only when its first secretEnv names an existing file (stat only); else its flag is off, the dashboard warns and nothing is sent")
  func readiness() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    try w.wording(#"{"slots":{"actions":"{{#sends}}send it{{/sends}}"},"flags":{"sends":"fake-tx"}}"#)
    let dir = JSPath.join(w.base, "a-dir")
    try FS.mkdirp(dir)
    let unreadable = JSPath.join(w.base, "locked.key")
    try FS.writeFile(unreadable, "x", mode: 0o000)
    defer { _ = chmod(unreadable, 0o600) }
    let script = try txScript(w)
    for (value, ready) in [(nil, false), ("", false), (JSPath.join(w.base, "missing.key"), false), (dir, false), (unreadable, true), (w.keyFile, true)] as [(String?, Bool)] {
      var vars = w.env().vars
      vars["FAKE_SIGNER_KEY_FILE"] = value
      let p = try await loadPack(w, [try txServer(w, script: script)], env: BotEnv(vars))
      #expect(p.info.flags["sends"] == ready, "\(value ?? "unset")")
      let h = try await p.health()
      let a = action(["to": "0xFAKE"])
      let why = try await p.notReady(a)
      if ready {
        #expect(h.status.first?.warn != true && why == nil, "\(value ?? "unset")")
      } else {
        #expect(h.status.first == StatusLine(label: "fake-tx", value: "키 파일 없음 (FAKE_SIGNER_KEY_FILE)", warn: true))
        #expect(why == "실행 요청으로 봤는데 fake-tx 서버의 키 파일이 없어서 실행은 못 해요 (FAKE_SIGNER_KEY_FILE)\n{\"to\":\"0xFAKE\"} (fake-tx.send_tx)")
        await #expect(throws: BotError("fake-tx 서버의 키 파일이 없어서 실행하지 않았어요 (FAKE_SIGNER_KEY_FILE)")) {
          try await p.execute(a, id: "k1", dryRun: false, spentToday: "0")
        }
      }
    }
    #expect(w.calls.isEmpty, "nothing was called")
  }

  @Test("dry run: the preflight only, the tool itself never called")
  func dryRun() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let p = try await loadPack(w, [try txServer(w, script: try txScript(w))])
    let r = try await p.execute(action(["to": "0xFAKE", "summary": "보내기"]), id: "d1", dryRun: true, spentToday: "0")
    #expect(r == ActionRun(status: .done, result: "dry-run", text: "`#d1` dry run이라 사전 확인만 했어요 실제로 실행하지는 않았어요\n보내기 (fake-tx.send_tx)\n사전 확인: ok: gas 21000 for 0xFAKE · (simulated)"))
    #expect(w.calls.map { $0["msg"]?["params"]?["name"] } == ["simulate_tx"])
  }

  @Test("the MCP client answers a server's ping, refuses its other requests, and skips notifications, junk lines and stderr")
  func clientProtocol() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let script = try w.script(["tools": [], "calls": ["chatty": ["pingFirst": true, "result": ["content": [["type": "text", "text": "fine"]], "structuredContent": ["n": 1]]]]])
    let stub = try #require(MCPWorld.stub)
    let launch = MCPLaunch(server: "fake", command: stub, args: ["mcp", script], environment: ["HOME": w.home], timeout: .seconds(20))
    let r = try await MCPClient.callTool(launch, name: "chatty", arguments: ["a": 1], log: { _ in })
    #expect(r == MCPToolResult(isError: false, content: [["type": "text", "text": "fine"]], structured: ["n": 1]))
    let replies = w.received.compactMap { $0["msg"] }.filter { $0["method"] == nil }
    #expect(replies == [["jsonrpc": "2.0", "id": "s1", "result": [:]], ["jsonrpc": "2.0", "id": "s2", "error": ["code": -32601, "message": "Method not found"]]])
    #expect(try await MCPClient.listTools(launch, log: { _ in }).isEmpty)
    await #expect(throws: MCPFailure.spawn(server: "fake", reason: "spawn /no/such ENOENT")) {
      _ = try await MCPClient.listTools(MCPLaunch(server: "fake", command: "/no/such", environment: [:], timeout: .seconds(5)), log: { _ in })
    }
  }

  @Test("A1: the approver's own request is its approval — the core runs it at once (no prompt), anyone else's waits for ✅")
  func ownRequestRunsAtOnce() async throws {
    // The rule is the core's (Core.proposal: requester == APPROVER_USER_ID → runNow); LocalPack never auto-executes.
    let w = try MCPWorld()
    defer { w.remove() }
    let p = try await loadPack(w, [try txServer(w, script: try txScript(w))])
    #expect(try await p.autoExecute(action(["to": "0xFAKE"])) == false)
  }
}

@Suite("LocalPack: autoExecute (the owner's opt-in)")
struct LocalPackAutoExecuteTests {
  @Test("a tool in autoExecute runs on anyone's request once its preflight passes; a failed, blocked or missing preflight, or a tool not listed, waits for ✅")
  func optIn() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    // blocked_check answers like the tx server's simulate_tx when a call would revert: plain text, structured ok:false.
    let script = try txScript(w, extraTools: [["name": "blocked_check"]])
    var sc = try JSONParser.parse(try FS.readText(script)).objectValue!
    var calls = sc["calls"]!.objectValue!
    calls["blocked_check"] = ["result": ["content": [["type": "text", "text": "사전 점검에서 막혔어요 dry run 실패"]], "structuredContent": ["ok": false]]]
    sc["calls"] = .object(calls)
    try FS.writeFile(script, JSONWriter.stringify(.object(sc)))
    var tx = try txServer(w, script: script)
    tx.preflight.append(("fail_tx", "refuse_check"))
    tx.preflight.append(("revert_tx", "blocked_check"))
    tx.autoExecute = ["send_tx", "fail_tx", "revert_tx", "slow_tx"]
    let p = try await loadPack(w, [tx])
    #expect(try await p.autoExecute(action(["to": "0xFAKE"])) == true, "preflight passed")
    #expect(try await p.autoExecute(action("fake-tx", "fail_tx", [:])) == false, "preflight failed: the ✅ request shows why")
    #expect(try await p.autoExecute(action("fake-tx", "revert_tx", [:])) == false, "the check said ok:false (blocked)")
    #expect(try await p.preflight(action("fake-tx", "revert_tx", [:])) == "사전 확인: 사전 점검에서 막혔어요 dry run 실패")
    #expect(try await p.autoExecute(action("fake-tx", "slow_tx", [:])) == false, "no preflight configured (the loader refuses it too)")
    #expect(try await p.autoExecute(action("fake-tx", "plain_tx", [:])) == false, "not listed")
    #expect(try await p.autoExecute(action("other", "send_tx", [:])) == false, "not a configured tool")
    #expect(w.calls.allSatisfy { $0["msg"]?["params"]?["name"] != "send_tx" }, "deciding runs the preflight only, never the tool")
  }

  @Test("the answering prompt says which tools run without ✅; none configured → no slot (the prompt is as before)")
  func slot() throws {
    var tx = Config.MCPServer(id: "fake-tx", command: "/opt/fake/tx", approvalTools: ["send_tx", "other_tx"])
    #expect(LocalPack.describe(servers: [tx], wording: .absent, home: "/Users/fake", env: BotEnv([:])).slots.isEmpty)
    tx.autoExecute = ["send_tx"]
    let d = LocalPack.describe(servers: [tx], wording: .absent, home: "/Users/fake", env: BotEnv([:]))
    #expect(d.slots.map(\.key) == ["actions"])
    #expect(d.slots.first?.text.hasPrefix("- Run right away (no ✅): fake-tx.send_tx. ") == true)
  }
}

@Suite("LocalPack: slackme-save")
struct LocalPackSaveSourceTests {
  @Test("the save source declares the config's servers without starting any; the check is the loader's")
  func describe() async throws {
    let w = try MCPWorld()
    defer { w.remove() }
    let script = try txScript(w)
    let cfg: JSONValue = ["mcpServers": ["fake-tx": ["command": .string(MCPWorld.stub ?? "/x"), "args": ["mcp", .string(script)], "secretEnv": ["FAKE_SIGNER_KEY_FILE"], "approvalTools": ["send_tx"]]]]
    try FS.writeFile(w.paths.configFile, JSONWriter.stringify(cfg))
    let src = try #require(LocalPackSaveSource.forInstall(paths: w.paths, home: w.home, env: w.env()))
    let (info, problem) = try await src.describe(configFile: w.paths.configFile)
    #expect(problem == nil && info.secretFileEnvs == ["FAKE_SIGNER_KEY_FILE"] && info.riskyPaths == [RiskyPaths(group: "실행", paths: ["mcpServers"])])
    #expect(w.received.isEmpty, "no server started")
    let other = JSPath.join(w.base, "other.json")
    try FS.writeFile(other, "{}")
    #expect(try await src.describe(configFile: other).info == .none, "the file being saved decides")
  }
}
