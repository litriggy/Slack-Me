// Actions and the pack (plan §6). A pack is an install's extension (its own <action> types, prompt wording, config
// blocks, dashboard lines). In Swift it is native and data-driven: SlackMePack's LocalPack, from the config's
// mcpServers and config/wording.json (private/mcp-skills/DESIGN.md); the core only sees these protocols. bigints cross
// as decimal strings.

/// An action a pack parsed from an answer (approvals.ts ActionRecord): a JSON object whose string `type` names it.
public struct ActionRecord: Sendable, Equatable {
  public private(set) var object: JSObject
  public var type: String { object["type"]?.stringValue ?? "" }

  /// nil unless `type` is a string.
  public init?(_ object: JSObject) {
    guard object["type"]?.stringValue != nil else { return nil }
    self.object = object
  }

  public init(type: String, fields: JSObject = JSObject()) {
    var o = JSObject()
    o["type"] = .string(type)
    for (k, v) in fields where k != "type" { o[k] = v }
    object = o
  }

  public subscript(key: String) -> JSONValue? { object[key] }
  public var json: JSONValue { .object(object) }
}

public enum ParseActionResult: Sendable, Equatable {
  case ok(ActionRecord)
  case failed(String)
}

/// What running one action came to (packs.ts ActionRun).
public struct ActionRun: Sendable, Equatable {
  public enum Status: String, Sendable { case done, failed }
  public struct Activity: Sendable, Equatable {
    public var status: String
    public var url: String?
    public init(status: String, url: String? = nil) {
      self.status = status
      self.url = url
    }
  }
  public var status: Status
  /// Kept on the approval (e.g. a transaction hash); alreadyDone() gets it back.
  public var result: String
  /// The message to post.
  public var text: String
  /// Added to today's total (decimal BigInt string, the pack's own unit).
  public var spent: String?
  /// An activity-log line (none for a dry run).
  public var activity: Activity?
  public init(status: Status, result: String, text: String, spent: String? = nil, activity: Activity? = nil) {
    self.status = status
    self.result = result
    self.text = text
    self.spent = spent
    self.activity = activity
  }
}

/// Approve/reject emoji and the deadline (packs.ts ApprovalControls).
public struct ApprovalControls: Sendable, Equatable {
  public var approveEmoji: String
  public var rejectEmoji: String
  /// Minutes an approval request stays open.
  public var ttlMin: Double
  public init(approveEmoji: String, rejectEmoji: String, ttlMin: Double) {
    self.approveEmoji = approveEmoji
    self.rejectEmoji = rejectEmoji
    self.ttlMin = ttlMin
  }
  /// ✅ / ❌ and 30 minutes.
  public static let `default` = ApprovalControls(approveEmoji: "white_check_mark", rejectEmoji: "x", ttlMin: 30)
}

/// The approval request the pack words (ActionHandler.approvalRequest's argument).
public struct ApprovalRequestInput: Sendable, Equatable {
  public var id: String
  public var requester: String
  public var action: ActionRecord
  public var preflight: String
  public var dryRun: Bool
  public init(id: String, requester: String, action: ActionRecord, preflight: String, dryRun: Bool) {
    self.id = id
    self.requester = requester
    self.action = action
    self.preflight = preflight
    self.dryRun = dryRun
  }
}

