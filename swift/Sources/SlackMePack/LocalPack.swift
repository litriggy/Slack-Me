// SlackMePack — the install's extension, native (private/mcp-skills/DESIGN.md D3): the config's `mcpServers` block and
// the data file config/wording.json, behind the core's Pack seam (SlackMeKit/Contracts/Pack.swift). Nothing else is
// loaded: no code from the code root, no Node. Neither configured → NoPack, so every prompt, argv and state file stays
// exactly as without (D5).
//
//   LocalPack.load(cfg:paths:env:home:)   the bot's pack (NoPack when nothing is configured); asks each server that
//                                         has approval tools for their schemas once (tools/list, no secrets)
//   LocalPack.describe(servers:wording:home:env:)  what the pack declares (prompt wording, flags, MCP for answering
//                                         runs, env names to strip and secret files), with no server started
//   LocalPackSaveSource                   the same for slackme-save
//
// Read-only `tools` reach answering runs through claude's --mcp-config (claude starts those servers, with the config's
// `env`). `approvalTools` are never given to a model: the model proposes one with
// <action>{"type":"mcp_call","server":…,"tool":…,"args":{…}}</action>, the core's approval flow asks the approver
// (anyone else's request waits for ✅; the approver's own request is its approval; a tool in the server's `autoExecute`
// runs on anyone's request once its preflight passes), and only then does the bot start the
// server itself — with HOME, PATH, the config's `env` and the `secretEnv` values — and call the tool once. Never
// retried: a call cut off after it was sent, or one whose result says status "unknown"/"pending", is
// PackExecuteInterrupted (its post carries the hash and link to check); status "reverted" is a failure with the hash.
//
// Ready: a server's command exists and, when it has secretEnv, its FIRST secretEnv names an existing file (stat only).
// An installed tool package (ToolLayout.package: its command lies in <data>/tools/<id>/) goes by its manifest instead:
// every required secret is set, and each set `kind: file` secret names an existing file. A server that is not ready
// keeps its wording flag off, warns on the dashboard and runs nothing.
//
// The config's `rex` block adds one built-in server, `rex` (RexPack): this bot as a Rex MCP server; its rex_run waits
// for the approver's ✅ even on the approver's own request (alwaysAsk).
import Foundation
import SlackMeKit

public struct LocalPack: Pack {
  /// The one action type, when any server has approval tools.
  public static let actionType = "mcp_call"
  /// The dashboard part's title.
  public static let healthTitle = "MCP 서버"

  /// Time limits (tests shorten them).
  public struct Limits: Sendable {
    /// An execute gets at least this long (max(timeoutSec, this)).
    public var executeFloor: Duration
    /// A tools/list (at load, and before an execute whose schema is unknown): never timeoutSec, so a hung server
    /// cannot hold the boot for an execute's five minutes.
    public var list: Duration
    public var killGrace: Duration
    public init(executeFloor: Duration = .seconds(300), list: Duration = .seconds(20), killGrace: Duration = .seconds(5)) {
      self.executeFloor = executeFloor
      self.list = list
      self.killGrace = killGrace
    }
  }

  public let info: PackDescription
  public let servers: [Config.MCPServer]
  /// Approval tools' argument schemas from tools/list at load: server id → tool → inputSchema (.null: listed without one).
  public let schemas: [String: [String: JSONValue]]
  /// Servers whose approval tools have no known schema (tools/list failed, or did not list one): id → why.
  public let schemaProblems: [String: String]
  /// config/wording.json was there but wrong (it is then not applied).
  public let wordingProblem: String?
  /// The config's rex hosts as the built-in server (nil: none).
  public let rex: RexPack?
  /// Server id → its installed tool package's secrets (ToolLayout.secretKinds): those servers' readiness.
  public let toolSecrets: [String: [ToolSecret]]
  let env: BotEnv
  let home: String
  let cwd: String?
  let limits: Limits
  let log: @Sendable (String) -> Void

