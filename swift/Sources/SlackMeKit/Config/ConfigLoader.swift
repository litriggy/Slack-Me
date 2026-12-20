import Foundation

/// Why `loadConfig` failed, with the text TS would have.
public enum ConfigError: JSErrorConvertible, CustomStringConvertible, Equatable {
  /// fs.readFileSync failed (e.g. "ENOENT: no such file or directory, open '<file>'").
  case read(message: String)
  /// JSON.parse failed (a SyntaxError with V8's message).
  case syntax(JSONParseError)
  /// The schema refused it: a ZodError with these issues (message = JSON.stringify(issues, null, 2)).
  case invalid([ConfigIssue])

  public var jsName: String {
    switch self {
    case .read: return "Error"
    case .syntax: return "SyntaxError"
    case .invalid: return "ZodError"
    }
  }

  public var jsMessage: String {
    switch self {
    case let .read(m): return m
    case let .syntax(e): return e.message
    case let .invalid(issues): return JSONWriter.stringify(.array(issues.map { .object($0.object) }), indent: 2)
    }
  }

  public var issues: [ConfigIssue]? { if case let .invalid(i) = self { return i } else { return nil } }
  public var description: String { jsMessage }
}

public enum ConfigLoader {
  /// `loadConfig(file)`: read, parse, validate, filter the question/knowledge channels to the allowlist.
  public static func load(file: String) throws(ConfigError) -> Config {
    let data: Data
    do {
      data = try Data(contentsOf: URL(fileURLWithPath: file))
    } catch {
      throw .read(message: nodeReadError(error, file))
    }
    return try parse(text: String(decoding: data, as: UTF8.self))
  }

  /// The same from the file's text.
  public static func parse(text: String) throws(ConfigError) -> Config {
    let raw: JSONValue
    do {
      raw = try JSONParser.parse(text)
    } catch {
      throw .syntax(error)
    }
    var issues: [ConfigIssue] = []
    let out = zParseValue(raw, schema, path: [], issues: &issues)
    // The newer blocks, validated with the same rules once the rest passed.
    var backends = Config.Backends()
    var sessionMemory = Config.SessionMemory()
    var hub = Config.Hub()
    var workStatus = Config.WorkStatus()
    var projects: [Config.Project] = []
    var mcpServers: [Config.MCPServer] = []
    var answerSkills = false
    var rex: Config.Rex?
    if issues.isEmpty, case let .object(o)? = out {
      if let b = o["backends"], let parsed = zParseValue(b, backendsSchema, path: ["backends"], issues: &issues) {
        backends = decodeBackends(parsed)
      }
      if let m = o["sessionMemory"], let parsed = zParseValue(m, sessionMemorySchema, path: ["sessionMemory"], issues: &issues) {
        sessionMemory = decodeSessionMemory(parsed)
      }
      if let h = o["hub"], let parsed = zParseValue(h, hubSchema, path: ["hub"], issues: &issues) {
        hub = decodeHub(parsed)
      }
      if let w = o["workStatus"], let parsed = zParseValue(w, workStatusSchema, path: ["workStatus"], issues: &issues) {
        workStatus = decodeWorkStatus(parsed)
      }
      if let p = o["projects"] {
        let before = issues.count
        if let parsed = zParseValue(p, projectsSchema, path: ["projects"], issues: &issues) {
          projects = decodeProjects(parsed)
          if issues.count == before { issues += projectIssues(projects) }
        }
      }
      if let v = o["answerSkills"], let parsed = zParseValue(v, .boolean, path: ["answerSkills"], issues: &issues) {
        answerSkills = parsed == .bool(true)
      }
      if let m = o["mcpServers"] {
        let before = issues.count
        if let parsed = zParseValue(m, mcpServersSchema, path: ["mcpServers"], issues: &issues) {
          mcpServers = decodeMCPServers(parsed)
          // The rules between fields, once every field is well-formed (no cascade of follow-up issues).
          if issues.count == before { issues += mcpServerIssues(mcpServers) }
        }
      }
      if let r = o["rex"] { rex = parseRex(r, mcpServers: mcpServers, issues: &issues) }
    }
    guard issues.isEmpty, case let .object(o)? = out else { throw .invalid(issues) }
    var cfg = decode(o)
    cfg.backends = backends
    cfg.sessionMemory = sessionMemory
    cfg.hub = hub
    cfg.workStatus = workStatus
    cfg.projects = projects
    cfg.mcpServers = mcpServers
    cfg.answerSkills = answerSkills
    cfg.rex = rex
    // Question and knowledge channels can never widen the allowlist.
    let allow = Set(cfg.trigger.channels.map(JSKey.init))
    cfg.trigger.questionChannels = cfg.trigger.questionChannels.filter { allow.contains(JSKey($0)) }
    cfg.knowledge.channels = cfg.knowledge.channels.filter { allow.contains(JSKey($0)) }
    return cfg
  }

