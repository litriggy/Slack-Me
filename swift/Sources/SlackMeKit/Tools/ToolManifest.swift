// Tool packages, format 1 (Swift only). A package is a folder `<id>.slackmetool/` — or a .zip holding exactly one such
// folder — with:
//   slackme-tool.json  {"format":1,"id","name","description","version","command":"bin/<exe>","args":[…],"env":{…},
//                       "settings":[{"key","label","help"?,"placeholder"?,"required"?,"multiple"?}],
//                       "secrets":[{"env","label","kind":"file"|"value","required"?}],
//                       "tools":{"read":[…],"approval":[…],"preflight":{"<approval tool>":"<tool>"}},"guide":"guide.md"?}
//   bin/…              its stdio MCP server
//   guide.md           optional: installed as answer knowledge (workspace/knowledge/tools/<id>.md)
//   icon.png           optional: the app shows it
// This file holds what needs no process: the manifest and its rules (ToolManifest.parse, Korean problem lines
// "<field>: <why>"), the owner's settings and how they fill args and env (render), and where an installed package
// lives (ToolLayout). `slackme-bot tool …` (SlackMePack ToolPackages) inspects, probes, installs, removes and lists
// packages; app-save's `secret` op and LocalPack read an installed package's secrets (their kinds) from here.
import Foundation

/// One value the owner gives (`--set key=value`), used in args and env values as `{{key}}`.
public struct ToolSetting: Sendable, Equatable {
  public var key: String
  public var label: String
  public var help: String?
  public var placeholder: String?
  /// It must have a value (default false).
  public var required: Bool
  /// It takes several values (`--set` repeated): an arg using it is repeated once per value (none: the arg is left
  /// out), an env value gets them joined with ",".
  public var multiple: Bool

  public init(key: String, label: String, help: String? = nil, placeholder: String? = nil, required: Bool = false, multiple: Bool = false) {
    self.key = key
    self.label = label
    self.help = help
    self.placeholder = placeholder
    self.required = required
    self.multiple = multiple
  }

  public var json: JSONValue {
    .object(JSObject([
      ("key", .string(key)), ("label", .string(label)), ("help", help.map(JSONValue.string) ?? .null),
      ("placeholder", placeholder.map(JSONValue.string) ?? .null), ("required", .bool(required)), ("multiple", .bool(multiple)),
    ]))
  }
}

/// One `--set key=value` as given.
public struct ToolSettingInput: Sendable, Equatable {
  public var key: String
  public var value: String
  public init(key: String, value: String) {
    self.key = key
    self.value = value
  }
}

/// A secret the package's server gets from the data root's .env. Only a package without read tools has secrets: its
/// server is started by the bot alone (claude starts the read tools' servers and passes them no secret).
public struct ToolSecret: Sendable, Equatable {
  public enum Kind: String, Sendable { case file, value }
  /// The .env name (and the server's environment variable).
  public var env: String
  public var label: String
  /// file: .env holds the path of a file with the secret in it; value: .env holds the secret itself.
  public var kind: Kind
  /// The server cannot run without it (default false).
  public var required: Bool

  public init(env: String, label: String, kind: Kind, required: Bool = false) {
    self.env = env
    self.label = label
    self.kind = kind
    self.required = required
  }

  public var json: JSONValue {
    .object(JSObject([("env", .string(env)), ("label", .string(label)), ("kind", .string(kind.rawValue)), ("required", .bool(required))]))
  }
}

public struct ToolManifest: Sendable {
  /// The only format this bot reads.
  public static let currentFormat = 1

  /// nil: missing or not 1.
  public var format: Int?
  public var id = ""
  public var name = ""
  public var description = ""
  public var version = ""
  /// "bin/<exe>", relative to the package folder.
  public var command = ""
  /// May hold {{key}} and {{stateDir}}.
  public var args: [String] = []
  /// Non-secret environment, in the file's order; values may hold {{key}} and {{stateDir}}.
  public var env: [(key: String, value: String)] = []
  public var settings: [ToolSetting] = []
  public var secrets: [ToolSecret] = []
  /// Read-only tools (answering runs call them).
  public var read: [String] = []
  /// Tools the bot calls after the approver's ✅.
  public var approval: [String] = []
  /// Approval tool → the read-only tool run with the same arguments for the approval request.
  public var preflight: [(tool: String, check: String)] = []
  /// The guide's path in the package (nil: none).
  public var guide: String?