  public init(
    servers: [Config.MCPServer], wording: Wording.Loaded, env: BotEnv, home: String, cwd: String? = nil, schemas: [String: [String: JSONValue]] = [:],
    schemaProblems: [String: String] = [:], limits: Limits = Limits(), log: @escaping @Sendable (String) -> Void = { Log.write("pack", $0) },
    rex: RexPack? = nil, toolSecrets: [String: [ToolSecret]] = [:]
  ) {
    info = Self.describe(servers: servers, wording: wording, home: home, env: env, rex: rex, toolSecrets: toolSecrets)
    self.rex = rex
    self.toolSecrets = toolSecrets
    self.servers = servers
    self.schemas = schemas
    self.schemaProblems = schemaProblems
    wordingProblem = wording.problem
    self.env = env
    self.home = home
    self.cwd = cwd
    self.limits = limits
    self.log = log
  }

  // MARK: loading

  /// The bot's pack: NoPack when the config has no mcpServers, no rex hosts and there is no wording.json. Otherwise a
  /// LocalPack whose approval tools' schemas were asked for once (tools/list, without the secret env); a server that
  /// cannot answer is named on the dashboard and its actions are taken without the argument check. `botBinary`: the
  /// slackme-bot the built-in rex server runs as (default: beside this executable).
  public static func load(
    cfg: Config?, paths: Paths, env: BotEnv, home: String, limits: Limits = Limits(),
    log: @escaping @Sendable (String) -> Void = { Log.write("pack", $0) }, botBinary: String? = nil
  ) async -> any Pack {
    let rex = RexPack(cfg: cfg, paths: paths, env: env, home: home, botBinary: botBinary ?? RexPack.botBinary())
    let servers = (cfg?.mcpServers ?? []) + (rex.map { [$0.server] } ?? [])
    let wording = Wording.load(paths)
    if servers.isEmpty && wording == .absent { return NoPack() }
    if let p = wording.problem { log(p) }
    let tools = ToolLayout.secretKinds(servers: servers, paths: paths, home: home)
    let bare = LocalPack(servers: servers, wording: wording, env: env, home: home, cwd: paths.dataRoot, limits: limits, log: log, rex: rex, toolSecrets: tools)
    var schemas: [String: [String: JSONValue]] = [:]
    var problems: [String: String] = [:]
    for s in servers where !s.approvalTools.isEmpty {
      guard bare.commandExists(s) else { continue }  // the dashboard already says the command is missing
      switch await bare.approvalSchemas(s) {
      case let .success(mine):
        schemas[s.id] = mine
        let missing = s.approvalTools.filter { mine[$0] == nil }
        if !missing.isEmpty { problems[s.id] = "도구 목록에 \(missing.joined(separator: ", ")) 없음" }
      case let .failure(e):
        problems[s.id] = jsSlice(e.message, 0, 200)
      }
    }
    return LocalPack(
      servers: servers, wording: wording, env: env, home: home, cwd: paths.dataRoot, schemas: schemas, schemaProblems: problems, limits: limits,
      log: log, rex: rex, toolSecrets: tools)
  }

  /// What the pack declares, with no server started. `wording` invalid: none of it is applied (configError says why).
  /// A wording flag is on when its server is configured and ready (`ready`: its command exists and, with secretEnv,
  /// its key file is there). `rex`: its server is among `servers`; its prompt lines join wording's slots, and the
  /// answering run's claude starts it read-only. `toolSecrets`: the installed tool packages' secrets, by server id.
  public static func describe(
    servers: [Config.MCPServer], wording: Wording.Loaded, home: String, env: BotEnv, rex: RexPack? = nil, toolSecrets: [String: [ToolSecret]] = [:]
  ) -> PackDescription {
    let w = wording.wording ?? Wording()
    let exists = { (id: String) in
      servers.first { jsStrictEquals($0.id, id) }.map { ready($0, home: home, env: env, secrets: toolSecrets[$0.id]) == nil } ?? false
    }
    var flags: PersonaFlags = [:]
    var none: PersonaFlags = [:]
    for f in w.flags {
      flags[f.flag] = exists(f.server)
      none[f.flag] = false
    }
    let approvals = servers.contains { !$0.approvalTools.isEmpty }
    flags["actions"] = approvals
    none["actions"] = false
    var mcp = JSObject()
    var allowed: [String] = []
    var denied: [String] = []
    for s in servers where !s.tools.isEmpty {
      let args = rex.flatMap { jsStrictEquals(s.id, RexPack.serverId) ? $0.claudeArgs(s) : nil } ?? s.args
      var o: JSObject = ["command": .string(expandHome(s.command, home: home)), "args": .array(args.map { .string(expandHome($0, home: home)) })]
      if !s.env.isEmpty { o["env"] = .object(JSObject(s.env.map { ($0.key, .string(expandHome($0.value, home: home))) })) }
      mcp[s.id] = .object(o)
      allowed += s.tools.map { "mcp__\(s.id)__\($0)" }
      // The same server's approval tools are the bot's alone: denied outright, not only left unallowed.
      denied += s.approvalTools.map { "mcp__\(s.id)__\($0)" }
    }
    var secretNames: [String] = []
    for s in servers {
      for n in s.secretEnv where !secretNames.contains(n) { secretNames.append(n) }
    }
    return PackDescription(
      names: [], slots: RexPack.merged(RexPack.merged(w.slots, wording.problem == nil ? rex?.slots ?? [] : []), autoSlots(servers)), texts: w.texts, flags: flags, flagsNone: none,
      readOnlyPaths: [],
      riskyPaths: [RiskyPaths(group: "실행", paths: ["mcpServers"])],
      // A secret env name is stripped from every other child (connector, git/gh, review), and what its file holds is a
      // known secret (the egress checks refuse it).
      stripEnv: secretNames, secretFileEnvs: secretNames, actionTypes: approvals ? [actionType] : [],
      mcp: mcp.isEmpty ? .empty : MCPBundle(servers: mcp, allowedTools: allowed, deniedTools: denied), controls: nil, cli: [], configError: wording.problem)
  }