/// The seam every action runs through: the external pack now, a Rex provider later (plan §6). Every call may
/// suspend (it crosses a process boundary); members a provider lacks return nil where noted (core falls back).
public protocol ActionProvider: Sendable {
  /// The <action> types it handles.
  var actionTypes: [String] { get }
  func parseAction(_ obj: JSObject) async throws -> ParseActionResult
  /// nil: no describeAction (core falls back to JSON.stringify(a)).
  func describeAction(_ a: ActionRecord) async throws -> String?
  /// What the action moves, display-ready ("30 TOKEN"); nil when nothing.
  func actionAmount(_ a: ActionRecord) async throws -> String?
  /// Equal actions give equal keys; nil: no actionKey (core falls back to stableKey).
  func actionKey(_ a: JSONValue) async throws -> String?
  /// Problems that stop the action (empty = ok). spentToday: decimal string.
  func policy(_ a: ActionRecord, spentToday: String) async throws -> [String]
  /// Why this install cannot run it at all; nil = ready.
  func notReady(_ a: ActionRecord) async throws -> String?
  /// A dry check for the approval request: one line, never sends anything.
  func preflight(_ a: ActionRecord) async throws -> String
  /// Run without waiting for the approver.
  func autoExecute(_ a: ActionRecord) async throws -> Bool
  /// Swift only: this action always waits for the approver's ✅ — the approver's own request is NOT its approval here,
  /// and autoExecute is not asked (a command on a remote host). Default false (ActionProvider extension).
  func alwaysAsk(_ a: ActionRecord) async throws -> Bool
  func approvalRequest(_ r: ApprovalRequestInput) async throws -> String
  /// The same action already ran (result: what execute kept) or is running in this thread.
  func alreadyDone(id: String, result: String?) async throws -> String
  /// Re-checks and runs it (dryRun: check only). Throws with the reason to post when it cannot. Never retried.
  func execute(_ a: ActionRecord, id: String, dryRun: Bool, spentToday: String) async throws -> ActionRun
}

extension ActionProvider {
  /// The approver's own request is its approval (TS): every provider but one that says otherwise.
  public func alwaysAsk(_ a: ActionRecord) async throws -> Bool { false }
}

/// A config path group the app must confirm before saving (app-save RISKY).
public struct RiskyPaths: Sendable, Equatable {
  public var group: String
  public var paths: [String]
  public init(group: String, paths: [String]) {
    self.group = group
    self.paths = paths
  }
}

/// MCP servers for a model run plus the tool names to allow (claude --mcp-config / --allowedTools), and tools of those
/// servers that must never run there (--disallowedTools: a server's approval tools; none → today's argv).
public struct MCPBundle: Sendable, Equatable {
  public var servers: JSObject
  public var allowedTools: [String]
  public var deniedTools: [String]
  public init(servers: JSObject = JSObject(), allowedTools: [String] = [], deniedTools: [String] = []) {
    self.servers = servers
    self.allowedTools = allowedTools
    self.deniedTools = deniedTools
  }
  public static let empty = MCPBundle()
}

/// What the pack declares (the old pack host's `describe` reply; LocalPack.describe), fixed per process.
public struct PackDescription: Sendable, Equatable {
  /// Pack names, in load order.
  public var names: [String]
  /// {{>slot}} wording, in order.
  public var slots: [(key: String, text: String)]
  /// Fixed texts (packText keys: refusalPersonal, refusalOffTopic, reviewRepoLabel, decisionsTitle…).
  public var texts: [(key: String, text: String)]
  /// flags(cfg) with this install's config.
  public var flags: PersonaFlags
  /// flags(null): every flag the pack's slots use, all false.
  public var flagsNone: PersonaFlags
  public var readOnlyPaths: [[String]]
  public var riskyPaths: [RiskyPaths]
  /// Env vars connector runs must not inherit.
  public var stripEnv: [String]
  /// Env vars naming files whose content is a secret.
  public var secretFileEnvs: [String]
  public var actionTypes: [String]
  /// Read-only MCP servers for answering runs.
  public var mcp: MCPBundle
  /// nil: ApprovalControls.default.
  public var controls: ApprovalControls?
  /// The old pack host's `slackme-bot pack <cmd>` commands (LocalPack has none: always empty).
  public var cli: [(command: String, usage: String)]
  /// The pack's own files are wrong (LocalPack: config/wording.json): the bot runs in shadow and says this.
  public var configError: String?