  public init() {}

  // MARK: rules

  /// The id, which is also the mcpServers id (ConfigLoader.mcpServerId).
  public static let idPattern = ConfigLoader.mcpServerId
  /// A secret's .env name.
  public static let secretEnvPattern = JSRegex(#"^[A-Z][A-Z0-9_]{1,63}$"#)
  static let settingKey = JSRegex(#"^[A-Za-z][A-Za-z0-9_]{0,31}$"#)
  static let versionPattern = JSRegex(#"^[0-9A-Za-z][0-9A-Za-z.+_-]{0,39}$"#)
  /// "bin/" then path segments of [A-Za-z0-9._+-] (never "." or ".."), at most 200 characters.
  static let commandPattern = JSRegex(#"^bin(?:/[A-Za-z0-9._+-]+)+$"#)
  /// A relative .md path of the same segments.
  static let guidePattern = JSRegex(#"^[A-Za-z0-9._+-]+(?:/[A-Za-z0-9._+-]+)*\.md$"#)
  /// `{{name}}` in an arg or an env value.
  public static let placeholder = JSRegex(#"\{\{([^{}]*)\}\}"#, "g")
  /// The placeholder the bot fills itself: <data-root>/state/tools/<id> (created 0700).
  public static let stateDirKey = "stateDir"
  /// C0 controls and DEL (a line break among them).
  static let controls = JSRegex(#"[\u0000-\u001F\u007F]"#)
  /// The same, but line breaks and tabs allowed (a description).
  static let controlsButBreaks = JSRegex(#"[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]"#)

  static let topKeys = ["format", "id", "name", "description", "version", "command", "args", "env", "settings", "secrets", "tools", "guide"]
  static let settingKeys = ["key", "label", "help", "placeholder", "required", "multiple"]
  static let secretKeys = ["env", "label", "kind", "required"]
  static let toolsKeys = ["read", "approval", "preflight"]

  static let maxArgs = 64
  static let maxEnv = 64
  static let maxSettings = 32
  static let maxSecrets = 16
  static let maxTools = 128
  /// One arg, env value or setting value.
  public static let maxValue = 1000

  /// A command path this format takes: "bin/…" inside the package (no "." or ".." segment), 200 characters at most.
  public static func isCommandPath(_ c: String) -> Bool {
    commandPattern.test(c) && jsLength(c) <= 200 && !jsSplit(c, "/").contains { jsStrictEquals($0, ".") || jsStrictEquals($0, "..") }
  }

  /// A guide path: a relative .md path inside the package (the same segments).
  public static func isGuidePath(_ g: String) -> Bool {
    guidePattern.test(g) && jsLength(g) <= 200 && !jsSplit(g, "/").contains { jsStrictEquals($0, ".") || jsStrictEquals($0, "..") }
  }

  /// Names the bot, the app or the system own: never a package's env or secret.
  public static func reservedEnv(_ name: String) -> Bool {
    ["SLACK_", "CLAUDE_", "ANTHROPIC_", "APPROVER_", "SLACKME_"].contains { jsStartsWith(name, $0) }
      || ["PRIVATE_TERMS", "HOME", "PATH"].contains { jsStrictEquals(name, $0) }
  }

  /// The problem lines' fixed words.
  enum Problem {
    static let unknownKey = "알 수 없는 항목이에요"
    static let required = "꼭 필요해요"
    static let string = "문자열이어야 해요"
    static let bool = "true나 false여야 해요"
    static let list = "목록이어야 해요"
    static let object = "객체여야 해요"
    static let reserved = "쓸 수 없는 이름이에요 (SLACK_·CLAUDE_·ANTHROPIC_·APPROVER_·SLACKME_로 시작하는 이름, HOME, PATH, PRIVATE_TERMS)"
    static let oneLine = "한 줄, \(maxValue)자까지예요"
    static let tokenLike = "비밀값처럼 보이는 값이 있어요 · 비밀은 secrets로 받아요"
    static let toolName = "도구 이름이 아니에요 (영문·숫자·_·-, 64자까지)"
  }

  /// The manifest as far as it reads, and every rule it breaks (none: a valid package manifest). Fields that do not
  /// read keep their defaults.
  public static func parse(_ v: JSONValue) -> (manifest: ToolManifest, problems: [String]) {
    var m = ToolManifest()
    var p: [String] = []
    func add(_ at: String, _ why: String) { p.append("\(at): \(why)") }
    guard case let .object(o) = v else { return (m, ["slackme-tool.json: JSON 객체여야 해요"]) }
    for k in o.keys where !topKeys.contains(where: { jsStrictEquals($0, k) }) { add(k, Problem.unknownKey) }

    switch o["format"] {
    case nil: add("format", "\(Problem.required) (\(currentFormat))")
    case let .number(n)? where n == Double(currentFormat): m.format = currentFormat
    default: add("format", "\(currentFormat)이어야 해요 (이 봇이 읽는 형식은 \(currentFormat)뿐이에요)")
    }

    func string(_ key: String) -> String? {
      switch o[key] {
      case nil:
        add(key, Problem.required)
        return nil
      case let .string(s)?: return s
      default:
        add(key, Problem.string)
        return nil
      }
    }
    if let id = string("id") {
      m.id = id
      if !idPattern.test(id) {
        add("id", "소문자·숫자·-로 32자까지예요 (소문자나 숫자로 시작, 예: fake-notes)")
      } else if jsStrictEquals(id, "rex") {
        add("id", "rex는 내장 Rex 서버의 id라 쓸 수 없어요")
      }
    }
    if let name = string("name") {
      m.name = name
      if jsTrim(name).isEmpty || jsLength(name) > 60 || controls.test(name) { add("name", "비어 있지 않은 한 줄, 60자까지예요") }
    }
    if let d = string("description") {
      m.description = d
      if jsTrim(d).isEmpty || jsLength(d) > 500 || controlsButBreaks.test(d) { add("description", "비어 있지 않게, 500자까지예요") }
    }
    if let ver = string("version") {
      m.version = ver
      if !versionPattern.test(ver) { add("version", "1.2.0 같은 버전이어야 해요 (영문·숫자·. + _ -, 40자까지)") }
    }
    if let c = string("command") {
      m.command = c
      if !isCommandPath(c) { add("command", "패키지의 bin/ 아래 실행 파일 경로여야 해요 (예: bin/fake-mcp)") }
    }

    // settings first: args and env name them.
    var settingAt: [String: ToolSetting] = [:]
    switch o["settings"] {
    case nil: break
    case let .array(list)?:
      if list.count > maxSettings { add("settings", "\(maxSettings)개까지예요") }
      for (i, item) in list.prefix(maxSettings).enumerated() {
        let at = "settings[\(i)]"
        guard case let .object(s) = item else {
          add(at, Problem.object)
          continue
        }
        for k in s.keys where !settingKeys.contains(where: { jsStrictEquals($0, k) }) { add("\(at).\(k)", Problem.unknownKey) }
        var setting = ToolSetting(key: "", label: "")
        switch s["key"] {
        case let .string(k)?:
          setting.key = k
          if !settingKey.test(k) {
            add("\(at).key", "영문자로 시작하는 영문·숫자·_ 32자까지예요")
          } else if jsStrictEquals(k, stateDirKey) {
            add("\(at).key", "stateDir는 봇이 채우는 이름이라 쓸 수 없어요")
          } else if settingAt[k] != nil {
            add("\(at).key", "\(k)가 두 번 있어요")
          }
        case nil: add("\(at).key", Problem.required)
        default: add("\(at).key", Problem.string)
        }
        switch s["label"] {
        case let .string(l)?:
          setting.label = l
          if jsTrim(l).isEmpty || jsLength(l) > 60 || controls.test(l) { add("\(at).label", "비어 있지 않은 한 줄, 60자까지예요") }
        case nil: add("\(at).label", Problem.required)
        default: add("\(at).label", Problem.string)
        }
        switch s["help"] {
        case nil: break
        case let .string(h)?:
          setting.help = h
          if jsLength(h) > 300 || controlsButBreaks.test(h) { add("\(at).help", "300자까지예요") }
        default: add("\(at).help", Problem.string)
        }
        switch s["placeholder"] {
        case nil: break
        case let .string(h)?:
          setting.placeholder = h
          if jsLength(h) > 100 || controls.test(h) { add("\(at).placeholder", "한 줄, 100자까지예요") }
        default: add("\(at).placeholder", Problem.string)
        }
        switch s["required"] {
        case nil: break
        case let .bool(b)?: setting.required = b
        default: add("\(at).required", Problem.bool)
        }
        switch s["multiple"] {
        case nil: break
        case let .bool(b)?: setting.multiple = b
        default: add("\(at).multiple", Problem.bool)
        }
        m.settings.append(setting)
        if settingKey.test(setting.key) && !jsStrictEquals(setting.key, stateDirKey) && settingAt[setting.key] == nil { settingAt[setting.key] = setting }
      }
    default: add("settings", Problem.list)
    }

    /// The placeholders of one value: every name must be a setting or stateDir; `perArg`: at most one multiple setting.
    func placeholders(_ s: String, at: String, perArg: Bool) {
      var multiple: [String] = []
      for match in placeholder.allMatches(in: s) {
        let name = match[1] ?? ""
        if jsStrictEquals(name, stateDirKey) { continue }
        guard let setting = settingAt[name] else {
          add(at, "{{\(jsSlice(name, 0, 40))}}는 settings에 없는 이름이에요")
          continue
        }
        if setting.multiple && !multiple.contains(where: { jsStrictEquals($0, name) }) { multiple.append(name) }
      }
      if perArg && multiple.count > 1 {
        add(at, "여러 값 설정(multiple)은 한 인자에 하나만 쓸 수 있어요 (\(multiple.map { "{{\($0)}}" }.joined(separator: ", ")))")
      }
    }
    /// A literal arg or env value: one line, not too long, no token.
    func literal(_ s: String, at: String) -> Bool {
      if controls.test(s) || jsLength(s) > maxValue {
        add(at, Problem.oneLine)
        return false
      }
      if Egress.problem(s, secrets: [], privateTerms: []) != nil {
        add(at, Problem.tokenLike)
        return false
      }
      return true
    }

    switch o["args"] {
    case nil: break
    case let .array(list)?:
      if list.count > maxArgs { add("args", "\(maxArgs)개까지예요") }
      for (i, a) in list.prefix(maxArgs).enumerated() {
        guard case let .string(s) = a else {
          add("args[\(i)]", Problem.string)
          continue
        }
        m.args.append(s)
        if literal(s, at: "args[\(i)]") { placeholders(s, at: "args[\(i)]", perArg: true) }
      }
    default: add("args", "문자열 목록이어야 해요")
    }

    switch o["env"] {
    case nil: break
    case let .object(e)?:
      if e.count > maxEnv { add("env", "\(maxEnv)개까지예요") }
      for (k, v) in e.prefix(maxEnv) {
        let at = "env.\(jsSlice(k, 0, 64))"
        if !ConfigLoader.envName.test(k) {
          add(at, "환경변수 이름이 아니에요 (영문·숫자·_)")
        } else if reservedEnv(k) {
          add(at, Problem.reserved)
        }
        guard case let .string(s) = v else {
          add(at, Problem.string)
          continue
        }
        m.env.append((key: k, value: s))
        if literal(s, at: at) { placeholders(s, at: at, perArg: false) }
      }
    default: add("env", Problem.object)
    }

    switch o["secrets"] {
    case nil: break
    case let .array(list)?:
      if list.count > maxSecrets { add("secrets", "\(maxSecrets)개까지예요") }
      for (i, item) in list.prefix(maxSecrets).enumerated() {
        let at = "secrets[\(i)]"
        guard case let .object(s) = item else {
          add(at, Problem.object)
          continue
        }
        for k in s.keys where !secretKeys.contains(where: { jsStrictEquals($0, k) }) { add("\(at).\(k)", Problem.unknownKey) }
        var secret = ToolSecret(env: "", label: "", kind: .value)
        switch s["env"] {
        case let .string(e)?:
          secret.env = e
          if !secretEnvPattern.test(e) {
            add("\(at).env", "대문자로 시작하는 대문자·숫자·_ 이름이어야 해요 (2–64자)")
          } else if reservedEnv(e) {
            add("\(at).env", Problem.reserved)
          } else if m.secrets.contains(where: { jsStrictEquals($0.env, e) }) {
            add("\(at).env", "\(e)가 두 번 있어요")
          } else if m.env.contains(where: { jsStrictEquals($0.key, e) }) {
            add("\(at).env", "\(e)는 env에도 있어요 · 비밀이면 secrets에만 둬요")
          }
        case nil: add("\(at).env", Problem.required)
        default: add("\(at).env", Problem.string)
        }
        switch s["label"] {
        case let .string(l)?:
          secret.label = l
          if jsTrim(l).isEmpty || jsLength(l) > 60 || controls.test(l) { add("\(at).label", "비어 있지 않은 한 줄, 60자까지예요") }
        case nil: add("\(at).label", Problem.required)
        default: add("\(at).label", Problem.string)
        }
        switch s["kind"] {
        case let .string(k)? where ToolSecret.Kind(rawValue: k) != nil: secret.kind = ToolSecret.Kind(rawValue: k)!
        case nil: add("\(at).kind", "\(Problem.required) (file 또는 value)")
        default: add("\(at).kind", "file이나 value여야 해요")
        }
        switch s["required"] {
        case nil: break
        case let .bool(b)?: secret.required = b
        default: add("\(at).required", Problem.bool)
        }
        m.secrets.append(secret)
      }
    default: add("secrets", Problem.list)
    }

    switch o["tools"] {
    case nil: add("tools", Problem.required)
    case let .object(t)?:
      for k in t.keys where !toolsKeys.contains(where: { jsStrictEquals($0, k) }) { add("tools.\(k)", Problem.unknownKey) }
      func names(_ key: String) -> [String] {
        switch t[key] {
        case nil: return []
        case let .array(list)?:
          var out: [String] = []
          if list.count > maxTools { add("tools.\(key)", "\(maxTools)개까지예요") }
          for (i, x) in list.prefix(maxTools).enumerated() {
            guard case let .string(n) = x, ConfigLoader.mcpToolName.test(n) else {
              add("tools.\(key)[\(i)]", Problem.toolName)
              continue
            }
            if out.contains(where: { jsStrictEquals($0, n) }) {
              add("tools.\(key)[\(i)]", "\(n)가 두 번 있어요")
              continue
            }
            out.append(n)
          }
          return out
        default:
          add("tools.\(key)", Problem.list)
          return []
        }
      }
      m.read = names("read")
      m.approval = names("approval")
      for (i, n) in m.approval.enumerated() where m.read.contains(where: { jsStrictEquals($0, n) }) {
        add("tools.approval[\(i)]", "\(n)는 read에도 있어요 · 읽기와 승인 후 실행 중 하나만요")
      }
      if m.read.isEmpty && m.approval.isEmpty { add("tools", "도구가 하나는 있어야 해요 (read 또는 approval)") }
      switch t["preflight"] {
      case nil: break
      case let .object(pf)?:
        for (k, v) in pf {
          let at = "tools.preflight.\(jsSlice(k, 0, 64))"
          guard case let .string(check) = v, ConfigLoader.mcpToolName.test(check) else {
            add(at, Problem.toolName)
            continue
          }
          if !m.approval.contains(where: { jsStrictEquals($0, k) }) {
            add(at, "approval에 없는 도구예요")
          } else if m.approval.contains(where: { jsStrictEquals($0, check) }) {
            add(at, "\(check)는 승인 후 실행 도구라 사전 확인에 쓸 수 없어요")
          }
          m.preflight.append((tool: k, check: check))
        }
      default: add("tools.preflight", Problem.object)
      }
    default: add("tools", Problem.object)
    }
    if !m.secrets.isEmpty && !m.read.isEmpty {
      add("secrets", "읽기 도구(tools.read)가 있는 패키지는 비밀값을 받을 수 없어요 · claude가 띄우는 서버라 넘어가지 않아요 (비밀이 필요하면 승인 도구만 둬요)")
    }

    switch o["guide"] {
    case nil: break
    case let .string(g)?:
      m.guide = g
      if !isGuidePath(g) { add("guide", "패키지 안 .md 파일의 상대 경로여야 해요 (예: guide.md)") }
    default: add("guide", Problem.string)
    }
    return (m, p)
  }

  // MARK: the owner's values

  /// The owner's values by setting key (trimmed; an empty one counts as not given), checked: a known setting, one value
  /// unless it is multiple, one line, no token, every required setting given.
  public func values(_ sets: [ToolSettingInput], secrets known: [String] = []) -> (values: [String: [String]], problems: [String]) {
    var out: [String: [String]] = [:]
    var p: [String] = []
    for s in sets {
      guard let setting = settings.first(where: { jsStrictEquals($0.key, s.key) }) else {
        p.append("--set \(jsSlice(s.key, 0, 40)): 이 패키지에 없는 설정이에요")
        continue
      }
      let v = jsTrim(s.value)
      if v.isEmpty { continue }
      if Self.controls.test(v) || jsLength(v) > Self.maxValue {
        p.append("\(setting.label) (\(setting.key)): \(Problem.oneLine)")
        continue
      }
      if Egress.problem(v, secrets: known, privateTerms: []) != nil {
        p.append("\(setting.label) (\(setting.key)): 비밀값처럼 보여요 · 설정 값은 설정 파일에 그대로 저장돼요")
        continue
      }
      if !setting.multiple && out[setting.key] != nil {
        p.append("\(setting.label) (\(setting.key)): 값을 하나만 받아요")
        continue
      }
      out[setting.key, default: []].append(v)
    }
    for s in settings where s.required && (out[s.key] ?? []).isEmpty {
      p.append("\(s.label) (\(s.key)): 필요한 설정이에요")
    }
    return (out, p)
  }

  /// The required settings without a value in `values`.
  public func missing(_ values: [String: [String]]) -> [String] {
    settings.filter { $0.required && (values[$0.key] ?? []).isEmpty }.map(\.key)
  }

  /// args and env with every {{key}} filled from `values` and {{stateDir}} with `stateDir`. An arg holding a multiple
  /// setting is repeated once per value; an env value gets a multiple setting's values joined with ",". Anything that
  /// holds a setting without a value is left out, so an optional setting the owner left empty passes nothing: such an
  /// arg, together with a bare flag right before it ("--acct", "{{acct}}" → neither), and such an env var.
  public func render(_ values: [String: [String]], stateDir: String) -> (args: [String], env: [(key: String, value: String)]) {
    func fill(_ s: String, pick: (ToolSetting) -> String) -> String {
      Self.placeholder.replace(s) { m in
        let name = m[1] ?? ""
        if jsStrictEquals(name, Self.stateDirKey) { return stateDir }
        guard let setting = settings.first(where: { jsStrictEquals($0.key, name) }) else { return m.value }
        return pick(setting)
      }
    }
    let first = { (s: ToolSetting) in (values[s.key] ?? []).first ?? "" }
    /// `s` names a setting that has no value.
    let unset = { (s: String) in
      Self.placeholder.allMatches(in: s).contains { m in
        settings.contains { jsStrictEquals($0.key, m[1] ?? "") && (values[$0.key] ?? []).isEmpty }
      }
    }
    let bareFlag = { (s: String) in s.count > 1 && s.hasPrefix("-") && !s.contains("{{") }
    var args: [String] = []
    for (i, a) in self.args.enumerated() {
      if unset(a) {
        // A bare flag is copied as one arg, so it is the last one out.
        if i > 0 && bareFlag(self.args[i - 1]) && args.last == self.args[i - 1] { args.removeLast() }
        continue
      }
      let multi = Self.placeholder.allMatches(in: a).compactMap { m in settings.first { jsStrictEquals($0.key, m[1] ?? "") && $0.multiple } }.first
      guard let multi else {
        args.append(fill(a, pick: first))
        continue
      }
      for v in values[multi.key] ?? [] {
        args.append(fill(a) { jsStrictEquals($0.key, multi.key) ? v : first($0) })
      }
    }
    let env = self.env.filter { !unset($0.value) }.map { e in
      (key: e.key, value: fill(e.value) { $0.multiple ? (values[$0.key] ?? []).joined(separator: ",") : first($0) })
    }
    return (args, env)
  }

  // MARK: JSON

  /// The manifest's fields as `tool inspect` prints them (settings and secrets with their defaults filled in).
  public var fields: [(String, JSONValue)] {
    [
      ("format", format.map { .number(Double($0)) } ?? .null), ("id", .string(id)), ("name", .string(name)), ("description", .string(description)),
      ("version", .string(version)), ("command", .string(command)), ("args", .array(args.map { .string($0) })),
      ("env", .object(JSObject(env.map { ($0.key, .string($0.value)) }))), ("settings", .array(settings.map(\.json))),
      ("secrets", .array(secrets.map(\.json))),
      ("tools", .object(JSObject([
        ("read", .array(read.map { .string($0) })), ("approval", .array(approval.map { .string($0) })),
        ("preflight", .object(JSObject(preflight.map { ($0.tool, .string($0.check)) }))),
      ]))),
    ]
  }
}

/// Where an installed package lives in a data root:
///   <data>/tools/<id>/                         the package's files (its manifest, bin/, guide.md, icon.png) and
///   <data>/tools/<id>/.slackme-install.json    what install was given (settings, tools), for `tool list`
///   <data>/state/tools/<id>/                   its {{stateDir}} (0700; kept across reinstalls and removal)
///   <data>/workspace/knowledge/tools/<id>.md   its guide, as answer knowledge
public enum ToolLayout {
  public static let manifestName = "slackme-tool.json"
  public static let folderSuffix = ".slackmetool"
  public static let recordName = ".slackme-install.json"
  /// The manifest file at most.
  public static let manifestMax = 256 * 1024

  public static func toolsDir(_ paths: Paths) -> String { JSPath.join(paths.dataRoot, "tools") }
  public static func installDir(_ paths: Paths, id: String) -> String { JSPath.join(toolsDir(paths), id) }
  public static func stateDir(_ paths: Paths, id: String) -> String { JSPath.join(paths.stateDir, "tools", id) }
  public static func guideFile(_ paths: Paths, id: String) -> String { JSPath.join(paths.knowledgeDir, "tools", "\(id).md") }
  public static func recordFile(_ paths: Paths, id: String) -> String { JSPath.join(installDir(paths, id: id), recordName) }

  /// The manifest in `dir` as far as it reads (its problems aside); nil when there is none, it is no regular file, too
  /// large, not JSON or not an object.
  public static func readManifest(dir: String) -> ToolManifest? {
    let file = JSPath.join(dir, manifestName)
    var st = Darwin.stat()
    guard lstat(file, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= manifestMax,
      let v = try? JSONParser.parse(try FS.readText(file)), case .object = v
    else { return nil }
    return ToolManifest.parse(v).manifest
  }

  /// The package installed under `id` (nil: none, or its manifest names another id).
  public static func installed(_ paths: Paths, id: String) -> ToolManifest? {
    guard ToolManifest.idPattern.test(id), let m = readManifest(dir: installDir(paths, id: id)), jsStrictEquals(m.id, id) else { return nil }
    return m
  }

  /// The installed package a configured server runs: the server's id has a package installed whose folder holds the
  /// server's command. nil for a server written by hand (its secrets keep LocalPack's own rule).
  public static func package(for server: Config.MCPServer, paths: Paths, home: String) -> ToolManifest? {
    guard let m = installed(paths, id: server.id) else { return nil }
    let dir = installDir(paths, id: server.id)
    return jsStartsWith(expandHome(server.command, home: home), dir + "/") ? m : nil
  }

  /// Server id → its package's secrets, for the configured servers that are installed packages.
  public static func secretKinds(servers: [Config.MCPServer], paths: Paths, home: String) -> [String: [ToolSecret]] {
    var out: [String: [ToolSecret]] = [:]
    for s in servers where !s.secretEnv.isEmpty {
      if let m = package(for: s, paths: paths, home: home) { out[s.id] = m.secrets }
    }
    return out
  }
}