  /// The answering prompt's line for tools that run without the ✅ (none configured: nothing, so the prompt is as before).
  static func autoSlots(_ servers: [Config.MCPServer]) -> [(key: String, text: String)] {
    let auto = servers.flatMap { s in s.autoExecute.filter { t in s.approvalTools.contains { jsStrictEquals($0, t) } }.map { "\(s.id).\($0)" } }
    guard !auto.isEmpty else { return [] }
    return [(
      "actions",
      """
      - Run right away (no ✅): \(auto.joined(separator: ", ")). For these, an <action> runs as soon as the bot's own check
        passes, whoever asks: say in one short line that it is being sent and the result follows in this thread. Do not
        say it waits for approval, and never say it is already done. Only when the check fails does it wait for the ✅.

      """
    )]
  }

  static func commandExists(_ s: Config.MCPServer, home: String) -> Bool {
    FileManager.default.isExecutableFile(atPath: expandHome(s.command, home: home))
  }

  func commandExists(_ s: Config.MCPServer) -> Bool { Self.commandExists(s, home: home) }

  /// Why a server cannot run (nil: it can).
  public enum NotReady: Sendable, Equatable {
    /// Its command is not an executable file.
    case command
    /// It has secretEnv, and the FIRST name is not set in the bot's environment (DATA_ROOT/.env over the process
    /// environment) or names no existing file. The file is only stat'ed here, never read. (An installed tool package:
    /// a required `kind: file` secret is not set, or a set one names no existing file.)
    case keyFile(String)
    /// An installed tool package's required `kind: value` secret is not set.
    case secret(String)
  }

  /// `secrets`: the server is an installed tool package with these secrets (its manifest's); nil: LocalPack's own rule.
  static func ready(_ s: Config.MCPServer, home: String, env: BotEnv, secrets: [ToolSecret]? = nil) -> NotReady? {
    if !commandExists(s, home: home) { return .command }
    let isFile = { (v: String) in
      var dir: ObjCBool = false
      return FileManager.default.fileExists(atPath: expandHome(v, home: home), isDirectory: &dir) && !dir.boolValue
    }
    if let secrets {
      for t in secrets where s.secretEnv.contains(where: { jsStrictEquals($0, t.env) }) {
        guard let v = env[t.env], !v.isEmpty else {
          if t.required { return t.kind == .file ? .keyFile(t.env) : .secret(t.env) }
          continue
        }
        if t.kind == .file && !isFile(v) { return .keyFile(t.env) }
      }
      return nil
    }
    guard let first = s.secretEnv.first else { return nil }
    guard let v = env[first], !v.isEmpty else { return .keyFile(first) }
    return isFile(v) ? nil : .keyFile(first)
  }

  func ready(_ s: Config.MCPServer) -> NotReady? { Self.ready(s, home: home, env: env, secrets: toolSecrets[s.id]) }