  public init(
    names: [String] = [], slots: [(key: String, text: String)] = [], texts: [(key: String, text: String)] = [],
    flags: PersonaFlags = [:], flagsNone: PersonaFlags = [:], readOnlyPaths: [[String]] = [], riskyPaths: [RiskyPaths] = [],
    stripEnv: [String] = [], secretFileEnvs: [String] = [], actionTypes: [String] = [], mcp: MCPBundle = .empty,
    controls: ApprovalControls? = nil, cli: [(command: String, usage: String)] = [], configError: String? = nil
  ) {
    self.names = names
    self.slots = slots
    self.texts = texts
    self.flags = flags
    self.flagsNone = flagsNone
    self.readOnlyPaths = readOnlyPaths
    self.riskyPaths = riskyPaths
    self.stripEnv = stripEnv
    self.secretFileEnvs = secretFileEnvs
    self.actionTypes = actionTypes
    self.mcp = mcp
    self.controls = controls
    self.cli = cli
    self.configError = configError
  }

  /// No pack (a public checkout).
  public static let none = PackDescription()

  public var slotMap: [String: String] { Dictionary(slots.map { ($0.key, $0.text) }, uniquingKeysWith: { _, b in b }) }
  public var textMap: [String: String] { Dictionary(texts.map { ($0.key, $0.text) }, uniquingKeysWith: { _, b in b }) }
  /// `packText(key, fallback)`.
  public func text(_ key: String, _ fallback: String) -> String { textMap[key] ?? fallback }
  /// The approval controls in force.
  public var approvalControls: ApprovalControls { controls ?? .default }

  public static func == (a: PackDescription, b: PackDescription) -> Bool {
    a.names == b.names && a.slots.elementsEqual(b.slots, by: ==) && a.texts.elementsEqual(b.texts, by: ==) && a.flags == b.flags
      && a.flagsNone == b.flagsNone && a.readOnlyPaths == b.readOnlyPaths && a.riskyPaths == b.riskyPaths
      && a.stripEnv == b.stripEnv && a.secretFileEnvs == b.secretFileEnvs && a.actionTypes == b.actionTypes && a.mcp == b.mcp
      && a.controls == b.controls && a.cli.elementsEqual(b.cli, by: ==) && a.configError == b.configError
  }
}

/// A pack's health.json part (packs.ts PackHealth), asked every tick.
public struct PackHealth: Sendable, Equatable {
  public var cfg: JSObject
  public var title: String?
  public var status: [StatusLine]
  public init(cfg: JSObject = JSObject(), title: String? = nil, status: [StatusLine] = []) {
    self.cfg = cfg
    self.title = title
    self.status = status
  }
}

/// The loaded pack: describe + health + its actions.
public protocol Pack: ActionProvider {
  /// describe, cached.
  var info: PackDescription { get }
  /// The dashboard part. On failure the caller keeps the last good one.
  func health() async throws -> PackHealth
  /// Installed but unusable (the host did not start, crashed or timed out before describe): the reason. The bot then
  /// runs in SHADOW and logs it (owner prompts would change without the pack's slots). nil = usable (NoPack: nil).
  var unavailable: String? { get }
}

extension Pack {
  public var unavailable: String? { nil }
}

/// A pack execute whose outcome is unknown: the server died or timed out mid-execute, or it says itself that the
/// outcome is unknown (plan §6). Never retried: the approval is finished as failed with this message and
/// ApprovalText.interrupted is posted — or `text`, when the pack knows more (e.g. the transaction hash and its link to
/// check). Records still `executing` at boot are reported the same way, never re-run.
public struct PackExecuteInterrupted: JSErrorConvertible, CustomStringConvertible, Equatable {
  /// Why the outcome is unknown ("host exited", "timed out after 300s"…), for the log.
  public var reason: String
  /// Posted in place of ApprovalText.interrupted (nil: that text).
  public var text: String?
  /// The activity line's link (nil: none).
  public var url: String?
  public init(reason: String, text: String? = nil, url: String? = nil) {
    self.reason = reason
    self.text = text
    self.url = url
  }
  public var jsName: String { "Error" }
  public var jsMessage: String { "실행 중에 끊겨서 결과를 몰라요 (\(reason)) 결과를 직접 확인해 주세요" }
  public var description: String { jsMessage }
}