  /// Node's message for a failed readFileSync.
  static func nodeReadError(_ error: Error, _ file: String) -> String {
    let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? (error as NSError).code
    switch Int32(code) {
    case ENOENT, Int32(NSFileReadNoSuchFileError): return "ENOENT: no such file or directory, open '\(file)'"
    case EACCES, Int32(NSFileReadNoPermissionError): return "EACCES: permission denied, open '\(file)'"
    case EISDIR: return "EISDIR: illegal operation on a directory, read"
    default:
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(atPath: file, isDirectory: &isDir), isDir.boolValue {
        return "EISDIR: illegal operation on a directory, read"
      }
      return "ENOENT: no such file or directory, open '\(file)'"
    }
  }

  // MARK: the schema (config.ts ConfigSchema, in its order)

  private static func str(_ d: String) -> ZField { ZField(schema: .string(regex: nil), presence: .defaulted(.string(d))) }
  private static func bool(_ d: Bool) -> ZField { ZField(schema: .boolean, presence: .defaulted(.bool(d))) }
  private static func intField(_ d: Double, _ checks: [ZNumberCheck]) -> ZField {
    ZField(schema: .number(int: true, checks: checks), presence: .defaulted(.number(d)))
  }
  private static func strings() -> ZSchema { .array(.string(regex: nil)) }
  private static func en(_ values: [String], _ d: String) -> ZField { ZField(schema: .oneOf(values.map { .string($0) }), presence: .defaulted(.string(d))) }
  private static func obj(_ shape: [(String, ZField)], _ presence: ZPresence, mode: ZObjectMode = .strip) -> ZField {
    ZField(schema: .object(shape, mode: mode), presence: presence)
  }
  private static let efforts = Config.Effort.allCases.map(\.rawValue)