  /// The server's approval tools' input schemas (tools/list, without the secrets): tool → schema (.null: none given).
  func approvalSchemas(_ s: Config.MCPServer) async -> Result<[String: JSONValue], BotError> {
    do {
      let tools = try await MCPClient.listTools(launch(s, secrets: false, timeout: limits.list), log: log)
      var mine: [String: JSONValue] = [:]
      for t in tools where s.approvalTools.contains(where: { jsStrictEquals($0, t.name) }) { mine[t.name] = t.inputSchema ?? .null }
      return .success(mine)
    } catch {
      return .failure(BotError(jsMessage(error)))
    }
  }

  // MARK: starting a server (the bot's own uses)

  /// DESIGN A6: exactly HOME and PATH (the bot's), the config's env, and — except for tools/list — the secretEnv values
  /// from the bot's environment (DATA_ROOT/.env). `~/` expands against HOME.
  public func environment(_ s: Config.MCPServer, secrets: Bool) -> [String: String] { Self.environment(s, secrets: secrets, home: home, env: env) }

  /// The same for any server (`slackme-bot tool probe`: a package not installed yet, never its secrets).
  public static func environment(_ s: Config.MCPServer, secrets: Bool, home: String, env: BotEnv) -> [String: String] {
    var e: [String: String] = ["HOME": home]
    if let p = env["PATH"], !p.isEmpty { e["PATH"] = p }
    for (k, v) in s.env { e[k] = expandHome(v, home: home) }
    if secrets {
      for k in s.secretEnv {
        if let v = env[k], !v.isEmpty { e[k] = expandHome(v, home: home) }
      }
    }
    return e
  }

  func launch(_ s: Config.MCPServer, secrets: Bool, timeout: Duration) -> MCPLaunch {
    MCPLaunch(
      server: s.id, command: expandHome(s.command, home: home), args: s.args.map { expandHome($0, home: home) },
      environment: environment(s, secrets: secrets), cwd: cwd, timeout: timeout, killGrace: limits.killGrace)
  }

  // MARK: health (every tick: no server is started here)

  public func health() async throws -> PackHealth {
    var rows: [StatusLine] = []
    if let w = wordingProblem { rows.append(StatusLine(label: "문구", value: jsSlice(w, 0, 200), warn: true)) }
    for s in servers {
      let rexHere = rex.flatMap { jsStrictEquals(s.id, RexPack.serverId) ? $0 : nil }
      if !commandExists(s) {
        rows.append(StatusLine(label: s.id, value: "실행 파일 없음: \(s.command)", warn: true))
      } else if case let .keyFile(name)? = ready(s) {
        rows.append(StatusLine(label: s.id, value: "키 파일 없음 (\(name))", warn: true))
      } else if case let .secret(name)? = ready(s) {
        rows.append(StatusLine(label: s.id, value: "키 없음 (\(name))", warn: true))
      } else if let rexHere, let why = rexHere.missing(env: env, home: home) {
        rows.append(StatusLine(label: s.id, value: why, warn: true))
      } else if let p = schemaProblems[s.id] {
        rows.append(StatusLine(label: s.id, value: "도구 정보를 못 받음 (\(p)) · 실행 전에 다시 받아 봐요", warn: true))
      } else if let rexHere {
        rows.append(StatusLine(label: s.id, value: rexHere.readyLine))
      } else {
        var parts: [String] = []
        if !s.tools.isEmpty { parts.append("읽기 \(s.tools.count)개") }
        if !s.approvalTools.isEmpty { parts.append("승인 후 실행 \(s.approvalTools.count)개") }
        rows.append(StatusLine(label: s.id, value: (["준비됨"] + parts).joined(separator: " · ")))
      }
    }
    if rows.isEmpty { return PackHealth() }
    return PackHealth(title: Self.healthTitle, status: rows)
  }

  // MARK: actions

  public var actionTypes: [String] { info.actionTypes }

  /// The server, tool and args of an mcp_call (nil: not one of this install's approval tools).
  func target(_ a: ActionRecord) -> (server: Config.MCPServer, tool: String, args: JSObject)? {
    guard a.type == Self.actionType, let sid = a["server"]?.stringValue, let tool = a["tool"]?.stringValue,
      let s = servers.first(where: { jsStrictEquals($0.id, sid) }), s.approvalTools.contains(where: { jsStrictEquals($0, tool) })
    else { return nil }
    return (s, tool, a["args"]?.objectValue ?? JSObject())
  }