/// No pack: nothing described, no action types (core then refuses every pack action), an empty dashboard part.
public struct NoPack: Pack {
  public init() {}
  public var info: PackDescription { .none }
  public var actionTypes: [String] { [] }
  public func health() async throws -> PackHealth { PackHealth() }
  public func parseAction(_ obj: JSObject) async throws -> ParseActionResult {
    .failed("type: 지원하지 않는 action (\(jsToString(obj["type"])))")
  }
  public func describeAction(_ a: ActionRecord) async throws -> String? { nil }
  public func actionAmount(_ a: ActionRecord) async throws -> String? { nil }
  public func actionKey(_ a: JSONValue) async throws -> String? { nil }
  private func none(_ a: ActionRecord) -> BotError { BotError("이 설치에는 \(a.type) 실행기가 없어요") }
  public func policy(_ a: ActionRecord, spentToday: String) async throws -> [String] { throw none(a) }
  public func notReady(_ a: ActionRecord) async throws -> String? { throw none(a) }
  public func preflight(_ a: ActionRecord) async throws -> String { throw none(a) }
  public func autoExecute(_ a: ActionRecord) async throws -> Bool { throw none(a) }
  public func approvalRequest(_ r: ApprovalRequestInput) async throws -> String { throw none(r.action) }
  public func alreadyDone(id: String, result: String?) async throws -> String { throw BotError("이 설치에는 실행기가 없어요") }
  public func execute(_ a: ActionRecord, id: String, dryRun: Bool, spentToday: String) async throws -> ActionRun { throw none(a) }
}

/// The core's side of packs.ts: which provider handles a type, and the fallbacks TS applies.
public enum PackActions {
  /// parsePackAction: the pack that declares obj.type parses it; otherwise the TS error text.
  public static func parse(_ obj: JSObject, pack: any Pack) async throws -> ParseActionResult {
    let type = jsToString(obj["type"])
    if pack.actionTypes.contains(where: { jsStrictEquals($0, type) }) { return try await pack.parseAction(obj) }
    let known = pack.actionTypes
    return .failed(
      known.isEmpty
        ? "type: 지원하지 않는 action (\(type))"
        : "type: Invalid discriminator value. Expected \(known.map { "'\($0)'" }.joined(separator: " | "))")
  }

  /// packs.ts: does any installed pack handle this action type?
  public static func handles(_ pack: any Pack, _ type: String) -> Bool { pack.actionTypes.contains { jsStrictEquals($0, type) } }

  /// describeAction: the pack's line, else JSON.stringify(a).
  public static func describe(_ a: ActionRecord, pack: any Pack) async throws -> String {
    if handles(pack, a.type), let d = try await pack.describeAction(a) { return d }
    return JSONWriter.stringify(a.json)
  }

  /// actionAmount: the pack's, else nil.
  public static func amount(_ a: ActionRecord, pack: any Pack) async throws -> String? {
    handles(pack, a.type) ? try await pack.actionAmount(a) : nil
  }

  /// actionKey: the pack's for its own types, else stableKey(a).
  public static func key(_ a: JSONValue, pack: any Pack) async throws -> String {
    if let t = a["type"], handles(pack, jsToString(t)), let k = try await pack.actionKey(a) { return k }
    return stableKey(a)
  }
}

/// approvals.ts stableKey: JSON with every object's keys sorted (UTF-16 order), so equal objects give equal keys
/// whatever their key order (JS then re-orders array-index keys first, as JSObject does).
public func stableKey(_ v: JSONValue) -> String {
  func norm(_ x: JSONValue) -> JSONValue {
    switch x {
    case let .array(a): return .array(a.map(norm))
    case let .object(o):
      var out = JSObject()
      for k in o.keys.jsSorted() { out[k] = norm(o[k]!) }
      return .object(out)
    default: return x
    }
  }
  return JSONWriter.stringify(norm(v))
}
