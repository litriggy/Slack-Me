// app-save.ts first run: `init` (a shared install's setup screen: data root from templates/, folders 0700, .env 0600,
// the config LAST, refused once a config exists under either name) and `secret` (the Claude token → .env; Swift only,
// plan §4: also the Slack user token of the Web API transport). The only .env keys the app writes, each with the one
// shape it accepts; values are never echoed, not even a length. Swift only: init's optional `rex` (the hosts ticked in
// 시작하기's "원격 Rex" list) becomes the config's rex block; without it the request and the config are as before. Swift
// only: `secret` also takes a tool's secret, a key in some configured mcpServers entry's secretEnv (never a name the bot
// or the app own), as one line; a key file's value must be an existing file's absolute or ~/ path.

import Darwin

extension Save {
  private static let approverId = JSRegex("^[UW][A-Z0-9]{6,20}$")
  private static let approverName = JSRegex(##"^[^\r\n"'\\#=$`]{1,60}$"##)
  private static let tokenShape = JSRegex("^[A-Za-z0-9._~+/=-]{20,512}$")
  private static let secretKeys = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "SLACK_USER_TOKEN"]
  /// The Slack user token (xoxp-) the Web API transport posts and reads with; a bot or app token is no use there.
  private static let slackUserToken = JSRegex("^xoxp-[A-Za-z0-9-]{10,500}$")
  private static let plainValue = JSRegex("^[A-Za-z0-9._~+/=:-]+$")
  private static let envLine = JSRegex(#"^\s*(?:export\s+)?([A-Z0-9_]+)\s*="#)
  private static let lineBreak = JSRegex("[\\r\\n]")
  private static let leadingHash = JSRegex("^#")
  private static let channelId = JSRegex("^[CG][A-Z0-9]{6,20}$")
  private static let githubRepo = JSRegex(#"^https:\/\/github\.com\/([A-Za-z0-9._-]+)\/([A-Za-z0-9._-]+?)(?:\.git)?\/?$"#)
  private static let trailingSlashes = JSRegex(#"\/+$"#)
  private static let slackURL = JSRegex(#"^https:\/\/[a-z0-9-]+(?:\.enterprise)?\.slack\.com$"#)

  private static func refuse(_ error: String) -> JSObject { ["ok": false, "error": .string(error)] }

  static func initInstall(_ op: JSObject, _ ctx: Context) async throws -> JSObject {
    let data = ctx.paths.dataRoot
    if Paths.configNames.contains(where: { FS.exists(JSPath.join(data, "config", $0)) }) {
      return refuse("이미 설정이 있어요 · 설정 페이지에서 바꿔 주세요")
    }
    let configFile = JSPath.join(data, "config", Paths.configNames[0])
    let principal = op["principal"]?.objectValue  // `op.principal?.x`: only an object has fields
    let name = jsTrim(str(principal?["name"]))
    if !approverName.test(name) { return refuse("이름을 확인해 주세요 (1–60자, 따옴표·# 없이)") }
    let id = jsTrim(str(op["slackUserId"]))
    if !approverId.test(id) { return refuse("Slack 멤버 ID 형식이 아니에요 (U로 시작)") }
    let role = jsTrim(str(principal?["role"]))
    if jsLength(role) > 120 || lineBreak.test(role) { return refuse("역할은 한 줄, 120자 안으로 적어 주세요") }
    let pronoun: String
    switch principal?["pronoun"] {
    case .string("he")?: pronoun = "he"
    case .string("she")?: pronoun = "she"
    default: pronoun = "they"
    }
    let rawChannels: [JSONValue]
    switch op["channels"] {
    case nil, .null?: rawChannels = []
    case let .array(a)?: rawChannels = a
    default: throw JSThrown.type("(op.channels ?? []).map is not a function")
    }
    let channels = rawChannels.map { c -> (id: String, name: String) in
      let o = c.objectValue
      return (jsTrim(str(o?["id"])), jsSlice(leadingHash.replace(jsTrim(str(o?["name"])), with: ""), 0, 80))
    }
    if let bad = channels.first(where: { !channelId.test($0.id) }) {
      return refuse("채널 ID 형식이 아니에요: \(jsSlice(bad.id, 0, 24))")
    }
    let rawRepos: [JSONValue]
    switch op["repos"] {
    case nil, .null?: rawRepos = []
    case let .array(a)?: rawRepos = a
    case let .string(s)?: rawRepos = s.unicodeScalars.map { .string(String($0)) }  // a string iterates its characters
    case let .number(n)?: throw JSThrown.type("number \(jsNumberToString(n)) is not iterable (cannot read property Symbol(Symbol.iterator))")
    case let .bool(b)?: throw JSThrown.type("boolean \(b) is not iterable (cannot read property Symbol(Symbol.iterator))")
    case .object?: throw JSThrown.type("object is not iterable (cannot read property Symbol(Symbol.iterator))")
    }
    var repos: [(name: String, slug: String)] = []
    for raw in rawRepos {
      guard let m = githubRepo.exec(jsTrim(jsToString(raw))), let owner = m[1], let repo = m[2] else {
        return refuse("GitHub 레포 주소가 아니에요: \(jsSlice(jsToString(raw), 0, 80))")
      }
      let slug = "\(owner)/\(repo)"
      if repos.contains(where: { jsStrictEquals($0.slug, slug) }) { continue }
      repos.append((repos.contains { jsStrictEquals($0.name, repo) } ? "\(owner)-\(repo)" : repo, slug))
    }
    let workspaceUrl = trailingSlashes.replace(jsTrim(str(op["workspaceUrl"])), with: "")
    if !workspaceUrl.isEmpty && !slackURL.test(workspaceUrl) { return refuse("Slack 주소 형식이 아니에요") }
    // `rex`: {"hosts": [one or more]} only; each host is the loader's to check (below, with the whole config).
    var rex: JSONValue?
    switch op["rex"] {
    case nil, .null?: rex = nil
    case let .object(r)? where r.keys.allSatisfy({ $0 == "hosts" }):
      guard case let .array(hosts)? = r["hosts"], !hosts.isEmpty else { return refuse("원격 Rex 호스트 형식이 아니에요") }
      rex = .object(["hosts": .array(hosts)])
    default: return refuse("원격 Rex 호스트 형식이 아니에요")
    }

    guard case var .object(cfg) = try JSONParser.parse(try FS.readText(JSPath.join(ctx.paths.templatesDir, "config.json"))) else {
      throw JSThrown.type("Cannot set properties of undefined (setting 'workspaceUrl')")
    }
    var p = cfg["principal"]?.objectValue ?? JSObject()  // { ...cfg.principal, name, role, roleShort, pronoun }
    p["name"] = .string(name)
    p["role"] = .string(role)
    p["roleShort"] = .string(role)
    p["pronoun"] = .string(pronoun)
    cfg["principal"] = .object(p)
    try setField(&cfg, "slack", "workspaceUrl", .string(workspaceUrl))
    cfg["repos"] = .array(repos.map { .object(["name": .string($0.name), "slug": .string($0.slug), "branch": "main"]) })
    try setField(&cfg, "trigger", "channels", .array(channels.map { .string($0.id) }))
    var names = JSObject()
    for c in channels where !c.name.isEmpty { names[c.id] = .string(c.name) }
    try setField(&cfg, "trigger", "channelNames", .object(names))
    try setField(&cfg, "trigger", "postMode", op["postMode"] == .string("live") ? "live" : "shadow")
    try setField(&cfg, "knowledge", "channels", .array(channels.map { .string($0.id) }))
    try setField(&cfg, "knowledge", "ownerProfileFiles", [.string(JSPath.join(ctx.paths.profileDir, "owner-preferences.md"))])
    if let rex { cfg["rex"] = rex }
    let text = JSONWriter.stringify(.object(cfg), indent: 2) + "\n"
    // The bot's own schema decides before anything is written (then the pack's check, on a scratch copy).
    do {
      _ = try ConfigLoader.parse(text: text)
    } catch {
      return refuse("설정 검사 실패: \(jsSlice(jsMessage(error), 0, 160))")
    }
    if let pack = ctx.pack {
      let scratch = JSPath.join(ctx.tmpDir, "slackme-init-\(ctx.pid)-\(ctx.clock.nowMs()).json")
      try FS.writeFile(scratch, text, mode: 0o600)
      defer { FS.rm(scratch) }
      if let problem = try await pack.describe(configFile: scratch).problem {
        return refuse("설정 검사 실패: \(jsSlice(problem.message, 0, 160))")
      }
    }

    var created: [String] = []
    for rel in ["config", "state", "workspace/knowledge", "profile", "review", ".claude-home"] {
      let dir = JSPath.join(data, rel)
      if FS.exists(dir) { continue }
      try FS.mkdirp(dir, mode: 0o700)
      created.append("\(rel)/")
    }
    func put(_ rel: String, _ tpl: String, _ mode: mode_t) throws {
      let file = JSPath.join(data, rel)
      if FS.exists(file) { return }
      try writeAtomic(file, Array(try FS.readText(JSPath.join(ctx.paths.templatesDir, tpl)).utf8), mode: mode, ctx)
      created.append(rel)
    }
    try put("workspace/AGENTS.md", "AGENTS.md", 0o644)
    try put("profile/owner-preferences.md", "owner-preferences.md", 0o600)
    try upsertEnv([("APPROVER_USER_ID", id), ("APPROVER_NAME", name)], ctx)
    created.append(".env")
    // Whole file or nothing: written beside it, then linked into place (fails if a config appeared meanwhile).
    let tmp = "\(configFile).init-\(ctx.pid)"
    try FS.writeFile(tmp, text, mode: 0o600)
    defer { FS.rm(tmp) }
    if link(tmp, configFile) != 0 { throw FS.failure(errno, "link", tmp, dest: configFile) }
    created.append("config/\(Paths.configNames[0])")
    return ["ok": true, "changed": .array(created.map { .string($0) })]
  }

  /// `cfg[block][key] = v` on the template (TS throws the same way when the block is missing).
  private static func setField(_ cfg: inout JSObject, _ block: String, _ key: String, _ v: JSONValue) throws {
    switch cfg[block] {
    case var .object(o)?:
      o[key] = v
      cfg[block] = .object(o)
    case nil: throw JSThrown.type("Cannot set properties of undefined (setting '\(key)')")
    case .null?: throw JSThrown.type("Cannot set properties of null (setting '\(key)')")
    case .array?: break  // a named property on an array: invisible in JSON
    case let x?: throw JSThrown.type("Cannot create property '\(key)' on \(x.stringValue != nil ? "string" : x.numberValue != nil ? "number" : "boolean") '\(jsToString(x))'")
    }
  }

  /// The Claude token for sandboxed answer runs, the Slack user token, or (Swift only) a tool's secret → DATA_ROOT/.env.
  static func saveSecret(_ op: JSObject, _ ctx: Context) throws -> JSObject {
    let key = str(op["key"])
    if !secretKeys.contains(key) {
      guard let kind = toolSecretKind(key, ctx) else { return refuse("저장할 수 없는 항목이에요") }
      return try saveToolSecret(key, kind: kind, value: jsTrim(str(op["value"])), ctx)
    }
    let value = jsTrim(str(op["value"]))
    if key == "SLACK_USER_TOKEN" {
      if !slackUserToken.test(value) { return refuse("Slack 사용자 토큰(xoxp-…) 형식이 아니에요 · 앱 설정의 User OAuth Token을 그대로 붙여 넣어 주세요") }
    } else if !tokenShape.test(value) {
      return refuse("토큰 형식이 아니에요 · claude setup-token이 준 값을 그대로 붙여 넣어 주세요")
    }
    try FS.mkdirp(ctx.paths.dataRoot, mode: 0o700)
    try upsertEnv([(key, value)], ctx)
    return ["ok": true, "changed": [.string(key)]]
  }

  /// A tool secret's value: one line without quotes or backslashes (written as `"v"` when not plain, which dotenv reads
  /// back as is), at most this long.
  private static let toolSecretMax = 4096
  private static let toolSecretRefused = JSRegex(#"[\u0000-\u001F\u007F"\\]"#)

  /// The kind of a tool's secret `key`, or nil when it is none: the key is upper-case (the .env line shape), no name the
  /// bot, the app or the system own (ToolManifest.reservedEnv: never APPROVER_*, SLACK_*… through this door), and in
  /// the secretEnv of a configured mcpServers entry. The kind is the installed package's (ToolLayout.package); a server
  /// written by hand has its first secretEnv as a key file (LocalPack's rule) and the others as values. Any file → file.
  static func toolSecretKind(_ key: String, _ ctx: Context) -> ToolSecret.Kind? {
    guard ToolManifest.secretEnvPattern.test(key), !ToolManifest.reservedEnv(key), let cfg = try? ConfigLoader.load(file: ctx.paths.configFile) else {
      return nil
    }
    var kind: ToolSecret.Kind?
    for s in cfg.mcpServers where s.secretEnv.contains(where: { jsStrictEquals($0, key) }) {
      let k: ToolSecret.Kind
      if let m = ToolLayout.package(for: s, paths: ctx.paths, home: ctx.home), let t = m.secrets.first(where: { jsStrictEquals($0.env, key) }) {
        k = t.kind
      } else {
        k = jsStrictEquals(s.secretEnv.first ?? "", key) ? .file : .value
      }
      if k == .file { return .file }
      kind = k
    }
    return kind
  }

  /// A tool's secret → .env (0600), never echoed: a value is one line without quotes or backslashes; a file is an
  /// existing file's absolute (or ~/) path.
  private static func saveToolSecret(_ key: String, kind: ToolSecret.Kind, value: String, _ ctx: Context) throws -> JSObject {
    if value.isEmpty { return refuse("값이 비어 있어요") }
    if jsLength(value) > toolSecretMax { return refuse("값이 너무 길어요 (\(toolSecretMax)자까지)") }
    if toolSecretRefused.test(value) { return refuse("값은 한 줄로, 따옴표(\")와 역슬래시(\\) 없이 넣어 주세요") }
    if kind == .file {
      let absolute = jsStartsWith(value, "/") || jsStartsWith(value, "~/")
      guard absolute, let st = try? FS.stat(expandHome(value, home: ctx.home)), !st.isDirectory else {
        return refuse("키 파일을 찾지 못했어요 · 이 맥에 있는 파일의 전체 경로(/… 또는 ~/…)를 넣어 주세요")
      }
    }
    try FS.mkdirp(ctx.paths.dataRoot, mode: 0o700)
    try upsertEnv([(key, value)], ctx)
    return ["ok": true, "changed": [.string(key)]]
  }

  /// `"v"` unless it is plain.
  private static func envValue(_ v: String) -> String { plainValue.test(v) ? v : "\"\(v)\"" }

  /// Sets keys in DATA_ROOT/.env (0600, tmp + rename), every other line kept. The first line of a key gets the new
  /// value; a later duplicate goes (dotenv would let the last one win). Callers validated the values.
  static func upsertEnv(_ values: [(key: String, value: String)], _ ctx: Context) throws {
    let file = ctx.paths.envFile
    let lines = FS.exists(file) ? jsSplit(try FS.readText(file), "\n") : []
    var left = values
    var out: [String] = []
    for l in lines {
      guard let k = envLine.exec(l)?[1], values.contains(where: { jsStrictEquals($0.key, k) }) else {
        out.append(l)
        continue
      }
      guard let i = left.firstIndex(where: { jsStrictEquals($0.key, k) }) else { continue }
      out.append("\(k)=\(envValue(left.remove(at: i).value))")
    }
    while out.last == "" { out.removeLast() }
    for (k, v) in left { out.append("\(k)=\(envValue(v))") }
    try writeAtomic(file, Array((out.joined(separator: "\n") + "\n").utf8), mode: 0o600, ctx)
    chmod(file, 0o600)
  }
}