  /// The schema has a `requestId` property: the bot fills it with the approval id (idempotency).
  static func takesRequestId(_ schema: JSONValue?) -> Bool { schema?["properties"]?["requestId"] != nil }

  public func parseAction(_ obj: JSObject) async throws -> ParseActionResult {
    guard case let .string(sid)? = obj["server"] else { return .failed("server: 문자열이어야 해요") }
    guard case let .string(tool)? = obj["tool"] else { return .failed("tool: 문자열이어야 해요") }
    guard let s = servers.first(where: { jsStrictEquals($0.id, sid) }), s.approvalTools.contains(where: { jsStrictEquals($0, tool) }) else {
      return .failed("tool: 승인 후 실행할 도구로 설정돼 있지 않아요 (\(sid).\(tool))")
    }
    var args: JSObject
    switch obj["args"] {
    case nil, .null?: args = JSObject()
    case let .object(o)?: args = o
    default: return .failed("args: 객체여야 해요")
    }
    // requestId is the bot's to fill (the approval id), never the model's: with or without a known schema.
    args["requestId"] = nil
    if let schema = schemas[sid]?[tool], case .object = schema, let why = Self.check(args, against: schema) { return .failed(why) }
    return .ok(ActionRecord(type: Self.actionType, fields: ["server": .string(sid), "tool": .string(tool), "args": .object(args)]))
  }

  /// Required keys present (requestId excepted: the bot fills it) and the primitive JSON types the schema names; keys
  /// it does not know only when it says additionalProperties: false.
  static func check(_ args: JSObject, against schema: JSONValue) -> String? {
    let props = schema["properties"]?.objectValue ?? JSObject()
    for r in schema["required"]?.arrayValue ?? [] {
      guard let k = r.stringValue, k != "requestId" else { continue }
      if args[k] == nil || args[k] == .null { return "args.\(k): 꼭 필요해요" }
    }
    for (k, v) in args {
      guard let p = props[k] else {
        if schema["additionalProperties"] == .bool(false) { return "args.\(k): 이 도구에 없는 인자예요" }
        continue
      }
      let types: [String]
      switch p["type"] {
      case let .string(t)?: types = [t]
      case let .array(a)?: types = a.compactMap(\.stringValue)
      default: types = []
      }
      if !types.isEmpty && !types.contains(where: { matches(v, $0) }) { return "args.\(k): \(types.joined(separator: " 또는 "))이어야 해요" }
    }
    return nil
  }

  static func matches(_ v: JSONValue, _ type: String) -> Bool {
    switch (type, v) {
    case ("string", .string), ("boolean", .bool), ("object", .object), ("array", .array), ("null", .null), ("number", .number): true
    case let ("integer", .number(n)): n.isFinite && n.rounded(.towardZero) == n
    default: false
    }
  }

  /// `args.summary` (the model's words), else the arguments as JSON, then " (<server>.<tool>)".
  public func describeAction(_ a: ActionRecord) async throws -> String? { Self.describe(a) }

  static func describe(_ a: ActionRecord) -> String {
    let args = a["args"]?.objectValue ?? JSObject()
    let summary = jsTrim(args["summary"]?.stringValue ?? "")
    return "\(summary.isEmpty ? JSONWriter.stringify(.object(args)) : summary) (\(jsToString(a["server"])).\(jsToString(a["tool"])))"
  }

  public func actionAmount(_ a: ActionRecord) async throws -> String? { nil }
  public func actionKey(_ a: JSONValue) async throws -> String? { nil }

  /// Nothing of its own, except a rex_run the config does not allow (an unknown host or one without run, no command,
  /// a line too long for the approval request): refused before anyone is asked.
  public func policy(_ a: ActionRecord, spentToday: String) async throws -> [String] {
    guard let rex, let t = target(a), rex.isRun(t.server, t.tool) else { return [] }
    var args = t.args
    args["requestId"] = nil
    if case let .failure(e) = RexRunSpec.parse(args, rex: rex.config) { return [e.message] }
    return []
  }