  static let repoSchema: ZSchema = .object(
    [
      ("name", ZField(schema: .string(regex: JSRegex(#"^[A-Za-z0-9._-]+$"#)), presence: .required)),
      ("slug", ZField(schema: .string(regex: JSRegex(#"^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$"#)), presence: .required)),
      ("branch", str("main")),
    ], mode: .strip)

  static let schema: ZSchema = .object(
    [
      ("principal", obj([
        ("name", str("")), ("role", str("")), ("roleShort", str("")),
        ("pronoun", en(["he", "she", "they"], "they")),
        ("patterns", ZField(schema: strings(), presence: .defaulted([]))),
      ], .prefaulted([:]))),
      ("slack", obj([("workspaceUrl", str(""))], .prefaulted([:]))),
      ("watcher", obj([("enabled", bool(true))], .prefaulted([:]))),
      ("persona", obj([("learnVoice", bool(true))], .prefaulted([:]))),
      ("scope", obj([("refusal", str("")), ("offTopicRefusal", str(""))], .prefaulted([:]))),
      ("repos", ZField(schema: .array(repoSchema), presence: .defaulted([]))),
      ("repoMaxAgeSec", intField(300, [.positive])),
      ("repoRefreshIntervalSec", intField(900, [.positive])),
      ("answer", obj([
        ("model", str("sonnet")), ("deepEffort", en(efforts, "high")), ("quickModel", str("sonnet")),
        ("quickEffort", en(efforts, "medium")), ("routerModel", str("haiku")), ("timeoutSec", intField(300, [.positive])),
        ("maxConcurrent", intField(2, [.min(1)])), ("threadMessages", intField(30, [.min(1)])),
      ], .prefaulted([:]))),
      ("trigger", obj([
        ("channels", ZField(schema: .array(.string(regex: JSRegex(#"^[CG][A-Z0-9]+$"#))), presence: .defaulted([]))),
        ("questionChannels", ZField(schema: strings(), presence: .defaulted([]))),
        ("dms", bool(false)), ("posterModel", str("haiku")),
        ("postMode", en(["live", "shadow"], "live")), ("markPosts", bool(false)),
        ("maxRepliesPerThread", intField(0, [.min(0)])),
      ], .prefaulted([:]))),
      ("poll", obj([
        ("daySec", intField(180, [.min(60)])), ("nightSec", intField(900, [.min(60)])), ("dayMaxSec", intField(300, [.min(60)])),
        ("dayStartHour", intField(8, [.min(0), .max(23)])), ("dayEndHour", intField(23, [.min(1), .max(24)])),
      ], .optional)),
      ("knowledge", obj([
        ("channels", ZField(schema: strings(), presence: .defaulted([]))),
        ("intervalSec", intField(1800, [.positive])), ("model", str("sonnet")), ("maxDecisionsKb", intField(48, [.positive])),
        ("teamAuthors", ZField(schema: strings(), presence: .optional)),
        ("ownerNotesDirs", ZField(schema: strings(), presence: .optional)),
        ("ownerProfileFiles", ZField(schema: strings(), presence: .optional)),
        ("chatDecisions", obj([
          ("projects", ZField(schema: strings(), presence: .defaulted([]))),
          ("intervalMin", intField(Double(Config.ChatDecisions.defaults.intervalMin), [.positive])),
          ("model", str(Config.ChatDecisions.defaults.model)),
        ], .optional)),
      ], .prefaulted([:]))),
      ("review", obj([
        ("enabled", bool(true)), ("repos", ZField(schema: strings(), presence: .defaulted([]))),
        ("agyBin", str("agy")), ("agyModel", str("gemini-4-neon-xhigh")), ("agyFullCheckout", bool(false)),
        ("claudeModel", str("opus")), ("codeReviewLevel", en(Config.CodeReviewLevel.allCases.map(\.rawValue), "high")),
        ("timeoutMin", intField(25, [.positive])), ("maxDiffKb", intField(400, [.positive])),
        ("ownerAutoPost", bool(false)), ("autoApprove", bool(false)),
        ("approvalTtlHours", ZField(schema: .number(int: false, checks: [.positive]), presence: .defaulted(24))),
        ("maxQueue", intField(5, [.positive])), ("maxRunsPerPrPerDay", intField(8, [.positive])),
        ("site", obj([
          ("slug", ZField(schema: .string(regex: nil), presence: .required)),
          ("url", ZField(schema: .string(regex: nil), presence: .required)),
        ], .optional)),
      ], .prefaulted([:]))),
    ], mode: .loose)

  // MARK: the Swift-only blocks (strict: an unknown key, e.g. "gemini", is refused)

  static let backendsSchema: ZSchema = .object(
    [
      ("bins", obj([
        ("claude", ZField(schema: .string(regex: nil), presence: .optional)), ("codex", ZField(schema: .string(regex: nil), presence: .optional)),
      ], .prefaulted([:]), mode: .strict)),
      ("slack", en(Config.SlackTransport.allCases.map(\.rawValue), "connector")),
    ], mode: .strict)

  private static func positiveInt(_ d: Int) -> ZField { intField(Double(d), [.positive]) }
  static let sessionMemorySchema: ZSchema = .object(
    [
      ("enabled", bool(SessionMemoryDefaults.enabled)),
      ("record", obj([
        ("decisions", bool(SessionMemoryDefaults.recordDecisions)), ("results", bool(SessionMemoryDefaults.recordResults)),
        ("process", bool(SessionMemoryDefaults.recordProcess)),
      ], .prefaulted([:]), mode: .strict)),
      ("audience", en(Config.SessionMemory.Audience.allCases.map(\.rawValue), SessionMemoryDefaults.audience.rawValue)),
      ("idleMin", positiveInt(SessionMemoryDefaults.idleMin)),
      ("intervalMin", positiveInt(SessionMemoryDefaults.intervalMin)),
      ("model", str(SessionMemoryDefaults.model)),
      ("maxChunksPerRun", positiveInt(SessionMemoryDefaults.maxChunksPerRun)),
      ("keepSessions", positiveInt(SessionMemoryDefaults.keepSessions)),
      ("keepDays", positiveInt(SessionMemoryDefaults.keepDays)),
      ("retention", en(Config.SessionMemory.Retention.allCases.map(\.rawValue), SessionMemoryDefaults.retention.rawValue)),
    ], mode: .strict)

  static let hubSchema: ZSchema = .object(
    [
      ("enabled", bool(HubDefaults.enabled)),
      ("dir", str(HubDefaults.dir)),
      ("intervalMin", positiveInt(HubDefaults.intervalMin)),
      ("collect", obj([
        ("memory", bool(HubDefaults.collectMemory)), ("dualBrain", bool(HubDefaults.collectDualBrain)),
        ("plans", bool(HubDefaults.collectPlans)), ("notes", bool(HubDefaults.collectNotes)),
        ("recaps", bool(HubDefaults.collectRecaps)),
      ], .prefaulted([:]), mode: .strict)),
      ("docsModel", str(HubDefaults.docsModel)),
      ("maxDocsPerRun", positiveInt(HubDefaults.maxDocsPerRun)),
    ], mode: .strict)

  static let workStatusSchema: ZSchema = .object(
    [
      ("enabled", bool(WorkStatusDefaults.enabled)),
      ("intervalMin", positiveInt(WorkStatusDefaults.intervalMin)),
      ("days", positiveInt(WorkStatusDefaults.days)),
      ("people", ZField(schema: strings(), presence: .defaulted([]))),
    ], mode: .strict)

  static let projectsSchema: ZSchema = .array(
    .object(
      [
        ("name", ZField(schema: .string(regex: nil), presence: .required)),
        ("dirs", ZField(schema: strings(), presence: .defaulted([]))),
        ("repos", ZField(schema: strings(), presence: .defaulted([]))),
        ("channels", ZField(schema: strings(), presence: .defaulted([]))),
        ("members", ZField(schema: strings(), presence: .defaulted([]))),
      ], mode: .strict))

  /// The rules between projects: a name (trimmed) and no two the same (case aside).
  static func projectIssues(_ projects: [Config.Project]) -> [ConfigIssue] {
    var out: [ConfigIssue] = []
    var seen = Set<String>()
    for (i, p) in projects.enumerated() {
      let at: [JSONValue] = ["projects", .number(Double(i)), "name"]
      let name = jsTrim(p.name)
      if name.isEmpty {
        out.append(custom(at, "Invalid name: a project needs one"))
      } else if !seen.insert(name.lowercased()).inserted {
        out.append(custom(at, "\"\(name)\" is already a project's name"))
      }
    }
    return out
  }

  // MARK: mcpServers (Swift only; private/mcp-skills/DESIGN.md §2.1)

  /// A server id: lower-case, digits and "-" (never "_": tool names are mcp__<id>__<tool>).
  public static let mcpServerId = JSRegex(#"^[a-z0-9][a-z0-9-]{0,31}$"#)
  /// An MCP tool name.
  public static let mcpToolName = JSRegex(#"^[A-Za-z0-9_-]{1,64}$"#)
  /// An environment variable name (also safe as a ChildEnvs strip fragment).
  public static let envName = JSRegex(#"^[A-Za-z_][A-Za-z0-9_]*$"#)

  private static func list(_ re: JSRegex) -> ZField { ZField(schema: .array(.string(regex: re)), presence: .defaulted([])) }
  static let mcpServersSchema: ZSchema = .record(
    .object(
      [
        ("command", ZField(schema: .string(regex: nil), presence: .required)),
        ("args", ZField(schema: strings(), presence: .defaulted([]))),
        ("env", ZField(schema: .record(.string(regex: nil), key: envName), presence: .defaulted([:]))),
        ("secretEnv", list(envName)),
        ("tools", list(mcpToolName)),
        ("approvalTools", list(mcpToolName)),
        ("preflight", ZField(schema: .record(.string(regex: mcpToolName), key: mcpToolName), presence: .defaulted([:]))),
        ("autoExecute", list(mcpToolName)),
        ("timeoutSec", positiveInt(60)),
      ], mode: .strict),
    key: mcpServerId)

  private static func custom(_ path: [JSONValue], _ message: String) -> ConfigIssue {
    ConfigIssue([("code", "custom"), ("path", .array(path)), ("message", .string(message))])
  }

  /// The rules between fields (zod superRefine style: code "custom"), per server in order.
  static func mcpServerIssues(_ servers: [Config.MCPServer]) -> [ConfigIssue] {
    var out: [ConfigIssue] = []
    for s in servers {
      let at: [JSONValue] = ["mcpServers", .string(s.id)]
      if !(jsStartsWith(s.command, "/") || jsStartsWith(s.command, "~/")) || jsTrim(s.command) == "/" || jsTrim(s.command) == "~/" {
        out.append(custom(at + ["command"], "Invalid command: must be an absolute path or start with ~/"))
      }
      for (i, t) in s.approvalTools.enumerated() where s.tools.contains(where: { jsStrictEquals($0, t) }) {
        out.append(custom(at + ["approvalTools", .number(Double(i))], "\"\(t)\" is also in tools: a tool is either read-only (tools) or approved first (approvalTools)"))
      }
      for p in s.preflight {
        if !s.approvalTools.contains(where: { jsStrictEquals($0, p.tool) }) {
          out.append(custom(at + ["preflight", .string(p.tool)], "\"\(p.tool)\" is not in approvalTools"))
        }
        if s.approvalTools.contains(where: { jsStrictEquals($0, p.check) }) {
          out.append(custom(at + ["preflight", .string(p.tool)], "\"\(p.check)\" is an approval tool: a preflight must be read-only"))
        }
      }
      for (i, t) in s.autoExecute.enumerated() {
        if !s.approvalTools.contains(where: { jsStrictEquals($0, t) }) {
          out.append(custom(at + ["autoExecute", .number(Double(i))], "\"\(t)\" is not in approvalTools: only an approval tool can run without the ✅"))
        } else if s.preflightTool(for: t) == nil {
          out.append(custom(at + ["autoExecute", .number(Double(i))], "\"\(t)\" has no preflight: a tool runs without the ✅ only after its check passes"))
        }
      }
      if !s.tools.isEmpty && !s.secretEnv.isEmpty {
        out.append(custom(at + ["secretEnv"], "Invalid secretEnv: a server with tools is started by claude from its MCP config, so it gets no secrets (put the secret tools on a server of their own)"))
      }
    }
    return out
  }

  private static func decodeMCPServers(_ v: JSONValue) -> [Config.MCPServer] {
    guard let o = v.objectValue else { return [] }
    return o.compactMap { id, value -> Config.MCPServer? in
      guard let x = value.objectValue else { return nil }
      return Config.MCPServer(
        id: id, command: s(x, "command"), args: a(x, "args"), env: ob(x, "env").map { (key: $0.key, value: $0.value.stringValue ?? "") },
        secretEnv: a(x, "secretEnv"), tools: a(x, "tools"), approvalTools: a(x, "approvalTools"),
        preflight: ob(x, "preflight").map { (tool: $0.key, check: $0.value.stringValue ?? "") }, autoExecute: a(x, "autoExecute"),
        timeoutSec: i(x, "timeoutSec"))
    }
  }

  // MARK: decoding the validated output (every value is present and well-typed here)

  private static func s(_ o: JSObject, _ k: String) -> String { o[k]?.stringValue ?? "" }
  private static func b(_ o: JSObject, _ k: String) -> Bool { o[k]?.boolValue ?? false }
  private static func i(_ o: JSObject, _ k: String) -> Int { o[k]?.intValue ?? 0 }
  private static func a(_ o: JSObject, _ k: String) -> [String] { o[k]?.arrayValue?.compactMap(\.stringValue) ?? [] }
  private static func oa(_ o: JSObject, _ k: String) -> [String]? { o[k]?.arrayValue?.compactMap(\.stringValue) }
  private static func ob(_ o: JSObject, _ k: String) -> JSObject { o[k]?.objectValue ?? JSObject() }

  static func decode(_ o: JSObject) -> Config {
    let p = ob(o, "principal")
    let an = ob(o, "answer")
    let t = ob(o, "trigger")
    let k = ob(o, "knowledge")
    let r = ob(o, "review")
    return Config(
      principal: .init(
        name: s(p, "name"), role: s(p, "role"), roleShort: s(p, "roleShort"),
        pronoun: Config.Pronoun(rawValue: s(p, "pronoun")) ?? .they, patterns: a(p, "patterns")),
      slack: .init(workspaceUrl: s(ob(o, "slack"), "workspaceUrl")),
      watcher: .init(enabled: b(ob(o, "watcher"), "enabled")),
      persona: .init(learnVoice: b(ob(o, "persona"), "learnVoice")),
      scope: .init(refusal: s(ob(o, "scope"), "refusal"), offTopicRefusal: s(ob(o, "scope"), "offTopicRefusal")),
      repos: (o["repos"]?.arrayValue ?? []).compactMap(\.objectValue).map { .init(name: s($0, "name"), slug: s($0, "slug"), branch: s($0, "branch")) },
      repoMaxAgeSec: i(o, "repoMaxAgeSec"),
      repoRefreshIntervalSec: i(o, "repoRefreshIntervalSec"),
      answer: .init(
        model: s(an, "model"), deepEffort: Config.Effort(rawValue: s(an, "deepEffort")) ?? .high, quickModel: s(an, "quickModel"),
        quickEffort: Config.Effort(rawValue: s(an, "quickEffort")) ?? .medium, routerModel: s(an, "routerModel"),
        timeoutSec: i(an, "timeoutSec"), maxConcurrent: i(an, "maxConcurrent"), threadMessages: i(an, "threadMessages")),
      trigger: .init(
        channels: a(t, "channels"), questionChannels: a(t, "questionChannels"), dms: b(t, "dms"),
        posterModel: s(t, "posterModel"),
        postMode: Config.PostMode(rawValue: s(t, "postMode")) ?? .live, markPosts: b(t, "markPosts"),
        maxRepliesPerThread: i(t, "maxRepliesPerThread")),
      poll: o["poll"]?.objectValue.map {
        .init(daySec: i($0, "daySec"), nightSec: i($0, "nightSec"), dayMaxSec: i($0, "dayMaxSec"), dayStartHour: i($0, "dayStartHour"), dayEndHour: i($0, "dayEndHour"))
      },
      knowledge: .init(
        channels: a(k, "channels"), intervalSec: i(k, "intervalSec"), model: s(k, "model"), maxDecisionsKb: i(k, "maxDecisionsKb"),
        authorPatterns: oa(k, "teamAuthors"), ownerNotesDirs: oa(k, "ownerNotesDirs"), ownerProfileFiles: oa(k, "ownerProfileFiles"),
        chatDecisions: k["chatDecisions"]?.objectValue.map { .init(roots: a($0, "projects"), intervalMin: i($0, "intervalMin"), model: s($0, "model")) }),
      review: .init(
        enabled: b(r, "enabled"), repos: a(r, "repos"), agyBin: s(r, "agyBin"), agyModel: s(r, "agyModel"),
        agyFullCheckout: b(r, "agyFullCheckout"), claudeModel: s(r, "claudeModel"),
        codeReviewLevel: Config.CodeReviewLevel(rawValue: s(r, "codeReviewLevel")) ?? .high, timeoutMin: i(r, "timeoutMin"),
        maxDiffKb: i(r, "maxDiffKb"), ownerAutoPost: b(r, "ownerAutoPost"), autoApprove: b(r, "autoApprove"),
        approvalTtlHours: r["approvalTtlHours"]?.numberValue ?? 24, maxQueue: i(r, "maxQueue"), maxRunsPerPrPerDay: i(r, "maxRunsPerPrPerDay"),
        site: r["site"]?.objectValue.map { .init(slug: s($0, "slug"), url: s($0, "url")) }),
      backends: .init(),
      sessionMemory: .init(),
      hub: .init())
  }

  private static func decodeBackends(_ v: JSONValue) -> Config.Backends {
    var out = Config.Backends()
    guard let o = v.objectValue else { return out }
    let bins = ob(o, "bins")
    out.bins = Config.Bins(claude: bins["claude"]?.stringValue, codex: bins["codex"]?.stringValue)
    out.slack = Config.SlackTransport(rawValue: s(o, "slack")) ?? .connector
    return out
  }

  private static func decodeSessionMemory(_ v: JSONValue) -> Config.SessionMemory {
    var out = Config.SessionMemory()
    guard let o = v.objectValue else { return out }
    out.enabled = b(o, "enabled")
    let r = ob(o, "record")
    out.record = .init(decisions: b(r, "decisions"), results: b(r, "results"), process: b(r, "process"))
    out.audience = Config.SessionMemory.Audience(rawValue: s(o, "audience")) ?? SessionMemoryDefaults.audience
    out.idleMin = i(o, "idleMin")
    out.intervalMin = i(o, "intervalMin")
    out.model = s(o, "model")
    out.maxChunksPerRun = i(o, "maxChunksPerRun")
    out.keepSessions = i(o, "keepSessions")
    out.keepDays = i(o, "keepDays")
    out.retention = Config.SessionMemory.Retention(rawValue: s(o, "retention")) ?? SessionMemoryDefaults.retention
    return out
  }

  private static func decodeHub(_ v: JSONValue) -> Config.Hub {
    var out = Config.Hub()
    guard let o = v.objectValue else { return out }
    out.enabled = b(o, "enabled")
    out.dir = s(o, "dir")
    out.intervalMin = i(o, "intervalMin")
    let c = ob(o, "collect")
    out.collect = .init(memory: b(c, "memory"), dualBrain: b(c, "dualBrain"), plans: b(c, "plans"), notes: b(c, "notes"), recaps: b(c, "recaps"))
    out.docsModel = s(o, "docsModel")
    out.maxDocsPerRun = i(o, "maxDocsPerRun")
    return out
  }

  private static func decodeProjects(_ v: JSONValue) -> [Config.Project] {
    (v.arrayValue ?? []).compactMap { $0.objectValue }.map { o in
      Config.Project(name: jsTrim(s(o, "name")), dirs: a(o, "dirs"), repos: a(o, "repos"), channels: a(o, "channels"), members: a(o, "members"))
    }
  }

  private static func decodeWorkStatus(_ v: JSONValue) -> Config.WorkStatus {
    var out = Config.WorkStatus()
    guard let o = v.objectValue else { return out }
    out.enabled = b(o, "enabled")
    out.intervalMin = i(o, "intervalMin")
    out.days = i(o, "days")
    out.people = a(o, "people")
    return out
  }
}