  /// A command on a remote host (rex_run) waits for the approver's ✅ even when the approver asked for it.
  public func alwaysAsk(_ a: ActionRecord) async throws -> Bool {
    guard let rex, let t = target(a) else { return false }
    return rex.isRun(t.server, t.tool)
  }

  public func notReady(_ a: ActionRecord) async throws -> String? {
    guard let t = target(a) else { return "실행 요청으로 봤는데 이 설치에 그 도구가 없어서 실행은 못 해요\n\(Self.describe(a))" }
    switch ready(t.server) {
    case .command?: return "실행 요청으로 봤는데 \(t.server.id) 서버 실행 파일이 없어서 실행은 못 해요 (\(t.server.command))\n\(Self.describe(a))"
    case let .keyFile(name)?: return "실행 요청으로 봤는데 \(t.server.id) 서버의 키 파일이 없어서 실행은 못 해요 (\(name))\n\(Self.describe(a))"
    case let .secret(name)?: return "실행 요청으로 봤는데 \(t.server.id) 서버의 키가 없어서 실행은 못 해요 (\(name))\n\(Self.describe(a))"
    case nil: return nil
    }
  }

  /// One line, at most this long.
  public static let lineMax = 300
  /// A preflight line: the decoded call comes first and can be long (a signing key, calldata), the verdict comes last
  /// (signer, balance, "dry run 통과"), and the approver needs both (A2).
  public static let preflightMax = 700

  /// Lines joined with " · ". Over `max`, the middle gives way: the start (what it is) and the end (where a tool puts
  /// its verdict or reason) both stay.
  public static func oneLine(_ s: String, max: Int = lineMax) -> String {
    let t = jsSplit(s, "\n").map(jsTrim).filter { !$0.isEmpty }.joined(separator: " · ")
    let n = jsLength(t)
    guard n > max else { return t }
    let tail = (max - 1) * 3 / 5
    let head = max - 1 - tail
    return jsSlice(t, 0, head) + "…" + jsSlice(t, n - tail, n)
  }

  /// What a tool result says, in one line: its text, else its structured content as JSON.
  static func summary(_ r: MCPToolResult) -> String {
    let text = r.lines.joined(separator: "\n")
    if !text.isEmpty { return text }
    if let s = r.structured { return JSONWriter.stringify(s) }
    return "(내용 없음)"
  }

  /// The configured preflight tool with the same arguments: one line. Never throws (a failure is the line).
  public func preflight(_ a: ActionRecord) async throws -> String { await check(a).line }

  /// The preflight line, and whether the check passed: it ran, the result is not isError, and its structuredContent
  /// does not say `"ok": false` (a tx server's "blocked" verdict: a revert, too little balance). No preflight
  /// configured: not passed (nothing was checked).
  func check(_ a: ActionRecord) async -> (line: String, passed: Bool) {
    guard let t = target(a) else { return (Self.oneLine("사전 확인 실패: 설정된 도구가 아니에요"), false) }
    guard let check = t.server.preflightTool(for: t.tool) else { return ("사전 확인은 설정돼 있지 않아요", false) }
    guard commandExists(t.server) else { return (Self.oneLine("사전 확인 실패: \(t.server.id) 서버 실행 파일이 없어요"), false) }
    var args = t.args
    args["requestId"] = nil
    do {
      let r = try await MCPClient.callTool(launch(t.server, secrets: true, timeout: .seconds(t.server.timeoutSec)), name: check, arguments: args, log: log)
      let passed = !r.isError && r.structured?["ok"] != .bool(false)
      return (Self.oneLine((r.isError ? "사전 확인 실패: " : "사전 확인: ") + Self.summary(r), max: Self.preflightMax), passed)
    } catch {
      return (Self.oneLine("사전 확인 실패: \(jsMessage(error))", max: Self.preflightMax), false)
    }
  }

  /// The owner's opt-in (`autoExecute` on the server): anyone's request for that tool runs without the ✅, but only when
  /// its preflight passes (`check`; a blocked or failed one goes to the ✅ request, which shows why). A remote run
  /// never: it is alwaysAsk.
  public func autoExecute(_ a: ActionRecord) async throws -> Bool {
    guard let t = target(a), t.server.autoExecute.contains(where: { jsStrictEquals($0, t.tool) }) else { return false }
    if let rex, rex.isRun(t.server, t.tool) { return false }
    return await check(a).passed
  }

  /// DESIGN A2: never only the model's summary — the call itself, the preflight line, then the controls and deadline.
  public func approvalRequest(_ r: ApprovalRequestInput) async throws -> String {
    let c = info.approvalControls
    let args = r.action["args"]?.objectValue ?? JSObject()
    var lines = ["<@\(r.requester)>님 요청으로 실행하려는 건이에요", Self.describe(r.action)]
    if !jsTrim(args["summary"]?.stringValue ?? "").isEmpty { lines.append("인자 \(tick(JSONWriter.stringify(.object(args))))") }
    if !r.preflight.isEmpty { lines.append(r.preflight) }
    lines.append("제가 보고 \(emo(c.approveEmoji)) 누르면 실행돼요 \(emo(c.rejectEmoji))면 취소고 \(jsNumberToString(c.ttlMin))분 지나면 만료돼요")
    lines.append("요청 번호 \(tick("#\(r.id)"))")
    if r.dryRun { lines.append("DRY_RUN이라 실제로 실행하지는 않아요") }
    return lines.joined(separator: "\n")
  }

  public func alreadyDone(id: String, result: String?) async throws -> String {
    if let result, !result.isEmpty { return "그건 \(tick("#\(id)"))로 이미 실행했어요 결과 \(tick(result))" }
    return "그건 \(tick("#\(id)"))로 이미 처리 중이에요"
  }

  /// tools/call once, with the approval id as `requestId` when the tool takes one. Dry run: the preflight only.
  public func execute(_ a: ActionRecord, id: String, dryRun: Bool, spentToday: String) async throws -> ActionRun {
    guard let t = target(a) else { throw BotError("이 설치에는 그 도구가 없어요 (\(jsToString(a["server"])).\(jsToString(a["tool"])))") }
    if dryRun {
      let pre = try await preflight(a)
      return ActionRun(
        status: .done, result: "dry-run", text: ["\(tick("#\(id)")) dry run이라 사전 확인만 했어요 실제로 실행하지는 않았어요", Self.describe(a), pre].joined(separator: "\n"))
    }
    switch ready(t.server) {
    case .command?: throw BotError("\(t.server.id) 서버 실행 파일이 없어서 실행하지 않았어요 (\(t.server.command))")
    case let .keyFile(name)?: throw BotError("\(t.server.id) 서버의 키 파일이 없어서 실행하지 않았어요 (\(name))")
    case let .secret(name)?: throw BotError("\(t.server.id) 서버의 키가 없어서 실행하지 않았어요 (\(name))")
    case nil: break
    }
    // The schema decides requestId. Not known since the load (its tools/list failed, or did not list the tool): asked
    // once more now; still unknown → not run (nothing was sent), the arguments are checked against it otherwise.
    var schema = schemas[t.server.id]?[t.tool]
    if schema == nil {
      switch await approvalSchemas(t.server) {
      case let .success(mine) where mine[t.tool] != nil:
        schema = mine[t.tool]
        if let s = schema, case .object = s, let why = Self.check(t.args, against: s) {
          throw BotError("인자가 도구와 맞지 않아 실행하지 않았어요 (\(why))")
        }
      case .success:
        throw BotError("\(t.server.id) 서버의 도구 목록에 \(t.tool)이 없어 실행하지 않았어요")
      case let .failure(e):
        throw BotError("\(t.server.id) 서버의 도구 정보를 받지 못해 실행하지 않았어요 (\(jsSlice(e.message, 0, 200)))")
      }
    }
    var args = t.args
    args["requestId"] = nil
    if Self.takesRequestId(schema) { args["requestId"] = .string(id) }
    let timeout = max(Duration.seconds(t.server.timeoutSec), limits.executeFloor)
    let r: MCPToolResult
    do {
      r = try await MCPClient.callTool(launch(t.server, secrets: true, timeout: timeout), name: t.tool, arguments: args, log: log)
    } catch let f as MCPFailure where f.outcomeUnknown {
      throw PackExecuteInterrupted(reason: f.jsMessage)
    }
    // What the server says it came to. structuredContent.status, when given: "unknown" (or "pending": sent, no
    // receipt) → the outcome is unknown: never retried, the hash and link to check are posted; "reverted" (it went
    // out and failed) or isError with a hash → failed, the hash as the result; "exited" (Swift only, the rex server: the
    // command ran and failed) → failed with the server's text; isError otherwise → failed (nothing happened); anything
    // else → done.
    let url = r.structured?["url"]?.stringValue
    let hash = r.structured?["hash"]?.stringValue
    let status = r.structured?["status"]?.stringValue
    let said = r.lines
    let facts = Self.describe(a)
    if status == "unknown" || status == "pending" {
      let text = Self.posted(id, head: "실행 결과를 몰라요 다시 실행하지 않아요 직접 확인해 주세요", lines: said, url: url, hash: hash, facts: facts)
      let why = "\(t.server.id) 서버가 결과를 모른다고 해요" + (hash.map { " · \($0)" } ?? "")
      throw PackExecuteInterrupted(reason: Self.oneLine(why), text: text, url: url)
    }
    // "exited" (the rex server): the command ran and failed — its own text is the post, like a revert's.
    if r.isError || status == "reverted" || status == "exited" {
      if hash == nil && status != "exited" { throw BotError(Self.oneLine(Self.summary(r))) }
      let text = Self.posted(id, head: said.first ?? "실행 못 했어요", lines: Array(said.dropFirst()), url: url, hash: hash, facts: facts)
      return ActionRun(status: .failed, result: jsSlice(hash ?? said.first ?? "", 0, 200), text: text, activity: ActionRun.Activity(status: "failed", url: url))
    }
    var rest = Array(said.dropFirst())
    if said.isEmpty, hash == nil, let st = r.structured { rest = [jsSlice(JSONWriter.stringify(st), 0, 500)] }
    let text = Self.posted(id, head: said.first ?? "실행했어요", lines: rest, url: url, hash: hash, facts: facts)
    let result = hash ?? said.first ?? ""
    return ActionRun(status: .done, result: jsSlice(result, 0, 200), text: text, activity: ActionRun.Activity(status: "success", url: url))
  }

  /// A call's post: "`#id` <head>[ url]", the server's other lines, the hash when its text does not show it, then the
  /// action itself. (The tx server's own text makes this the old chain post: "`#id` 실행했어요 <link>", "tx `…` · 블록 N".)
  static func posted(_ id: String, head: String, lines: [String], url: String?, hash: String?, facts: String) -> String {
    var out = ["\(tick("#\(id)")) \(head)"] + lines.prefix(30)
    let all = out.joined(separator: "\n")
    if let url, !jsIncludes(all, url) { out[0] += " \(url)" }
    if let hash, !jsIncludes(all, hash) { out.append("해시 \(tick(hash))") }
    var text = out.joined(separator: "\n")
    if jsLength(text) > 1800 { text = jsSlice(text, 0, 1799) + "…" }
    return text + "\n" + facts
  }
}

/// slackme-save's pack parts, natively: what LocalPack declares for the config being saved (risky mcpServers, the secret
/// files of its secretEnv names). The config's own rules are the loader's (ConfigLoader), so there is no extra check.
public struct LocalPackSaveSource: SavePackSource {
  public let paths: Paths
  public let home: String
  public let env: BotEnv

  public init(paths: Paths, home: String, env: BotEnv) {
    self.paths = paths
    self.home = home
    self.env = env
  }

  /// The source when this install has anything to declare (mcpServers in its config, or wording.json); nil otherwise,
  /// so a save runs exactly as it does without a pack.
  public static func forInstall(paths: Paths, home: String, env: BotEnv) -> LocalPackSaveSource? {
    let servers = (try? ConfigLoader.load(file: paths.configFile))?.mcpServers ?? []
    if servers.isEmpty && Wording.load(paths) == .absent { return nil }
    return LocalPackSaveSource(paths: paths, home: home, env: env)
  }

  public func describe(configFile: String) async throws -> (info: PackDescription, problem: SaveConfigProblem?) {
    let servers = (try? ConfigLoader.load(file: configFile))?.mcpServers ?? []
    let wording = Wording.load(paths)
    if servers.isEmpty && wording == .absent { return (.none, nil) }
    let tools = ToolLayout.secretKinds(servers: servers, paths: paths, home: home)
    return (LocalPack.describe(servers: servers, wording: wording, home: home, env: env, toolSecrets: tools), nil)
  }
}
