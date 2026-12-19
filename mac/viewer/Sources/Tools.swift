// 설정 › 도구 (Swift 봇): tool packages — local MCP servers the bot may use, each of their tools either 답변 중에 써요
// (read-only: claude gets it while answering, config mcpServers.<id>.tools) or ✅ 후 실행 (the bot runs it after the
// approver's ✅, .approvalTools), or off. The owner drops a package in (a <id>.slackmetool folder or a .zip of one); the
// bot does the package work, ONE JSON line per command (an older bot: its usage error, exit 2 → "unsupported"):
//
//   slackme-bot tool inspect <path> --data-root D            what it is: manifest, quarantine, signature, installed
//   slackme-bot tool probe <path> --data-root D --set k=v…   the server's real tools (it runs the program)
//   slackme-bot tool install <path> --data-root D --set k=v… [--read a,b] [--approval c] [--trust]
//                                                           copies it in → {"id","server",…}
//   slackme-bot tool remove <id> --data-root D               its files out
//   slackme-bot tool list --data-root D                      the installed packages and what each still lacks
//
// After install the app shows its own confirm (the command, each tool's mode, under 실행), saves `mcpServers.<id>` = the
// install's server verbatim through 설정's save (SettingsModel.saveFields → the save tool), then each key through
// app-save {"kind":"secret"} (a key never goes on a command line), then restarts the bot when idle — once, after both.
// A fresh install the owner does not save is removed again. 빼기: the config entry out first, then the files. 고급: a
// plain stdio server by its command (no package, so no tool list: the owner names the tools).
// Hooks elsewhere are one line each: the section (Settings.swift), its page, SettingsModel.tools, the selftest
// (Stats.swift), --tools-snapshot (App.swift). The views are in ToolsViews.swift.

import AppKit
import SwiftUI

// MARK: - The contract (pure, --selftest)

/// What the owner picks for one tool.
enum ToolChoice: String, CaseIterable, Hashable {
  case read, approval, off
  var label: String {
    switch self {
    case .read: return "답변 중에 씀"
    case .approval: return "✅ 후 실행"
    case .off: return "끔"
    }
  }
}

/// One `settings` entry of a manifest: a value the package's command takes (`{{key}}` in its args or env).
struct ToolSetting: Equatable {
  var key: String
  var label: String
  var help = ""
  var placeholder = ""
  var required = false
  /// Several values, one per line: one `--set key=value` each.
  var multiple = false
}

/// One `secrets` entry: an environment variable only the bot-started server gets, kept in the data root's .env.
struct ToolSecret: Equatable {
  enum Kind: String { case file, value }
  var env: String
  var label: String
  /// file: the variable names a key file (the bot only stats it); value: the secret itself.
  var kind: Kind
  var required: Bool
}

/// `tool inspect`'s package.
struct ToolPackage: Equatable {
  var path: String
  var format: Int
  var id: String
  var name: String
  var description: String
  var version: String
  var command: String
  var args: [String]
  var env: [String: String]
  var settings: [ToolSetting]
  var secrets: [ToolSecret]
  /// The manifest's defaults.
  var read: [String]
  var approval: [String]
  var preflight: [String: String]
  var guide: String?
  var icon: String?
  var quarantined: Bool
  var signed: Bool?
  var installed: Bool
  /// The installed copy's version (`installed` as a string).
  var installedVersion: String? = nil
  /// What install was last given (its record, or `installed` as an object with settings/values), else nil.
  var installedValues: [String: [String]]?
  /// The package has the guide its manifest names (`guide`: true): read from the package (ToolRules.manifestGuide).
  var hasGuideFile = false
}

/// One tool the server lists (`tool probe`).
struct ProbedTool: Equatable, Identifiable {
  var name: String
  var description: String
  /// Its input's parameter names (inputSchema.properties), shown small.
  var params: [String] = []
  var id: String { name }
  /// A name the config takes (mcpServers tools are ^[A-Za-z0-9_-]{1,64}$).
  var valid: Bool { ToolRules.isToolName(name) }
}

/// `tool install`'s answer.
struct ToolInstall {
  var id: String
  /// What goes into mcpServers.<id>, as the bot gave it.
  var server: [String: Any]
  /// The secret variables the app should save (env names).
  var secrets: [String]
}

/// One `tool list` entry.
struct InstalledTool: Equatable, Identifiable {
  var id: String
  var name: String
  var version: String
  var description: String
  var path: String
  var configured: Bool?
  var commandOk: Bool?
  /// What it still lacks (names; "" for one the bot only counted).
  var settingsMissing: [String] = []
  var secretsMissing: [String] = []
}

/// One config mcpServers entry, as the bot reads it.
struct ConfigServer: Equatable {
  var id: String
  var command: String
  var args: [String]
  var env: [String: String]
  var tools: [String]
  var approvalTools: [String]
  var secretEnv: [String]
}

/// A card's status chips.
enum ToolStatus: CaseIterable {
  case ready, needsSettings, needsKey, noCommand
  var label: String {
    switch self {
    case .ready: return "준비됨"
    case .needsSettings: return "설정 필요"
    case .needsKey: return "키 필요"
    case .noCommand: return "실행 파일 없음"
    }
  }
  var level: Level {
    switch self {
    case .ready: return .neutral
    case .needsSettings, .needsKey: return .warn
    case .noCommand: return .bad
    }
  }
}

/// One card on the page: an installed package (managed) or a server only the config has.
struct ToolCard: Equatable, Identifiable {
  var id: String
  var name: String
  var version = ""
  var description = ""
  /// The installed package (편집 inspects it again); nil for a server only the config has.
  var path: String?
  /// The config's command (shown for a server without a package).
  var command: String?
  var read: [String] = []
  var approval: [String] = []
  var statuses: [ToolStatus] = []
  /// The bot keeps this tool's guide for answers (workspace/knowledge/tools/<id>.md).
  var guide = false
  var managed: Bool { path != nil }
}

/// One `--set key=value`.
struct ToolSet: Equatable {
  var key: String
  var value: String
  var arg: String { key + "=" + value }
}

/// A bot command.
enum ToolOp: Equatable {
  case inspect(String)
  case probe(String, [ToolSet], trust: Bool)
  case install(String, [ToolSet], read: [String], approval: [String], trust: Bool)
  case remove(String)
  case list

  /// `tool <sub> <path|id> --data-root D …`, in the contract's order. An empty --read or --approval is left out.
  func argv(dataRoot: String) -> [String] {
    let root = ["--data-root", dataRoot]
    func sets(_ s: [ToolSet]) -> [String] { s.flatMap { ["--set", $0.arg] } }
    switch self {
    case .inspect(let p): return ["tool", "inspect", p] + root
    case .probe(let p, let s, let trust): return ["tool", "probe", p] + root + sets(s) + (trust ? ["--trust"] : [])
    case .install(let p, let s, let read, let approval, let trust):
      return ["tool", "install", p] + root + sets(s) + (read.isEmpty ? [] : ["--read", read.joined(separator: ",")])
        + (approval.isEmpty ? [] : ["--approval", approval.joined(separator: ",")]) + (trust ? ["--trust"] : [])
    case .remove(let id): return ["tool", "remove", id] + root
    case .list: return ["tool", "list"] + root
    }
  }

  /// Past this the run is stopped (probe and install start the package's program; inspect may unpack a zip).
  var timeout: Double {
    switch self {
    case .inspect: return 60
    case .probe: return 120
    case .install: return 180
    case .remove, .list: return 60
    }
  }
}

/// A reply as the page uses it.
enum ToolReply<T> {
  /// With the bot's problems as warnings.
  case ok(T, warnings: [String])
  /// In plain words, at least one line.
  case failed([String])
  /// No such command: an older bot (its usage error, exit 2) or no Swift bot.
  case unsupported
  case cancelled
}

extension AppPaths {
  /// `slackme-bot tool …` (ToolOp.argv), run like `onboard` (the same binary, code root and environment); nil without
  /// the Swift bot.
  static func toolCommand(_ op: ToolOp) -> NodeCommand? {
    guard var c = onboardCommand("status"), let bin = c.argv.first else { return nil }
    c.argv = [bin] + op.argv(dataRoot: dataRoot)
    return c
  }
}

enum ToolRules {
  static let unsupported = "이 봇은 아직 도구 패키지를 못 다뤄요 · 봇을 새 버전으로 바꾸면 쓸 수 있어요"
  static let swiftOnly = "Swift 봇에서 쓸 수 있어요 (config/bot-launch.json engine)"
  static let tooLong = "너무 오래 걸려서 멈췄어요 · 다시 해 보세요"
  static let quarantineQuestion = "인터넷에서 받은 프로그램이에요 · 실행을 허용할까요?"
  static let fixFirst = "이 패키지는 고칠 곳이 있어서 추가할 수 없어요 · 만든 사람에게 고친 패키지를 받아 주세요"
  static let readNeedsNoKeys = "이 도구는 키를 써서 답변 중에는 쓸 수 없어요 · 키가 답변 모델에 닿지 않도록 ✅ 승인 뒤에 봇이 직접 실행해요"
  static let explain = "답변 중에 써요: 답을 쓰는 동안 Claude가 바로 불러요 (읽기만 하는 도구) · ✅ 후 실행: Claude가 제안하면 내가 ✅로 승인한 뒤에만 봇이 실행해요 · 키는 .env에만 두고 ✅ 후 실행하는 도구만 받아요"
  static let confirmTitle = "봇이 하는 일이 바뀌어요"
  static let confirmTail = "저장하면 봇이 쉴 때 다시 시작하며 적용해요. 이전 설정은 state/edits/에 남아요."

  static func isId(_ s: String) -> Bool { s.range(of: #"^[a-z0-9][a-z0-9-]{0,31}$"#, options: .regularExpression) != nil }
  static func isToolName(_ s: String) -> Bool { s.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil }
  static func isEnvName(_ s: String) -> Bool { s.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil }
  /// A settings key as the bot's manifest rule takes it (ToolManifest.settingKey, ^[A-Za-z][A-Za-z0-9_]{0,31}$: a letter,
  /// then letters, digits and _; never stateDir, the placeholder the bot fills itself), so `--set key=value` carries it.
  static func isSettingKey(_ s: String) -> Bool { s != "stateDir" && s.range(of: #"^[A-Za-z][A-Za-z0-9_]{0,31}\z"#, options: .regularExpression) != nil }

  // MARK: reading replies

  private static func text(_ v: Any?) -> String { (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
  private static func strings(_ v: Any?) -> [String] { (v as? [Any])?.compactMap { $0 as? String } ?? [] }
  private static func flag(_ v: Any?) -> Bool? { isJSONBool(v) ? (v as? Bool) : nil }
  private static func uniq(_ a: [String]) -> [String] {
    var seen = Set<String>()
    return a.filter { seen.insert($0).inserted }
  }

  /// A line the bot wrote, for the page: control characters out, at most 3 lines and 300 characters.
  static func clean(_ s: String) -> String {
    let scalars = s.unicodeScalars.map { c -> Character in
      c == "\n" ? "\n" : (c.value < 0x20 || c.value == 0x7F) ? " " : Character(c)
    }
    let lines = String(scalars).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let out = lines.prefix(3).joined(separator: "\n")
    return out.count > 300 ? String(out.prefix(300)) + "…" : out
  }

  /// `problems` (strings, or objects with message / text / error / problem), cleaned, at most 8.
  static func lines(_ v: Any?) -> [String] {
    let items: [Any] = (v as? [Any]) ?? (v.map { [$0] } ?? [])
    let out: [String] = items.compactMap { x in
      if let s = x as? String { return clean(s) }
      guard let o = x as? [String: Any] else { return nil }
      return ["message", "text", "error", "problem"].lazy.compactMap { o[$0] as? String }.first.map(clean)
    }
    return Array(out.filter { !$0.isEmpty }.prefix(8))
  }

  /// OnboardRun's words for a run that exited 2 with nothing on stdout: `tool`'s usage error, so a bot that does not know
  /// this page's command or flags (an older one). Taken from OnboardRun itself, so the two never drift apart.
  static let usageExit = (OnboardRun.reply(stdout: Data(), stderrTail: [], status: 2 << 8, cancelled: false, timedOut: false)["error"] as? String) ?? "\u{0}"

  /// What every reply shares: cancelled, unsupported (no Swift bot, an older bot's unknown command, or its usage error),
  /// a failure in plain words (its problems, else its error), or the object with its problems as warnings.
  static func envelope(_ r: [String: Any]) -> ToolReply<[String: Any]> {
    if r["cancelled"] as? Bool == true { return .cancelled }
    if r["unsupported"] as? Bool == true { return .unsupported }
    let problems = lines(r["problems"])
    guard r["ok"] as? Bool == true else {
      if problems.isEmpty, let e = r["error"] as? String, e.hasPrefix(usageExit) { return .unsupported }
      let why = problems.isEmpty ? lines(r["error"]) : problems
      return .failed(why.isEmpty ? ["봇이 이유를 말하지 않았어요"] : why)
    }
    return .ok(r, warnings: problems)
  }

  private static func map<T, U>(_ r: ToolReply<T>, _ f: (T, [String]) -> ToolReply<U>) -> ToolReply<U> {
    switch r {
    case .ok(let v, let w): return f(v, w)
    case .failed(let w): return .failed(w)
    case .unsupported: return .unsupported
    case .cancelled: return .cancelled
    }
  }

  static func inspect(_ r: [String: Any]) -> ToolReply<ToolPackage> {
    map(envelope(r)) { (o: [String: Any], warnings: [String]) -> ToolReply<ToolPackage> in
      guard let p = o["package"] as? [String: Any] else { return .failed(["봇이 패키지 내용을 주지 않았어요"]) }
      switch package(p) {
      case .success(let pkg): return .ok(pkg, warnings: warnings)
      // The bot's own words first (an id it found wrong says so); the page's only when it gave none.
      case .failure(let e): return .failed(warnings.isEmpty ? [e.why] : warnings)
      }
    }
  }

  struct Refusal: Error, Equatable { let why: String }

  /// The package as the page needs it; refused when a name the config or a command line would carry is not one it takes.
  static func package(_ p: [String: Any]) -> Result<ToolPackage, Refusal> {
    let id = text(p["id"])
    guard isId(id) else { return .failure(Refusal(why: "패키지 ID가 규칙에 맞지 않아요 (영문 소문자·숫자·-, 32자까지): \(clean(id))")) }
    var settings: [ToolSetting] = []
    for case let s as [String: Any] in p["settings"] as? [Any] ?? [] {
      let key = text(s["key"])
      guard isSettingKey(key), !settings.contains(where: { $0.key == key }) else { return .failure(Refusal(why: "설정 항목 이름이 맞지 않아요: \(clean(key))")) }
      let label = text(s["label"])
      settings.append(
        ToolSetting(
          key: key, label: label.isEmpty ? key : clean(label), help: clean(text(s["help"])), placeholder: clean(text(s["placeholder"])),
          required: flag(s["required"]) ?? false, multiple: flag(s["multiple"]) ?? false))
    }
    var secrets: [ToolSecret] = []
    for case let s as [String: Any] in p["secrets"] as? [Any] ?? [] {
      let env = text(s["env"])
      guard isEnvName(env), !secrets.contains(where: { $0.env == env }) else { return .failure(Refusal(why: "키 이름이 맞지 않아요: \(clean(env))")) }
      let label = text(s["label"])
      secrets.append(
        ToolSecret(env: env, label: label.isEmpty ? env : clean(label), kind: text(s["kind"]) == "value" ? .value : .file, required: flag(s["required"]) ?? true))
    }
    let tools = p["tools"] as? [String: Any] ?? [:]
    var env: [String: String] = [:]
    for (k, v) in p["env"] as? [String: Any] ?? [:] { if let s = v as? String { env[k] = s } }
    var preflight: [String: String] = [:]
    for (k, v) in tools["preflight"] as? [String: Any] ?? [:] { if let s = v as? String, isToolName(k), isToolName(s) { preflight[k] = s } }
    var installedValues: [String: [String]]?
    if let inst = p["installed"] as? [String: Any], let vals = (inst["settings"] ?? inst["values"]) as? [String: Any] {
      installedValues = vals.reduce(into: [String: [String]]()) { acc, kv in
        if let s = kv.value as? String { acc[kv.key] = [s] } else if let a = kv.value as? [Any] { acc[kv.key] = a.compactMap { $0 as? String } }
      }
    }
    let name = text(p["name"])
    // guide / icon: the bot says whether the package has them (true), or gives the text / a path.
    let guide = text(p["guide"])
    let icon = flag(p["icon"]).map { $0 ? "icon.png" : "" } ?? text(p["icon"])
    // installed: the installed copy's version (null: none), a flag, or an object with what it was given.
    let installedVersion = (p["installed"] as? String).map(clean).flatMap { $0.isEmpty ? nil : $0 }
    return .success(
      ToolPackage(
        path: text(p["path"]), format: (p["format"] as? NSNumber)?.intValue ?? 1, id: id, name: name.isEmpty ? id : clean(name),
        description: clean(text(p["description"])), version: clean(text(p["version"])), command: text(p["command"]), args: strings(p["args"]), env: env,
        settings: settings, secrets: secrets, read: uniq(strings(tools["read"]).filter(isToolName)), approval: uniq(strings(tools["approval"]).filter(isToolName)),
        preflight: preflight, guide: guide.isEmpty ? nil : guide, icon: icon.isEmpty ? nil : icon, quarantined: flag(p["quarantined"]) ?? false,
        signed: flag(p["signed"]), installed: flag(p["installed"]) ?? (installedVersion != nil || p["installed"] is [String: Any]),
        installedVersion: installedVersion, installedValues: installedValues, hasGuideFile: flag(p["guide"]) == true))
  }

  static func probe(_ r: [String: Any]) -> ToolReply<[ProbedTool]> {
    map(envelope(r)) { (o: [String: Any], warnings: [String]) -> ToolReply<[ProbedTool]> in
      guard let list = o["tools"] as? [Any] else { return .failed(["봇이 도구 목록을 주지 않았어요"]) }
      var out: [ProbedTool] = []
      for case let t as [String: Any] in list {
        let name = text(t["name"])
        guard !name.isEmpty, !out.contains(where: { $0.name == name }) else { continue }
        let props = ((t["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])?.keys.sorted() ?? []
        out.append(ProbedTool(name: clean(name), description: clean(text(t["description"])), params: Array(props.prefix(8))))
      }
      return .ok(out, warnings: warnings)
    }
  }

  static func install(_ r: [String: Any]) -> ToolReply<ToolInstall> {
    map(envelope(r)) { (o: [String: Any], warnings: [String]) -> ToolReply<ToolInstall> in
      let id = text(o["id"])
      guard isId(id) else { return .failed(["봇이 준 도구 ID가 규칙에 맞지 않아요: \(clean(id))"]) }
      guard let server = o["server"] as? [String: Any], !text(server["command"]).isEmpty else { return .failed(["봇이 서버 설정을 주지 않았어요"]) }
      return .ok(ToolInstall(id: id, server: server, secrets: secretNames(o["secrets"])), warnings: warnings)
    }
  }

  /// install's `secrets`: env names, or objects with env / key / name.
  static func secretNames(_ v: Any?) -> [String] {
    uniq(
      (v as? [Any] ?? []).compactMap { x in
        if let s = x as? String { return s }
        guard let o = x as? [String: Any] else { return nil }
        return ["env", "key", "name"].lazy.compactMap { o[$0] as? String }.first
      }.filter(isEnvName))
  }

  static func list(_ r: [String: Any]) -> ToolReply<[InstalledTool]> {
    map(envelope(r)) { (o: [String: Any], warnings: [String]) -> ToolReply<[InstalledTool]> in
      guard let list = o["tools"] as? [Any] else { return .failed(["봇이 도구 목록을 주지 않았어요"]) }
      var out: [InstalledTool] = []
      for case let t as [String: Any] in list {
        let id = text(t["id"])
        guard isId(id), !out.contains(where: { $0.id == id }) else { continue }
        let name = text(t["name"])
        out.append(
          InstalledTool(
            id: id, name: name.isEmpty ? id : clean(name), version: clean(text(t["version"])), description: clean(text(t["description"])),
            path: text(t["path"]), configured: flag(t["configured"]), commandOk: flag(t["commandOk"]), settingsMissing: missing(t["settingsMissing"]),
            secretsMissing: missing(t["secretsMissing"])))
      }
      return .ok(out, warnings: warnings)
    }
  }

  /// settingsMissing / secretsMissing: names (strings, or objects with key / env / label), a count, or a flag.
  static func missing(_ v: Any?) -> [String] {
    if isJSONBool(v) { return (v as? Bool) == true ? [""] : [] }
    if let n = v as? NSNumber { return Array(repeating: "", count: max(0, min(n.intValue, 50))) }
    return (v as? [Any] ?? []).compactMap { x in
      if let s = x as? String { return clean(s) }
      guard let o = x as? [String: Any] else { return nil }
      return ["label", "key", "env", "name"].lazy.compactMap { o[$0] as? String }.first.map(clean) ?? ""
    }
  }

  static func remove(_ r: [String: Any]) -> ToolReply<Bool> { map(envelope(r)) { (_: [String: Any], w: [String]) -> ToolReply<Bool> in .ok(true, warnings: w) } }

  // MARK: the config

  static func server(_ id: String, _ o: [String: Any]) -> ConfigServer {
    var env: [String: String] = [:]
    for (k, v) in o["env"] as? [String: Any] ?? [:] { if let s = v as? String { env[k] = s } }
    return ConfigServer(
      id: id, command: text(o["command"]), args: strings(o["args"]), env: env, tools: strings(o["tools"]), approvalTools: strings(o["approvalTools"]),
      secretEnv: strings(o["secretEnv"]))
  }

  /// The config's mcpServers, by id.
  static func servers(_ config: [String: Any]) -> [ConfigServer] {
    (config["mcpServers"] as? [String: Any] ?? [:]).compactMap { k, v in (v as? [String: Any]).map { server(k, $0) } }.sorted { $0.id < $1.id }
  }

  /// The field the save goes through: mcpServers.<id>, risky (실행).
  static func field(_ id: String, _ name: String) -> Field {
    Field(path: ["mcpServers", id], label: "도구 \(name)", kind: .map, risk: .runsCode)
  }

  /// 빼기's config request: the entry deleted; and what the owner confirmed for it.
  static func deleteOp(id: String, sha: String) -> [String: Any] {
    ["kind": "config", "mode": "patch", "baseSha": sha, "changes": [["path": ["mcpServers", id], "delete": true]]]
  }
  static func deleteConfirmed(_ id: String) -> [String] { ["mcpServers.\(id)"] }

  // MARK: the page

  /// The chips: 실행 파일 없음, 설정 필요 (it lacks a setting, or is installed but not in the config), 키 필요 (an installed
  /// package: what the bot says it lacks — required keys and key files that are not there; a server only the config has:
  /// its first secretEnv unset, LocalPack's rule; either: a key the save tool refused this session, `keyFailed`);
  /// 준비됨 when none.
  static func statuses(listed: InstalledTool?, server: ConfigServer?, commandExists: Bool?, envKeys: Set<String>, keyFailed: Bool = false) -> [ToolStatus] {
    var out: [ToolStatus] = []
    if listed?.commandOk == false || (listed?.commandOk == nil && commandExists == false) { out.append(.noCommand) }
    if let l = listed, server == nil || !l.settingsMissing.isEmpty { out.append(.needsSettings) }
    let lacksKey: Bool
    if let l = listed {
      lacksKey = !l.secretsMissing.isEmpty
    } else {
      lacksKey = server?.secretEnv.first.map { !envKeys.contains($0) } ?? false
    }
    if lacksKey || keyFailed { out.append(.needsKey) }
    return out.isEmpty ? [.ready] : out
  }

  /// One card per installed package (the list's order), then each server only the config has (by id). `keyFailed`: keys
  /// the save tool refused, by tool id; `guides`: installed tools whose guide the bot keeps for answers.
  static func cards(
    list: [InstalledTool], servers: [ConfigServer], envKeys: Set<String>, isExecutable: (String) -> Bool, keyFailed: [String: Set<String>] = [:],
    guides: Set<String> = []
  ) -> [ToolCard] {
    var out: [ToolCard] = []
    for t in list {
      let s = servers.first { $0.id == t.id }
      out.append(
        ToolCard(
          id: t.id, name: t.name, version: t.version, description: t.description, path: t.path.isEmpty ? nil : t.path, command: s?.command,
          read: s?.tools ?? [], approval: s?.approvalTools ?? [],
          statuses: statuses(listed: t, server: s, commandExists: s.map { isExecutable($0.command) }, envKeys: envKeys, keyFailed: keyFailed[t.id] != nil),
          guide: guides.contains(t.id)))
    }
    for s in servers where !list.contains(where: { $0.id == s.id }) {
      out.append(
        ToolCard(
          id: s.id, name: s.id, path: nil, command: s.command, read: s.tools, approval: s.approvalTools,
          statuses: statuses(listed: nil, server: s, commandExists: isExecutable(s.command), envKeys: envKeys, keyFailed: keyFailed[s.id] != nil)))
    }
    return out
  }

  // MARK: 답변 규칙 (AGENTS.md)

  /// The line that points answers at installed tools' guides (the bot keeps each at workspace/knowledge/tools/<id>.md),
  /// word for word.
  static let guideLine = "- `knowledge/tools/` — 설치한 도구의 사용 안내 (도구마다 `knowledge/tools/<도구 id>.md`). 그 도구를 쓰기 전에 읽어요"
  static let guideQuestion = "답변 규칙(AGENTS.md)에 한 줄 넣을까요?"
  static let guideExplain = "Slack 답변 모델이 설치한 도구의 사용 안내(knowledge/tools)를 찾아 읽을 수 있게 이 줄을 넣어요. 다른 줄은 그대로예요.\n\n" + guideLine
  static let guideMissing = "답변 규칙에 안내 줄이 없어요"

  /// AGENTS.md with guideLine where AgentsPointer.inserted puts a line (after the last "- `knowledge/…" line, else at
  /// the end); nil when it, or any line naming `knowledge/tools/`, is already in.
  static func guidePointerAdded(to text: String) -> String? {
    text.contains("`knowledge/tools/`") ? nil : AgentsPointer.inserted(guideLine, into: text)
  }

  /// Where the bot keeps a tool's guide for answers (the data root's workspace/knowledge/tools/<id>.md).
  static func guideFile(dataRoot: String, id: String) -> String { dataRoot + "/workspace/knowledge/tools/\(id).md" }

  /// `~/x` against `home`.
  static func expand(_ p: String, home: String) -> String { p == "~" ? home : p.hasPrefix("~/") ? home + p.dropFirst() : p }

  /// Which keys a dotenv file (DATA_ROOT/.env) sets to something, by dotenv's rules as far as names and emptiness go (the
  /// bot loads it with dotenv): `KEY=…` or `export KEY=…`, spaces around =, a quoted value counts when something is
  /// between its quotes, an unquoted # starts a comment, the last line for a key wins. The app's one .env reader (the
  /// Claude token's status too: claudeTokenSet). Read byte by byte: no value is ever made into a string.
  static func envKeys(_ data: Data) -> Set<String> {
    var state: [String: Bool] = [:]
    let export = Array("export".utf8)
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      let b = raw.bindMemory(to: UInt8.self)
      func blank(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0D }
      func first(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 }
      func rest(_ c: UInt8) -> Bool { first(c) || (c >= 48 && c <= 57) }
      var i = 0
      while i < b.count {
        var end = i
        while end < b.count && b[end] != 0x0A { end += 1 }
        var s = i
        while s < end && blank(b[s]) { s += 1 }
        if end - s > export.count, b[s..<s + export.count].elementsEqual(export), blank(b[s + export.count]) {
          s += export.count
          while s < end && blank(b[s]) { s += 1 }
        }
        if s < end, first(b[s]) {
          var k = s
          while k < end && rest(b[k]) { k += 1 }
          var v = k
          while v < end && blank(b[v]) { v += 1 }
          if v < end, b[v] == UInt8(ascii: "=") {
            let key = String(decoding: UnsafeBufferPointer(rebasing: b[s..<k]), as: UTF8.self)
            v += 1
            while v < end && blank(b[v]) { v += 1 }
            var set = false
            if v < end {
              let q = b[v]
              if q == UInt8(ascii: "\"") || q == UInt8(ascii: "'") || q == UInt8(ascii: "`") {
                var c = v + 1
                while c < end && b[c] != q { c += 1 }
                set = c > v + 1
              } else {
                set = q != UInt8(ascii: "#")
              }
            }
            state[key] = set
          }
        }
        i = end + 1
      }
    }
    return Set(state.filter(\.value).keys)
  }

  /// envKeys of a file; its bytes are wiped after.
  static func envKeys(file: String) -> Set<String> {
    guard var data = FileManager.default.contents(atPath: file) else { return [] }
    defer { data.resetBytes(in: 0..<data.count) }
    return envKeys(data)
  }

  // MARK: the sheet

  /// The settings as `--set`s, in the manifest's order: a value trimmed, a multiple one per non-empty line; empty left out.
  static func sets(_ settings: [ToolSetting], _ values: [String: String]) -> [ToolSet] {
    settings.flatMap { s -> [ToolSet] in
      let raw = values[s.key] ?? ""
      let parts = s.multiple ? raw.split(whereSeparator: \.isNewline).map(String.init) : [raw]
      return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.map { ToolSet(key: s.key, value: $0) }
    }
  }

  /// Why a setting's text cannot be sent (nil: it can).
  static func settingProblem(_ s: ToolSetting, _ raw: String) -> String? {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return s.required ? "필수예요" : nil }
    if !s.multiple && t.contains(where: \.isNewline) { return "한 줄로 넣어 주세요" }
    if t.unicodeScalars.contains(where: { ($0.value < 0x20 && $0 != "\n" && $0 != "\t") || $0.value == 0x7F }) { return "쓸 수 없는 문자가 있어요" }
    if t.count > 2000 { return "너무 길어요" }
    return nil
  }

  /// Why a typed key cannot be saved (nil: it can, or nothing is typed).
  static func secretProblem(_ s: ToolSecret, _ raw: String) -> String? {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return nil }
    if t.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0 == "\"" || $0 == "\\" }) {
      return "한 줄로, 따옴표(\")와 역슬래시(\\) 없이 넣어 주세요"
    }
    if s.kind == .file && !(t.hasPrefix("/") || t.hasPrefix("~/")) { return "파일을 골라 주세요" }
    if t.utf16.count > 4096 { return "너무 길어요 (4096자까지)" }  // counted as the save tool counts (UTF-16)
    return nil
  }

  /// Setting values for 편집: what the bot gave for the installed copy, else read back from the config where a manifest
  /// arg (or env value) is exactly `{{key}}` of a single-valued setting — args only when the counts agree. Anything else
  /// is asked again.
  static func currentValues(_ p: ToolPackage, server: ConfigServer?) -> [String: String] {
    var out: [String: String] = [:]
    let keys = Set(p.settings.map(\.key))
    if let iv = p.installedValues {
      for (k, vs) in iv where keys.contains(k) { out[k] = vs.joined(separator: "\n") }
      return out
    }
    guard let server else { return out }
    let single = Set(p.settings.filter { !$0.multiple }.map(\.key))
    func key(_ t: String) -> String? {
      guard t.hasPrefix("{{"), t.hasSuffix("}}"), t.count > 4 else { return nil }
      let k = String(t.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
      return single.contains(k) ? k : nil
    }
    if p.args.count == server.args.count {
      for (t, v) in zip(p.args, server.args) { if let k = key(t), out[k] == nil { out[k] = v } }
    }
    for (name, t) in p.env.sorted(by: { $0.key < $1.key }) { if let k = key(t), let v = server.env[name], out[k] == nil { out[k] = v } }
    return out
  }

  /// Settings currentValues could not read back from the config (no value from the bot, none found): 편집 asks for them
  /// again — they may have been empty, or set in a way the config does not show; left empty, the new setup goes without.
  static func unrecovered(_ p: ToolPackage, server: ConfigServer?, values: [String: String]) -> Set<String> {
    guard server != nil, p.installedValues == nil else { return [] }
    return Set(p.settings.map(\.key).filter { values[$0] == nil })
  }

  /// What a tool may be (the bot's install takes no other): 답변 중에 씀 only for a tool the manifest declares read-only,
  /// and only without keys (a server with keys gets no read tools); ✅ 후 실행 for a tool it declares at all; a tool it does
  /// not declare, or a name the config cannot take, stays off.
  static func options(_ name: String, _ p: ToolPackage) -> [ToolChoice] {
    guard isToolName(name), p.read.contains(name) || p.approval.contains(name) else { return [.off] }
    return (p.read.contains(name) && p.secrets.isEmpty ? [.read] : []) + [.approval, .off]
  }

  /// Each tool's choice: the owner's pick when it is still listed (`keep`), else what the config has (a tool it does not
  /// list is off: its absence may be the owner's), else the manifest's default — each kept to `options` (read becomes
  /// approval where read is not allowed). A preflight check is never ✅ 후 실행 beside its tool: by default it goes off.
  static func choices(_ tools: [ProbedTool], _ p: ToolPackage, current: ConfigServer?, keep: [String: ToolChoice]) -> [String: ToolChoice] {
    var out: [String: ToolChoice] = [:]
    for t in tools {
      let allowed = options(t.name, p)
      var c: ToolChoice
      if let k = keep[t.name] {
        c = k
      } else if let cur = current {
        c = cur.tools.contains(t.name) ? .read : cur.approvalTools.contains(t.name) ? .approval : .off
      } else {
        c = p.read.contains(t.name) ? .read : p.approval.contains(t.name) ? .approval : .off
      }
      if c == .read && !allowed.contains(.read) { c = .approval }
      out[t.name] = allowed.contains(c) ? c : .off
    }
    for (tool, check) in p.preflight where out[tool] == .approval && out[check] == .approval && keep[check] == nil { out[check] = .off }
    return out
  }

  /// A preflight check picked ✅ 후 실행 beside its own tool (the bot refuses it), in its words; nil: none.
  static func preflightProblem(_ p: ToolPackage, _ choices: [String: ToolChoice]) -> String? {
    p.preflight.sorted { $0.key < $1.key }.first { choices[$0.key] == .approval && choices[$0.value] == .approval }
      .map { "\($0.value): \($0.key)의 사전 확인 도구라 ✅ 후 실행으로 고를 수 없어요" }
  }

  /// The install's server against what the owner picked: the save writes the bot's server verbatim, so it must give
  /// exactly those tools. nil: it does.
  static func mismatch(_ server: [String: Any], read: [String], approval: [String]) -> String? {
    let s = self.server("", server)
    if Set(s.tools) == Set(read) && Set(s.approvalTools) == Set(approval) { return nil }
    return "봇이 만든 설정의 도구가 고른 것과 달라요 · 저장하지 않았어요"
  }

  /// A command line as shown: arguments with spaces or quotes in single quotes.
  static func commandLine(_ command: String, _ args: [String]) -> String {
    func q(_ a: String) -> String {
      if !a.isEmpty && a.range(of: #"^[A-Za-z0-9_./:@%+=,{}~-]+$"#, options: .regularExpression) != nil { return a }
      return "'" + a.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    return ([command] + args).map(q).joined(separator: " ")
  }

  /// The sheet's 실행하는 명령: the manifest's command, its args with the typed single values in place of `{{key}}` (the
  /// rest, {{stateDir}} included, as written), and its env.
  static func preview(_ p: ToolPackage, _ values: [String: String]) -> (line: String, env: [String]) {
    var fill: [String: String] = [:]
    for s in p.settings where !s.multiple {
      let v = (values[s.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !v.isEmpty && !v.contains(where: \.isNewline) { fill[s.key] = v }
    }
    func sub(_ t: String) -> String { fill.reduce(t) { $0.replacingOccurrences(of: "{{\($1.key)}}", with: $1.value) } }
    return (commandLine(p.command, p.args.map(sub)), p.env.keys.sorted().map { "\($0)=\(sub(p.env[$0] ?? ""))" })
  }

  /// The confirm's text (Settings' risky confirm, 실행 group): what will run, each tool's mode, the keys it gets.
  static func confirmText(name: String, server: [String: Any], replacing: Bool) -> String {
    let s = self.server("", server)
    func clip(_ t: String, _ n: Int) -> String { t.count > n ? String(t.prefix(n)) + "…" : t }
    var lines = [Risk.runsCode.rawValue, "  • 도구 \(name)\(replacing ? " (지금 설정을 바꿔요)" : "")", "    실행: " + clip(commandLine(s.command, s.args), 400)]
    for k in s.env.keys.sorted() { lines.append("    환경: " + clip("\(k)=\(s.env[k] ?? "")", 120)) }
    lines.append("    답변 중에 써요: " + (s.tools.isEmpty ? "없음" : s.tools.joined(separator: ", ")))
    lines.append("    ✅ 후 실행: " + (s.approvalTools.isEmpty ? "없음" : s.approvalTools.joined(separator: ", ")))
    if !s.secretEnv.isEmpty { lines.append("    키 (.env): " + s.secretEnv.joined(separator: ", ")) }
    return lines.joined(separator: "\n") + "\n\n" + confirmTail
  }

  /// An error with a value it must not show (a typed key) blanked out.
  static func scrub(_ text: String, _ secret: String) -> String {
    let s = secret.trimmingCharacters(in: .whitespacesAndNewlines)
    return s.count < 4 ? text : text.replacingOccurrences(of: s, with: "•••")
  }

  /// 고급: a plain stdio server by its command. The config's own rules: an id ^[a-z0-9][a-z0-9-]{0,31}$ not taken, a
  /// command that is an absolute path or ~/… (and runs), tool names it takes, each in one list, at least one. Returns the
  /// server (args and lists left out while empty) or why not.
  static func commandServer(
    id rawId: String, command rawCommand: String, args rawArgs: String, read rawRead: String, approval rawApproval: String, taken: Set<String>,
    home: String, isExecutable: (String) -> Bool
  ) -> (server: [String: Any]?, error: String?) {
    let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isId(id) else { return (nil, "ID는 영문 소문자·숫자·-로 넣어 주세요 (32자까지)") }
    guard !taken.contains(id) else { return (nil, "이미 있는 ID예요 · 다른 ID를 넣어 주세요") }
    let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (command.hasPrefix("/") || command.hasPrefix("~/")), command != "/", command != "~/" else { return (nil, "실행 파일은 /나 ~/로 시작하는 전체 경로로 넣어 주세요") }
    guard isExecutable(expand(command, home: home)) else { return (nil, "그 경로에 실행 파일이 없어요") }
    let args = rawArgs.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    func names(_ t: String) -> [String] { uniq(t.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)) }
    let read = names(rawRead), approval = names(rawApproval)
    if let bad = (read + approval).first(where: { !isToolName($0) }) { return (nil, "도구 이름이 맞지 않아요: \(clean(bad))") }
    if let both = read.first(where: approval.contains) { return (nil, "한 도구는 한 곳에만 넣어 주세요: \(both)") }
    if read.isEmpty && approval.isEmpty { return (nil, "쓸 도구 이름을 하나 이상 넣어 주세요") }
    var server: [String: Any] = ["command": command]
    if !args.isEmpty { server["args"] = args }
    if !read.isEmpty { server["tools"] = read }
    if !approval.isEmpty { server["approvalTools"] = approval }
    return (server, nil)
  }

  /// A package's icon file: the manifest's (inside the package; an absolute one only there), else its icon.png.
  static func iconFile(_ icon: String?, package: String, source: String) -> String? {
    let base = package.isEmpty ? source : package
    let name = (icon ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !base.isEmpty, !name.split(separator: "/").contains("..") else { return nil }
    if name.hasPrefix("/") { return name.hasPrefix(base + "/") ? name : nil }
    return base + "/" + (name.isEmpty ? "icon.png" : name)
  }

  /// The guide shown in the sheet: the text the bot gave, or the .md / .txt file it names inside the package; control
  /// characters out, at most 4000 characters. nil: none.
  static func guideText(_ guide: String?, base: String, read: (String) -> String?) -> String? {
    guard let g = guide?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty else { return nil }
    var text = g
    let lower = g.lowercased()
    if !g.contains(where: \.isNewline) && g.count <= 200 && (lower.hasSuffix(".md") || lower.hasSuffix(".txt")) {
      guard !base.isEmpty, !g.split(separator: "/").contains("..") else { return nil }
      let file = g.hasPrefix("/") ? g : base + "/" + g
      guard file.hasPrefix(base + "/"), let t = read(file) else { return nil }
      text = t
    }
    let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F) }))
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if kept.isEmpty { return nil }
    return kept.count > 4000 ? String(kept.prefix(4000)) + "…" : kept
  }

  /// A small text file (a package's guide, manifest or install record): a regular file of at most 256 KB, as UTF-8.
  static func readSmall(_ path: String) -> String? {
    guard let a = try? FileManager.default.attributesOfItem(atPath: path), a[.type] as? FileAttributeType == .typeRegular,
      ((a[.size] as? NSNumber)?.intValue ?? .max) <= 256 << 10, let d = FileManager.default.contents(atPath: path)
    else { return nil }
    return String(decoding: d, as: UTF8.self)
  }

  /// The bot's record of what install was given, in the installed folder.
  static let recordName = ".slackme-install.json"

  /// The record's settings ({"settings":{key:[values]}}; a lone string counts as one value); nil: none readable.
  static func recordValues(_ text: String?) -> [String: [String]]? {
    guard let t = text, let o = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any], let s = o["settings"] as? [String: Any] else { return nil }
    var out: [String: [String]] = [:]
    for (k, v) in s {
      if let a = v as? [Any] { out[k] = a.compactMap { $0 as? String } } else if let x = v as? String { out[k] = [x] }
    }
    return out
  }

  /// The guide file a package's manifest (slackme-tool.json) names, else guide.md.
  static func manifestGuide(_ manifest: String?) -> String {
    guard let t = manifest, let o = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any], let g = o["guide"] as? String,
      !g.trimmingCharacters(in: .whitespaces).isEmpty
    else { return "guide.md" }
    return g
  }

  /// 고급's ID from the command's file name (lower case, letters, digits and -).
  static func suggestId(_ command: String) -> String {
    let base = ((command as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
    var out = ""
    for c in base.unicodeScalars {
      if (c >= "a" && c <= "z") || (c >= "0" && c <= "9") { out.unicodeScalars.append(c) } else if !out.isEmpty && !out.hasSuffix("-") { out += "-" }
    }
    while out.hasSuffix("-") { out.removeLast() }
    return String(out.prefix(32))
  }
}

// MARK: - The sheet's state (pure)

struct ToolFlow: Identifiable {
  enum Mode: Equatable {
    case add
    case edit(String)
    /// 고급: 명령으로 추가.
    case command
  }
  enum Step: Equatable { case command, inspecting, failed, form, installing, saving }
  enum Probe: Equatable {
    case idle, running, done
    case failed([String])
  }

  let id = UUID()
  var mode: Mode
  var step: Step
  /// The path inspected, probed and installed (a dropped package, or an installed one for 편집).
  var source: String
  var package: ToolPackage?
  /// What inspect found wrong with the package: the bot's probe and install refuse it while any is left.
  var problems: [String] = []
  /// Why the last step failed (shown in the footer, or as the body when inspect failed).
  var errors: [String] = []
  var values: [String: String] = [:]
  var probe: Probe = .idle
  /// The settings the tool list was read with (a change makes it stale).
  var probedWith: [ToolSet]?
  var probeWarnings: [String] = []
  var tools: [ProbedTool] = []
  /// The tools came from the config (편집), not from the server.
  var fromConfig = false
  var choices: [String: ToolChoice] = [:]
  /// Typed or picked keys, until they are sent.
  var secretValues: [String: String] = [:]
  /// Keys .env already sets.
  var secretsSaved: Set<String> = []
  /// The owner allowed a quarantined program to run (this sheet only).
  var trust = false
  /// The package's guide, as shown.
  var guide: String?
  /// 편집: settings whose current value could not be read back (asked again).
  var unrecovered: Set<String> = []
  /// What the config has under this id.
  var current: ConfigServer?
  // 고급
  var cmdId = ""
  var cmdPath = ""
  var cmdArgs = ""
  var cmdRead = ""
  var cmdApproval = ""

  init(mode: Mode, source: String) {
    self.mode = mode
    self.source = source
    step = mode == .command ? .command : .inspecting
  }

  /// After inspect: the form, filled from what is there (편집, or a package already installed or configured).
  mutating func load(_ p: ToolPackage, problems found: [String], current: ConfigServer?, saved: Set<String>) {
    package = p
    problems = found
    self.current = current
    errors = []
    trust = false
    values = ToolRules.currentValues(p, server: current)
    unrecovered = ToolRules.unrecovered(p, server: current, values: values)
    secretsSaved = saved.intersection(p.secrets.map(\.env))
    secretValues = [:]
    probeWarnings = []
    if let current {
      var seen = Set<String>()
      tools = (current.tools + current.approvalTools).filter { ToolRules.isToolName($0) && seen.insert($0).inserted }.map { ProbedTool(name: $0, description: "") }
      choices = ToolRules.choices(tools, p, current: current, keep: [:])
      probe = .done
      probedWith = ToolRules.sets(p.settings, values)
      fromConfig = true
    } else {
      tools = []
      choices = [:]
      probe = .idle
      probedWith = nil
      fromConfig = false
    }
    step = .form
  }

  /// It replaces what is there (labels say 저장, and a cancelled save keeps the files).
  var replacing: Bool { package?.installed == true || current != nil }
  var readAllowed: Bool { package?.secrets.isEmpty ?? true }
  var sets: [ToolSet] { package.map { ToolRules.sets($0.settings, values) } ?? [] }
  var stale: Bool { probe == .done && probedWith != sets }

  /// Required or badly typed settings, by label.
  var missingSettings: [String] {
    (package?.settings ?? []).filter { ToolRules.settingProblem($0, values[$0.key] ?? "") != nil }.map(\.label)
  }

  /// The tools switched on, in the list's order.
  var enabled: (read: [String], approval: [String]) {
    let on = tools.filter(\.valid)
    return (on.filter { choices[$0.name] == .read }.map(\.name), on.filter { choices[$0.name] == .approval }.map(\.name))
  }

  /// Required keys neither typed nor in .env, and typed ones that cannot be saved, by label.
  var missingSecrets: [String] {
    (package?.secrets ?? []).filter { s in
      let typed = (secretValues[s.env] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !typed.isEmpty { return ToolRules.secretProblem(s, typed) != nil }
      return s.required && !secretsSaved.contains(s.env)
    }.map(\.label)
  }

  var busy: Bool { step == .inspecting || step == .installing || step == .saving || probe == .running }

  /// Why 도구 목록 확인 cannot run (nil: it can).
  var probeBlock: String? {
    guard let p = package, step == .form else { return "" }
    if !problems.isEmpty { return ToolRules.fixFirst }
    if p.quarantined && !trust { return "먼저 위에서 실행을 허용해 주세요" }
    if !missingSettings.isEmpty { return "필요한 설정을 먼저 넣어 주세요: " + missingSettings.joined(separator: ", ") }
    if probe == .running { return "확인하는 중이에요" }
    return nil
  }

  /// Why 추가 cannot run (nil: it can).
  var block: String? {
    guard let p = package, step == .form else { return "" }
    if !problems.isEmpty { return ToolRules.fixFirst }
    if p.quarantined && !trust { return "인터넷에서 받은 프로그램이에요 · 위에서 실행을 허용해 주세요" }
    if !missingSettings.isEmpty { return "필요한 설정을 넣어 주세요: " + missingSettings.joined(separator: ", ") }
    switch probe {
    case .idle: return "도구 목록을 먼저 확인해 주세요"
    case .running: return "도구 목록을 확인하는 중이에요"
    case .failed: return "도구 목록을 확인하지 못했어요 · 설정을 고치고 다시 확인해 주세요"
    case .done: break
    }
    if stale { return "설정이 바뀌었어요 · 도구 목록을 다시 확인해 주세요" }
    let e = enabled
    if e.read.isEmpty && e.approval.isEmpty { return "쓸 도구를 하나 이상 골라 주세요" }
    if !p.secrets.isEmpty && !e.read.isEmpty { return ToolRules.readNeedsNoKeys }
    if let pf = ToolRules.preflightProblem(p, choices) { return pf }
    if !missingSecrets.isEmpty { return "키를 넣어 주세요: " + missingSecrets.joined(separator: ", ") }
    return nil
  }

  var installOp: ToolOp? {
    guard block == nil, let p = package else { return nil }
    let e = enabled
    return .install(source, sets, read: e.read, approval: e.approval, trust: p.quarantined && trust)
  }

  /// One app-save request per typed key the package declares (and the install named, when it named any).
  func secretRequests(named: [String]) -> [[String: Any]] {
    (package?.secrets ?? []).compactMap { s in
      guard named.isEmpty || named.contains(s.env), ToolRules.isEnvName(s.env) else { return nil }
      let v = (secretValues[s.env] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !v.isEmpty, ToolRules.secretProblem(s, v) == nil else { return nil }
      return ["kind": "secret", "key": s.env, "value": v]
    }
  }
}

// MARK: - The model

/// Every effect the page has, replaced in the selftest and snapshots: nothing there spawns, alerts or saves.
struct ToolEffects {
  /// Runs one bot command; `done` gets its reply (OnboardRun's shape) once, later or at once. The closure returned stops it.
  var run: @MainActor (ToolOp, @escaping @MainActor ([String: Any]) -> Void) -> @MainActor () -> Void
  /// The config as 설정 last read it.
  var config: @MainActor () -> [String: Any]
  /// mcpServers.<id> = server through 설정's save (the owner has just confirmed it here; no restart yet).
  var saveServer: @MainActor (_ id: String, _ name: String, _ server: [String: Any], _ done: @escaping @MainActor ([String: Any]) -> Void) -> Void
  /// mcpServers.<id> out through the save tool (confirmed here).
  var deleteServer: @MainActor (_ id: String, _ done: @escaping @MainActor ([String: Any]) -> Void) -> Void
  /// One app-save request ({"kind":"secret",…}).
  var saveSecret: @MainActor ([String: Any], _ done: @escaping @MainActor ([String: Any]) -> Void) -> Void
  /// A question with a default button and 취소: true for the button.
  var confirm: @MainActor (_ title: String, _ text: String, _ button: String) -> Bool
  /// The bot restarts when idle to read what was saved.
  var applied: @MainActor () -> Void
  var envKeys: @MainActor () -> Set<String>
  var isExecutable: (String) -> Bool
  /// This install runs the Swift bot (mcpServers and `tool` are its own).
  var botReady: @MainActor () -> Bool
  /// A small text file from a package or its install (ToolRules.readSmall).
  var readFile: (String) -> String? = ToolRules.readSmall
  /// AGENTS.md (답변 규칙) as it is on disk; nil: none yet.
  var agents: @MainActor () -> Data? = { nil }
  /// One app-save doc request ({"kind":"doc","file":"agents",…}).
  var saveDoc: @MainActor (_ request: [String: Any], _ done: @escaping @MainActor ([String: Any]) -> Void) -> Void = { _, _ in }
  /// The bot keeps this tool's guide for answers (ToolRules.guideFile).
  var guideInstalled: @MainActor (String) -> Bool = { _ in false }

  /// Nothing runs, nothing is saved, every question is answered 취소 (offscreen pictures).
  static let inert = ToolEffects(
    run: { _, _ in {} }, config: { [:] }, saveServer: { _, _, _, _ in }, deleteServer: { _, _ in }, saveSecret: { _, _ in }, confirm: { _, _, _ in false },
    applied: {}, envKeys: { [] }, isExecutable: { _ in false }, botReady: { true }, readFile: { _ in nil })

  static let live = ToolEffects(
    run: { op, done in
      let cmd = ToolsModel.allowInTests || !(Env.isTestRun() || Env.snapshot) ? AppPaths.toolCommand(op) : nil
      // OnboardRun's own limit only backs up the page's (ToolsModel.start), which says why in its own words.
      let r = OnboardRun.start(.discover, command: cmd, timeout: op.timeout + 30) { done($0) }
      return { r?.cancel() }
    },
    config: { [:] },
    saveServer: { _, _, _, done in done(["ok": false, "error": "설정을 열 수 없어요"]) },
    deleteServer: { _, done in done(["ok": false, "error": "설정을 열 수 없어요"]) },
    saveSecret: { req, done in BotScript.run(req, done) },
    confirm: { title, text, button in
      NSApp.activate(ignoringOtherApps: true)
      let a = NSAlert()
      a.messageText = title
      a.informativeText = text
      a.addButton(withTitle: button)
      a.addButton(withTitle: "취소")
      return a.runModal() == .alertFirstButtonReturn
    },
    applied: {},
    // Which keys are set, never a value; a test run reads none of the install's.
    envKeys: { Env.isTestRun() ? [] : ToolRules.envKeys(file: AppPaths.dataRoot + "/.env") },
    isExecutable: { FileManager.default.isExecutableFile(atPath: ToolRules.expand($0, home: AppPaths.home)) },
    botReady: { AppPaths.engine == .swift },
    agents: { Env.isTestRun() ? nil : FileManager.default.contents(atPath: DocFile.find("rules").path) },
    saveDoc: { req, done in BotScript.run(req, done) },
    guideInstalled: { id in !Env.isTestRun() && FileManager.default.fileExists(atPath: ToolRules.guideFile(dataRoot: AppPaths.dataRoot, id: id)) })
}

/// 설정 › 도구's state (owned by SettingsModel, so a section switch never loses a run): the installed packages, the sheet,
/// what the last action did. Its init runs nothing.
@MainActor
final class ToolsModel: ObservableObject {
  enum ListState: Equatable {
    case idle, loading, ok, unsupported
    case failed(String)
  }

  @Published private(set) var list: [InstalledTool] = []
  @Published private(set) var listState: ListState = .idle
  @Published var flow: ToolFlow?
  @Published var note: (String, Level)?
  /// The card being taken out.
  @Published private(set) var removing: String?
  /// Which secret variables .env sets (names only), read with the list.
  @Published private(set) var keys: Set<String> = []
  /// Keys the save tool refused after their tool was saved, by tool id: its card says 키 필요 until they are saved.
  @Published private(set) var keyFailed: [String: Set<String>] = [:]
  /// Installed tools whose guide the bot keeps for answers (read with the list).
  @Published private(set) var guides: Set<String> = []
  /// 답변 규칙 (AGENTS.md) has no line pointing answers at those guides: their cards offer 넣기.
  @Published private(set) var pointerMissing = false
  /// What the last 넣기 did.
  @Published var pointerNote: (String, Level)?
  var fx = ToolEffects.live
  /// A snapshot step that runs a stub bot.
  static var allowInTests = false
  private weak var bound: SettingsModel?

  /// One kind of run at a time (a newer one stops the older, whose reply is dropped).
  @MainActor private final class Slot {
    var token = 0
    var stop: (@MainActor () -> Void)?
    var timedOut = false
  }
  private let sheetSlot = Slot(), listSlot = Slot(), removeSlot = Slot()

  /// 설정's save path, config and restart (the page calls this; the selftest sets `fx` instead).
  func bind(_ s: SettingsModel) {
    guard bound !== s else { return }
    bound = s
    fx.config = { [weak s] in s?.original ?? [:] }
    fx.saveServer = { [weak s] id, name, server, done in
      guard let s else { return done(["ok": false, "error": "설정을 열 수 없어요"]) }
      s.saveFields([(ToolRules.field(id, name), server)], confirmedByCaller: true, restart: false, done)
    }
    fx.deleteServer = { [weak s] id, done in
      guard let s else { return done(["ok": false, "error": "설정을 열 수 없어요"]) }
      guard var block = s.original["mcpServers"] as? [String: Any], block[id] != nil else { return done(["ok": true, "changed": [String]()]) }
      var after = s.original
      block[id] = nil
      after["mcpServers"] = block
      sendConfig(ToolRules.deleteOp(id: id, sha: s.sha), confirmed: ToolRules.deleteConfirmed(id), old: s.original, new: after) { [weak s] reply in
        if reply["ok"] as? Bool == true || reply["conflict"] as? Bool == true { s?.reload() }
        done(reply)
      }
    }
    fx.applied = { [weak s] in s?.onSaved?() }
  }

  /// Packages can be added: the Swift bot, and one that has `tool`.
  var available: Bool { fx.botReady() && listState != .unsupported }

  func cards() -> [ToolCard] {
    ToolRules.cards(list: list, servers: ToolRules.servers(fx.config()), envKeys: keys, isExecutable: fx.isExecutable, keyFailed: keyFailed, guides: guides)
  }

  /// One run in `slot`: an older one there is stopped (its reply dropped); past the op's time it is stopped and says so.
  private func start(_ op: ToolOp, in slot: Slot, _ done: @escaping @MainActor ([String: Any]) -> Void) {
    slot.stop?()
    slot.token += 1
    slot.timedOut = false
    let mine = slot.token
    var delivered = false
    let stop = fx.run(op) { reply in
      delivered = true
      guard slot.token == mine else { return }
      slot.stop = nil
      done(slot.timedOut ? ["ok": false, "error": ToolRules.tooLong] : reply)
    }
    guard !delivered else { return }
    slot.stop = stop
    DispatchQueue.main.asyncAfter(deadline: .now() + op.timeout) {
      MainActor.assumeIsolated {
        guard slot.token == mine, let s = slot.stop else { return }
        slot.timedOut = true
        s()
      }
    }
  }

  private func stop(_ slot: Slot) {
    slot.token += 1
    let s = slot.stop
    slot.stop = nil
    s?()
  }

  // MARK: the list

  /// `tool list` (a test run reads SLACKME_TEST_TOOLS_LIST, a reply as a file, instead).
  func refresh() {
    keys = fx.envKeys()
    pointerMissing = ToolRules.guidePointerAdded(to: String(decoding: fx.agents() ?? Data(), as: UTF8.self)) != nil
    if let f = Env.test("TOOLS_LIST") {
      let r = FileManager.default.contents(atPath: f).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
      return listed(r ?? ["ok": false, "error": "SLACKME_TEST_TOOLS_LIST를 읽지 못했어요"])
    }
    guard fx.botReady() else { return listState = .unsupported }
    if listState != .ok { listState = .loading }
    start(.list, in: listSlot) { [weak self] reply in self?.listed(reply) }
  }

  func listed(_ reply: [String: Any]) {
    switch ToolRules.list(reply) {
    case .ok(let l, _):
      list = l
      guides = Set(l.map(\.id).filter { fx.guideInstalled($0) })
      listState = .ok
    case .unsupported: listState = .unsupported
    case .failed(let why): listState = .failed(why.joined(separator: " · "))
    case .cancelled: break
    }
  }

  // MARK: opening the sheet

  /// A dropped or picked package: a folder, or a .zip.
  func dropped(_ url: URL) {
    var dir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir), dir.boolValue || url.pathExtension.lowercased() == "zip" else {
      return note = ("도구 패키지가 아니에요 · .slackmetool 폴더나 그 .zip을 넣어 주세요", .warn)
    }
    open(url.path)
  }

  func open(_ path: String) {
    guard flow == nil, available else { return }
    note = nil
    flow = ToolFlow(mode: .add, source: path)
    inspect()
  }

  /// 편집: the installed copy, inspected again, the form filled from the config.
  func edit(_ card: ToolCard) {
    guard flow == nil, let path = card.path else { return }
    note = nil
    flow = ToolFlow(mode: .edit(card.id), source: path)
    inspect()
  }

  /// 고급: 명령으로 추가.
  func openCommand() {
    guard flow == nil else { return }
    note = nil
    flow = ToolFlow(mode: .command, source: "")
  }

  /// 취소 or the sheet closed: a run in flight stops; nothing while the install or its saves are on their way.
  func close() {
    guard let f = flow, f.step != .installing, f.step != .saving else { return }
    stop(sheetSlot)
    flow = nil
  }

  private func inspect() {
    guard let src = flow?.source else { return }
    flow?.step = .inspecting
    start(.inspect(src), in: sheetSlot) { [weak self] reply in self?.inspected(reply) }
  }

  private func inspected(_ reply: [String: Any]) {
    guard var f = flow else { return }
    switch ToolRules.inspect(reply) {
    case .cancelled: return
    case .unsupported:
      f.step = .failed
      f.errors = [ToolRules.unsupported]
    case .failed(let why):
      f.step = .failed
      f.errors = why
    case .ok(let p, let warnings):
      if case .edit(let id) = f.mode, p.id != id {
        f.step = .failed
        f.errors = ["다른 도구의 패키지예요 (\(p.id))"]
      } else {
        var p = p
        // What install was last given, from its record in the installed folder (편집, or a package installed before).
        if p.installedValues == nil, let dir = list.first(where: { $0.id == p.id })?.path ?? (f.mode == .edit(p.id) ? f.source : nil) {
          p.installedValues = ToolRules.recordValues(fx.readFile(dir + "/" + ToolRules.recordName))
        }
        // A key counts as saved when .env sets it (its name; never a value) and the bot does not say it is missing (a
        // required one unset, or a key file that is not there).
        let missing = Set(list.first { $0.id == p.id }?.secretsMissing ?? [])
        f.load(p, problems: warnings, current: ToolRules.servers(fx.config()).first { $0.id == p.id }, saved: fx.envKeys().subtracting(missing))
        let base = p.path.isEmpty ? f.source : p.path
        f.guide = ToolRules.guideText(
          p.hasGuideFile ? ToolRules.manifestGuide(fx.readFile(base + "/slackme-tool.json")) : p.guide, base: base, read: fx.readFile)
      }
    }
    flow = f
  }

  // MARK: the form

  func set(_ key: String, _ value: String) { flow?.values[key] = value }

  func choose(_ name: String, _ c: ToolChoice) {
    guard let f = flow, let p = f.package, f.tools.contains(where: { $0.name == name }), ToolRules.options(name, p).contains(c) else { return }
    flow?.choices[name] = c
  }

  func setTrust(_ on: Bool) { flow?.trust = on }

  /// A typed key, or a picked key file's path.
  func setSecret(_ env: String, _ value: String) { flow?.secretValues[env] = value }

  /// 도구 목록 확인: the server's tools with the typed settings.
  func probe() {
    guard var f = flow, f.probeBlock == nil else { return }
    let sets = f.sets
    f.probe = .running
    f.errors = []
    flow = f
    let trust = f.package?.quarantined == true && f.trust
    start(.probe(f.source, sets, trust: trust), in: sheetSlot) { [weak self] reply in self?.probed(reply, sets) }
  }

  private func probed(_ reply: [String: Any], _ sets: [ToolSet]) {
    guard var f = flow, let p = f.package else { return }
    switch ToolRules.probe(reply) {
    case .cancelled: f.probe = f.tools.isEmpty ? .idle : .done
    case .unsupported: f.probe = .failed([ToolRules.unsupported])
    case .failed(let why): f.probe = .failed(why)
    case .ok(let tools, let warnings):
      f.choices = ToolRules.choices(tools, p, current: f.current, keep: f.choices)
      f.tools = tools
      f.fromConfig = false
      f.probe = .done
      f.probedWith = sets
      f.probeWarnings = warnings
    }
    flow = f
  }

  // MARK: 추가

  func install() {
    guard var f = flow, let op = f.installOp else { return }
    f.step = .installing
    f.errors = []
    flow = f
    start(op, in: sheetSlot) { [weak self] reply in self?.installed(reply) }
  }

  private func back(_ why: [String]) {
    flow?.step = .form
    flow?.errors = why
  }

  /// A package installed here and never saved goes again (nothing half-added stays).
  private func rollback(_ id: String) {
    _ = fx.run(.remove(id)) { _ in }
  }

  private func installed(_ reply: [String: Any]) {
    guard let f = flow, let p = f.package else { return }
    let fresh = !f.replacing
    let picked = f.enabled
    switch ToolRules.install(reply) {
    case .cancelled: return back([])
    case .unsupported: return back([ToolRules.unsupported])
    case .failed(let why): return back(why)
    case .ok(let inst, _):
      guard inst.id == p.id else {
        if fresh { rollback(inst.id) }
        return back(["봇이 다른 ID로 설치했어요 (\(inst.id))"])
      }
      if let bad = ToolRules.mismatch(inst.server, read: picked.read, approval: picked.approval) {
        if fresh { rollback(p.id) }
        return back([bad])
      }
      let before = (fx.config()["mcpServers"] as? [String: Any])?[p.id]
      let same = canonical(inst.server) == canonical(before)
      if !same && !fx.confirm(ToolRules.confirmTitle, ToolRules.confirmText(name: p.name, server: inst.server, replacing: before != nil), "저장") {
        if fresh { rollback(p.id) }
        return back(["저장 안 함 · \(fresh ? "추가하지 않았어요" : "바꾸지 않았어요")"])
      }
      let secrets = f.secretRequests(named: inst.secrets)
      // 추가 of a package with a guide: 답변 규칙 is offered the line that points answers at it, once, after the saves.
      let offer = f.mode == .add && p.hasGuideFile
      flow?.step = .saving
      flow?.secretValues = [:]  // the typed keys live on only in `secrets`, until each is sent
      guard !same else { return saveSecrets(secrets, configChanged: false, id: p.id, name: p.name, replacing: f.replacing, offerGuide: offer) }
      fx.saveServer(p.id, p.name, inst.server) { [weak self] reply in
        guard let self else { return }
        if reply["ok"] as? Bool == true {
          return self.saveSecrets(secrets, configChanged: true, id: p.id, name: p.name, replacing: f.replacing, offerGuide: offer)
        }
        if fresh { self.rollback(p.id) }
        if reply["conflict"] as? Bool == true {
          self.back(["설정 파일이 바뀌어 새로 불러왔어요 · 다시 \(fresh ? "추가" : "저장")해 주세요"])
        } else if reply["cancelled"] as? Bool == true {
          self.back(["저장 안 함"])
        } else {
          self.back([ToolRules.clean((reply["error"] as? String) ?? "저장하지 못했어요")])
        }
        self.flow?.secretValues = f.secretValues  // not sent: still in the form
      }
    }
  }

  /// The keys, one request each (after the config: the save tool takes a tool's key only once a saved mcpServers entry
  /// names it), then one restart for everything saved; the sheet closes and the card shows. A key refused stays 키 필요
  /// on the card, and the note says which and why.
  private func saveSecrets(_ requests: [[String: Any]], configChanged: Bool, id: String, name: String, replacing: Bool, offerGuide: Bool) {
    var failures: [String] = []
    var refused: Set<String> = []
    var stored: Set<String> = []
    func next(_ i: Int) {
      guard i < requests.count else { return finished() }
      let req = requests[i]
      let key = req["key"] as? String ?? ""
      fx.saveSecret(req) { reply in
        if reply["ok"] as? Bool == true {
          stored.insert(key)
        } else {
          refused.insert(key)
          failures.append("\(key): " + ToolRules.scrub(ToolRules.clean((reply["error"] as? String) ?? "저장하지 못했어요"), req["value"] as? String ?? ""))
        }
        next(i + 1)
      }
    }
    func finished() {
      let left = (keyFailed[id] ?? []).subtracting(stored).union(refused)
      keyFailed[id] = left.isEmpty ? nil : left
      if configChanged || !stored.isEmpty { fx.applied() }
      flow = nil
      if !failures.isEmpty {
        let done = configChanged ? (replacing ? "설정은 저장했지만 " : "도구는 추가했지만 ") : ""
        note = ("‘\(name)’ \(done)키를 저장하지 못했어요 · 편집에서 다시 넣어 주세요 · " + failures.joined(separator: " · "), .warn)
      } else if configChanged || !stored.isEmpty {
        note = ("‘\(name)’ \(replacing ? "설정을 저장했어요" : "도구를 추가했어요") · 봇이 쉴 때 다시 시작하며 적용해요", .ok)
      } else {
        note = ("‘\(name)’ 바뀐 게 없어요", .neutral)
      }
      refresh()
      if offerGuide && pointerMissing { addPointer() }
    }
    next(0)
  }

  // MARK: 답변 규칙

  /// 넣기 (and the offer after 추가): AGENTS.md gets ToolRules.guideLine, shown first, then saved through the save tool
  /// (doc "agents": the bytes' sha as its base, the egress gate, a backup). 취소 leaves the cards' note; the tool stays
  /// whatever the save says.
  func addPointer() {
    let data = fx.agents() ?? Data()
    guard let next = ToolRules.guidePointerAdded(to: String(decoding: data, as: UTF8.self)) else {
      pointerMissing = false
      return
    }
    pointerMissing = true
    guard fx.confirm(ToolRules.guideQuestion, ToolRules.guideExplain, "넣기") else { return }
    fx.saveDoc(["kind": "doc", "file": "agents", "baseSha": sha256Hex(data), "text": next]) { [weak self] reply in
      guard let self else { return }
      if reply["ok"] as? Bool == true {
        self.pointerMissing = false
        self.pointerNote = ("답변 규칙에 도구 안내 줄을 넣었어요 · 다음 답변부터 반영", .ok)
      } else {
        self.pointerNote = ("답변 규칙에 안내 줄을 넣지 못했어요 · " + ToolRules.clean((reply["error"] as? String) ?? "저장하지 못했어요"), .warn)
      }
    }
  }

  // MARK: 고급

  /// A field of the 고급 form; the ID follows the command's name until the owner types one.
  func setCommand(_ edit: (inout ToolFlow) -> Void) {
    guard var f = flow, f.mode == .command, f.step == .command else { return }
    let before = f
    edit(&f)
    if f.cmdPath != before.cmdPath, before.cmdId.isEmpty || before.cmdId == ToolRules.suggestId(before.cmdPath) { f.cmdId = ToolRules.suggestId(f.cmdPath) }
    f.errors = []
    flow = f
  }

  func addCommand() {
    guard var f = flow, f.mode == .command, f.step == .command else { return }
    let taken = Set(ToolRules.servers(fx.config()).map(\.id) + list.map(\.id))
    let r = ToolRules.commandServer(
      id: f.cmdId, command: f.cmdPath, args: f.cmdArgs, read: f.cmdRead, approval: f.cmdApproval, taken: taken, home: AppPaths.home, isExecutable: fx.isExecutable)
    guard let server = r.server else {
      f.errors = [r.error ?? "추가할 수 없어요"]
      flow = f
      return
    }
    let id = f.cmdId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard fx.confirm(ToolRules.confirmTitle, ToolRules.confirmText(name: id, server: server, replacing: false), "저장") else {
      f.errors = ["저장 안 함"]
      flow = f
      return
    }
    f.step = .saving
    f.errors = []
    flow = f
    fx.saveServer(id, id, server) { [weak self] reply in
      guard let self else { return }
      if reply["ok"] as? Bool == true {
        self.fx.applied()
        self.flow = nil
        self.note = ("‘\(id)’ 서버를 추가했어요 · 봇이 쉴 때 다시 시작하며 적용해요", .ok)
      } else {
        self.flow?.step = .command
        self.flow?.errors = [reply["cancelled"] as? Bool == true ? "저장 안 함" : ToolRules.clean((reply["error"] as? String) ?? "저장하지 못했어요")]
      }
    }
  }

  // MARK: 빼기

  /// Asks, then the config entry out (the bot stops using it, restarted when idle), then the package's files.
  func remove(_ card: ToolCard) {
    guard removing == nil, flow == nil else { return }
    let text =
      card.managed
      ? "봇이 이 도구를 더는 쓰지 않아요. 설정에서 빼고, 추가한 패키지 파일도 지워요. 저장한 키는 .env에 남아요. 이전 설정은 state/edits/에 남아요."
      : "봇이 이 서버를 더는 쓰지 않아요. 설정에서만 빼고, 실행 파일은 그대로 둬요. 이전 설정은 state/edits/에 남아요."
    guard fx.confirm("‘\(card.name)’ 도구를 뺄까요?", text, "빼기") else { return }
    removing = card.id
    note = nil
    let files: @MainActor () -> Void = { [weak self] in
      guard let self else { return }
      self.keyFailed[card.id] = nil
      guard card.managed else {
        self.removing = nil
        self.note = ("‘\(card.name)’ 서버를 뺐어요 · 봇이 쉴 때 다시 시작하며 적용해요", .ok)
        return
      }
      self.start(.remove(card.id), in: self.removeSlot) { [weak self] reply in
        guard let self else { return }
        self.removing = nil
        switch ToolRules.remove(reply) {
        case .ok: self.note = ("‘\(card.name)’ 도구를 뺐어요", .ok)
        case .failed(let why): self.note = ("설정에서는 뺐지만 파일을 지우지 못했어요 · " + why.joined(separator: " · "), .warn)
        case .unsupported: self.note = ("설정에서는 뺐어요 · " + ToolRules.unsupported, .warn)
        case .cancelled: break
        }
        self.refresh()
      }
    }
    guard ToolRules.servers(fx.config()).contains(where: { $0.id == card.id }) else { return files() }
    fx.deleteServer(card.id) { [weak self] reply in
      guard let self else { return }
      guard reply["ok"] as? Bool == true else {
        self.removing = nil
        self.note = (
          reply["conflict"] as? Bool == true ? "설정 파일이 바뀌어 새로 불러왔어요 · 다시 빼 주세요" : reply["cancelled"] as? Bool == true ? "빼지 않았어요" : ToolRules.clean((reply["error"] as? String) ?? "빼지 못했어요"),
          .bad)
        return
      }
      self.fx.applied()
      files()
    }
  }
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// FAKE replies shared by the selftest and the offscreen pictures (nothing here is anyone's).
enum ToolsFake {
  static let path = "/tmp/FAKE/fake-chain.slackmetool"
  static func json(_ s: String) -> [String: Any] { ((try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]) ?? [:] }
  static var inspect: [String: Any] {
    json(
      #"""
      {"ok":true,"package":{"path":"/tmp/FAKE/fake-chain.slackmetool","format":1,"id":"fake-chain","name":"Fake Chain","description":"가짜 체인 조회 FAKE\nline two","version":"1.2.0",
       "command":"bin/fake-chain","args":["--rpc","{{rpcUrl}}","--state","{{stateDir}}","--label={{label}}"],"env":{"FAKE_NET":"{{net}}","FAKE_MODE":"ro"},
       "settings":[{"key":"rpcUrl","label":"RPC 주소","help":"FAKE 노드","placeholder":"https://rpc.fake.invalid","required":true,"multiple":false},
         {"key":"accounts","label":"계정","required":false,"multiple":true},{"key":"net","label":"네트워크","required":false}],
       "secrets":[{"env":"FAKE_CHAIN_KEY_FILE","label":"키 파일","kind":"file","required":true}],
       "tools":{"read":[],"approval":["get_balance","send_tx"],"preflight":{"send_tx":"chain_info"}},
       "guide":true,"icon":false,"quarantined":true,"signed":false,"installed":null},"problems":[]}
      """#)
  }
  static var probe: [String: Any] {
    json(
      #"""
      {"ok":true,"tools":[{"name":"chain_info","description":"체인 정보 FAKE","inputSchema":{"type":"object","properties":{"chain":{},"block":{}}}},
       {"name":"get_balance","description":"잔액 FAKE"},{"name":"send_tx","description":"전송 FAKE"},{"name":"debug_dump","description":null},{"name":"bad name!","description":"x"},
       {"name":"chain_info"},{"name":""}],
       "problems":[]}
      """#)
  }
  static var list: [String: Any] {
    json(
      #"""
      {"ok":true,"tools":[{"id":"fake-chain","name":"Fake Chain","version":"1.2.0","description":"FAKE","path":"/tmp/FAKE/data/tools/fake-chain","configured":true,"commandOk":true,"settingsMissing":[],"secretsMissing":["FAKE_CHAIN_KEY_FILE"]},
       {"id":"fake-notes","name":"Fake Notes","version":"0.3","path":"/tmp/FAKE/data/tools/fake-notes","configured":false,"commandOk":false,"settingsMissing":2,"secretsMissing":false},
       {"id":"BAD ID","name":"x"}]}
      """#)
  }
  /// What `tool install` gives for the package with get_balance and send_tx after ✅ and its key.
  static let server: [String: Any] = [
    "command": "/tmp/FAKE/data/tools/fake-chain/bin/fake-chain", "args": ["--rpc", "https://rpc.fake.invalid", "--state", "/tmp/FAKE/data/state/tools/fake-chain", "--label={{label}}"],
    "env": ["FAKE_MODE": "ro"], "secretEnv": ["FAKE_CHAIN_KEY_FILE"], "approvalTools": ["get_balance", "send_tx"], "preflight": ["send_tx": "chain_info"],
  ]
}


/// The contract, the sheet's state machine, the exact requests, the chips (`--selftest`). FAKE values only; nothing is
/// spawned, saved or asked: every effect is a recorder.
@MainActor
func toolsSelftest(_ check: (String, Bool) -> Void) {
  func json(_ s: String) -> [String: Any] { ToolsFake.json(s) }
  let pkgPath = ToolsFake.path
  let inspectReply = ToolsFake.inspect

  // Replies.
  guard case .ok(let pkg, let warnings) = ToolRules.inspect(inspectReply) else { return check("inspect: a package parses", false) }
  check("inspect: the package as the page needs it",
    pkg.id == "fake-chain" && pkg.name == "Fake Chain" && pkg.version == "1.2.0" && pkg.settings.map(\.key) == ["rpcUrl", "accounts", "net"]
      && pkg.settings[0].required && pkg.settings[1].multiple && pkg.secrets == [ToolSecret(env: "FAKE_CHAIN_KEY_FILE", label: "키 파일", kind: .file, required: true)]
      && pkg.read.isEmpty && pkg.approval == ["get_balance", "send_tx"] && pkg.preflight == ["send_tx": "chain_info"] && pkg.quarantined
      && pkg.signed == false && !pkg.installed && pkg.installedVersion == nil && pkg.icon == nil && pkg.hasGuideFile && pkg.guide == nil
      && pkg.env == ["FAKE_NET": "{{net}}", "FAKE_MODE": "ro"] && warnings.isEmpty
      && pkg.description == "가짜 체인 조회 FAKE\nline two")
  func failed<T>(_ r: ToolReply<T>) -> [String]? { if case .failed(let w) = r { return w } else { return nil } }
  func unsupported<T>(_ r: ToolReply<T>) -> Bool { if case .unsupported = r { return true } else { return false } }
  check("inspect: ok:false says the bot's problems (else its error), in plain words",
    failed(ToolRules.inspect(json(#"{"ok":false,"problems":["slackme-tool.json이 없어요","bin/fake-chain이 없어요"]}"#)))
      == ["slackme-tool.json이 없어요", "bin/fake-chain이 없어요"]
      && failed(ToolRules.inspect(json(#"{"ok":false,"error":"압축을 풀지 못했어요\u0007"}"#))) == ["압축을 풀지 못했어요"]
      && failed(ToolRules.inspect(json(#"{"ok":false,"problems":[{"message":"형식이 달라요"}]}"#))) == ["형식이 달라요"]
      && failed(ToolRules.inspect(json(#"{"ok":false}"#))) == ["봇이 이유를 말하지 않았어요"])
  check("inspect: no package, or an id / key / env name the config or a command line cannot carry, is refused",
    failed(ToolRules.inspect(json(#"{"ok":true}"#))) != nil
      && failed(ToolRules.inspect(json(#"{"ok":true,"package":{"id":"Fake_Chain"}}"#)))?.first?.contains("ID") == true
      && failed(ToolRules.inspect(json(#"{"ok":true,"package":{"id":"fake","settings":[{"key":"a=b"}]}}"#))) != nil
      && failed(ToolRules.inspect(json(#"{"ok":true,"package":{"id":"fake","secrets":[{"env":"BAD-NAME"}]}}"#))) != nil)
  check("inspect: a setting key as the bot's manifest takes it (a letter, then letters, digits and _, 32 at most; not stateDir)",
    ["rpcUrl", "a", "A_1", String(repeating: "k", count: 32)].allSatisfy(ToolRules.isSettingKey)
      && !["a.b", "a-b", "1a", "_a", "a=b", "", "a b", "키", String(repeating: "k", count: 33), "stateDir", "a\n"].contains(where: ToolRules.isSettingKey)
      && failed(ToolRules.inspect(json(#"{"ok":true,"package":{"id":"fake","settings":[{"key":"rpc.url"}]}}"#))) != nil)
  if case .ok(let p, _) = ToolRules.inspect(json(#"{"ok":true,"package":{"id":"fake","installed":"1.1.0","icon":true,"guide":"짧은 안내 FAKE"}}"#)) {
    check("inspect: installed as the installed copy's version; icon true is its icon.png; a guide given as text",
      p.installed && p.installedVersion == "1.1.0" && p.icon == "icon.png" && !p.hasGuideFile && p.guide == "짧은 안내 FAKE")
  } else {
    check("inspect: installed as the installed copy's version; icon true is its icon.png; a guide given as text", false)
  }
  let installedObj = ToolRules.inspect(json(#"{"ok":true,"package":{"id":"fake","installed":{"settings":{"rpcUrl":"https://rpc.fake.invalid","accounts":["a","b"]}}}}"#))
  if case .ok(let p, _) = installedObj {
    check("inspect: installed as an object counts as installed and carries its values", p.installed && p.installedValues?["accounts"] == ["a", "b"])
  } else {
    check("inspect: installed as an object counts as installed and carries its values", false)
  }
  check("inspect: a package the page cannot take shows the bot's problems first (the page's own reason only without them)",
    failed(ToolRules.inspect(json(#"{"ok":true,"package":{"id":"Fake_Bad"},"problems":["id: 소문자·숫자·-로 32자까지예요 (FAKE)"]}"#)))
      == ["id: 소문자·숫자·-로 32자까지예요 (FAKE)"])
  // An older bot: `tool` is an unknown command (exit 2); a bot whose `tool` lacks a flag this page sends exits 2 with its
  // usage line and nothing on stdout (stderr as `slackme-bot tool probe <package> --bogus` prints it).
  let older = OnboardRun.reply(stdout: Data(), stderrTail: ["slackme-bot: unknown command tool (try help)"], status: 2 << 8, cancelled: false, timedOut: false)
  let usage = OnboardRun.reply(
    stdout: Data(),
    stderrTail: [
      "tool probe: 알 수 없는 인자 --bogus · 사용법: slackme-bot tool inspect <패키지> | probe <패키지> [--set 키=값]… [--trust] | install <패키지> [--set 키=값]… [--read 도구,…] [--approval 도구,…] [--trust] | remove <id> | list --data-root <폴더>"
    ], status: 2 << 8, cancelled: false, timedOut: false)
  let crashed = OnboardRun.reply(stdout: Data(), stderrTail: ["FAKE: boom"], status: 1 << 8, cancelled: false, timedOut: false)
  check("exit 2 with 'unknown command' (an older bot), or no Swift bot: unsupported",
    unsupported(ToolRules.inspect(older)) && unsupported(ToolRules.list(older)) && unsupported(ToolRules.probe(["ok": false, "unsupported": true]))
      && unsupported(ToolRules.install(older)))
  check("exit 2 with nothing on stdout (the bot's usage error: it does not know this page's flags): unsupported too; exit 1 a failure",
    unsupported(ToolRules.probe(usage)) && unsupported(ToolRules.install(usage)) && unsupported(ToolRules.inspect(usage)) && unsupported(ToolRules.remove(usage))
      && ToolRules.usageExit == "봇이 답하지 않았어요 (종료 코드 2)" && failed(ToolRules.probe(crashed))?.first?.contains("종료 코드 1") == true)
  check("cancelled says nothing; a timeout is a failure",
    { if case .cancelled = ToolRules.probe(OnboardRun.reply(stdout: Data(), stderrTail: [], status: 15, cancelled: true, timedOut: false)) { return true } else { return false } }()
      && failed(ToolRules.probe(OnboardRun.reply(stdout: Data(), stderrTail: [], status: 9, cancelled: false, timedOut: true))) != nil)
  let probeReply = ToolsFake.probe
  guard case .ok(let probed, _) = ToolRules.probe(probeReply) else { return check("probe: tools parse", false) }
  check("probe: each tool once with its description and parameters; a name the config cannot take is marked",
    probed.map(\.name) == ["chain_info", "get_balance", "send_tx", "debug_dump", "bad name!"] && probed[0].params == ["block", "chain"]
      && probed[0].description == "체인 정보 FAKE" && probed[3].description.isEmpty && probed.map(\.valid) == [true, true, true, true, false])
  check("probe: no tool list is a failure", failed(ToolRules.probe(json(#"{"ok":true}"#))) != nil)
  check("install: id, server and secret names (strings or objects); a bad id or no server is a failure",
    { if case .ok(let i, _) = ToolRules.install(json(#"{"ok":true,"id":"fake-chain","server":{"command":"/tmp/FAKE/x"},"secrets":["FAKE_A",{"env":"FAKE_B"},"bad-name"]}"#)) {
      return i.id == "fake-chain" && i.secrets == ["FAKE_A", "FAKE_B"] && i.server["command"] as? String == "/tmp/FAKE/x"
    } else { return false } }()
      && failed(ToolRules.install(json(#"{"ok":true,"id":"../x","server":{"command":"/x"}}"#))) != nil
      && failed(ToolRules.install(json(#"{"ok":true,"id":"fake-chain","server":{}}"#))) != nil)
  let listReply = ToolsFake.list
  guard case .ok(let installed, _) = ToolRules.list(listReply) else { return check("list: parses", false) }
  check("list: each valid id once; what it lacks as names, a count or a flag",
    installed.map(\.id) == ["fake-chain", "fake-notes"] && installed[0].secretsMissing == ["FAKE_CHAIN_KEY_FILE"] && installed[1].settingsMissing.count == 2
      && installed[1].secretsMissing.isEmpty && installed[1].commandOk == false && ToolRules.missing(true) == [""] && ToolRules.missing([["key": "rpcUrl"]]) == ["rpcUrl"])
  check("remove: ok, or the bot's words", { if case .ok = ToolRules.remove(["ok": true]) { return true } else { return false } }()
    && failed(ToolRules.remove(json(#"{"ok":false,"error":"없는 도구예요"}"#))) == ["없는 도구예요"])

  // The commands, exactly.
  let D = "/tmp/FAKE/data root"
  let sets = [ToolSet(key: "rpcUrl", value: "https://rpc.fake.invalid"), ToolSet(key: "accounts", value: "acct-fake-1")]
  check("argv: the contract's order, --data-root after the path or id, empty lists left out, --trust only when given",
    ToolOp.inspect(pkgPath).argv(dataRoot: D) == ["tool", "inspect", pkgPath, "--data-root", D]
      && ToolOp.probe(pkgPath, sets, trust: false).argv(dataRoot: D) == ["tool", "probe", pkgPath, "--data-root", D, "--set", "rpcUrl=https://rpc.fake.invalid", "--set", "accounts=acct-fake-1"]
      && ToolOp.probe(pkgPath, [], trust: true).argv(dataRoot: D) == ["tool", "probe", pkgPath, "--data-root", D, "--trust"]
      && ToolOp.install(pkgPath, sets, read: ["a", "b"], approval: ["c"], trust: true).argv(dataRoot: D)
        == ["tool", "install", pkgPath, "--data-root", D, "--set", "rpcUrl=https://rpc.fake.invalid", "--set", "accounts=acct-fake-1", "--read", "a,b", "--approval", "c", "--trust"]
      && ToolOp.install(pkgPath, [], read: [], approval: ["c"], trust: false).argv(dataRoot: D) == ["tool", "install", pkgPath, "--data-root", D, "--approval", "c"]
      && ToolOp.remove("fake-chain").argv(dataRoot: D) == ["tool", "remove", "fake-chain", "--data-root", D]
      && ToolOp.list.argv(dataRoot: D) == ["tool", "list", "--data-root", D])
  check("settings → --set: trimmed, a multiple one per line, empty left out, the manifest's order",
    ToolRules.sets(pkg.settings, ["net": " fakenet ", "rpcUrl": " https://rpc.fake.invalid ", "accounts": "acct-1\n\n  acct-2 \n"])
      == [ToolSet(key: "rpcUrl", value: "https://rpc.fake.invalid"), ToolSet(key: "accounts", value: "acct-1"), ToolSet(key: "accounts", value: "acct-2"), ToolSet(key: "net", value: "fakenet")])
  check("setting checks: required, one line, no control characters",
    ToolRules.settingProblem(pkg.settings[0], " ") == "필수예요" && ToolRules.settingProblem(pkg.settings[0], "a\nb") == "한 줄로 넣어 주세요"
      && ToolRules.settingProblem(pkg.settings[1], "a\nb") == nil && ToolRules.settingProblem(pkg.settings[2], "") == nil
      && ToolRules.settingProblem(pkg.settings[0], "a\u{07}") != nil)
  let shown = ToolRules.preview(pkg, ["rpcUrl": "https://rpc.fake.invalid", "net": "fake net", "accounts": "a\nb"])
  check("the command shown: typed single values in place, {{stateDir}} as written, quoted where needed; env too",
    shown.line == "bin/fake-chain --rpc https://rpc.fake.invalid --state {{stateDir}} --label={{label}}" && shown.env == ["FAKE_MODE=ro", "FAKE_NET=fake net"]
      && ToolRules.commandLine("/x y/z", ["it's", ""]) == #"'/x y/z' 'it'\''s' ''"#)

  // The sheet, end to end, with recorders for every effect.
  var ran: [[String]] = []
  var events: [String] = []
  var savedServers: [(id: String, name: String, server: [String: Any])] = []
  var secretRequests: [[String: Any]] = []
  var deleted: [String] = []
  var asked: [String] = []
  var answer = true
  var applied = 0
  var stopped = 0
  var config: [String: Any] = ["mcpServers": ["fake-manual": ["command": "/tmp/FAKE/bin/fake-manual", "tools": ["look"]]]]
  var envSet: Set<String> = []
  var reply: (ToolOp) -> [String: Any]? = { _ in nil }
  var held: [(ToolOp, @MainActor ([String: Any]) -> Void)] = []
  var hold = false
  var saveReply: [String: Any] = ["ok": true]
  var secretReply: [String: Any] = ["ok": true]
  var readPaths: [String] = []
  /// The config save writes into `config`, as the real one would (only where a scenario needs it).
  var mirrorConfig = false
  // 답변 규칙: AGENTS.md as the fake disk has it (with the line: nothing is offered), the doc requests, their reply.
  var agentsData: Data? = Data("# 답변 규칙 (FAKE)\n\n\(ToolRules.guideLine)\n".utf8)
  var docRequests: [[String: Any]] = []
  var docReply: [String: Any] = ["ok": true]
  var pointerAnswer = true
  let guideIds: Set<String> = ["fake-chain"]
  let m = ToolsModel()
  m.fx = ToolEffects(
    run: { op, done in
      ran.append(op.argv(dataRoot: D))
      if hold { held.append((op, done)) } else { done(reply(op) ?? ["ok": false, "error": "FAKE: no reply"]) }
      return { stopped += 1 }
    },
    config: { config },
    saveServer: { id, name, server, done in
      events.append("config")
      savedServers.append((id, name, server))
      if mirrorConfig && saveReply["ok"] as? Bool == true {
        var block = config["mcpServers"] as? [String: Any] ?? [:]
        block[id] = server
        config["mcpServers"] = block
      }
      done(saveReply)
    },
    deleteServer: { id, done in
      events.append("delete")
      deleted.append(id)
      done(["ok": true])
    },
    saveSecret: { req, done in
      events.append("secret")
      secretRequests.append(req)
      done(secretReply)
    },
    confirm: { title, text, _ in
      asked.append(title + "\n" + text)
      return title == ToolRules.guideQuestion ? pointerAnswer : answer
    },
    applied: {
      events.append("applied")
      applied += 1
    },
    envKeys: { envSet }, isExecutable: { $0.hasPrefix("/tmp/FAKE/") }, botReady: { true },
    readFile: { path in
      readPaths.append(path)
      switch path {
      case "/tmp/FAKE/data/tools/fake-chain/.slackme-install.json":
        return #"{"version":"1.2.0","settings":{"rpcUrl":["https://rpc.fake.invalid"],"accounts":["acct-fake-1","acct-fake-2"]},"read":[],"approval":["get_balance","send_tx"]}"#
      case "/tmp/FAKE/fake-chain.slackmetool/guide.md", "/tmp/FAKE/data/tools/fake-chain/guide.md": return "# Fake Chain (FAKE)\n안내 본문"
      default: return nil
      }
    },
    agents: { agentsData },
    saveDoc: { req, done in
      events.append("doc")
      docRequests.append(req)
      done(docReply)
    },
    guideInstalled: { guideIds.contains($0) })
  let server = ToolsFake.server
  reply = { op in
    switch op {
    case .inspect: return inspectReply
    case .probe: return probeReply
    case .install: return ["ok": true, "id": "fake-chain", "server": server, "secrets": ["FAKE_CHAIN_KEY_FILE"]]
    case .remove: return ["ok": true]
    case .list: return listReply
    }
  }

  m.open(pkgPath)
  check("sheet: inspect runs with the dropped path; the form opens empty, its tools unknown; its guide read from the package",
    ran == [["tool", "inspect", pkgPath, "--data-root", D]] && m.flow?.step == .form && m.flow?.package?.id == "fake-chain" && m.flow?.values.isEmpty == true
      && m.flow?.probe == .idle && m.flow?.problems.isEmpty == true && m.flow?.replacing == false && m.flow?.guide == "# Fake Chain (FAKE)\n안내 본문"
      && readPaths == ["/tmp/FAKE/fake-chain.slackmetool/slackme-tool.json", "/tmp/FAKE/fake-chain.slackmetool/guide.md"])
  var broken = inspectReply
  broken["problems"] = ["bin/fake-chain: 실행 파일이 아니에요 (FAKE)"]
  let goodReply = reply
  reply = { op in if case .inspect = op { return broken } else { return goodReply(op) } }
  let ranBefore = ran.count
  m.close()
  m.open(pkgPath)
  m.setTrust(true)
  m.set("rpcUrl", "https://rpc.fake.invalid")
  m.probe()
  check("sheet: a package inspect found problems in shows them and runs nothing (the bot's probe and install refuse it)",
    m.flow?.problems == ["bin/fake-chain: 실행 파일이 아니에요 (FAKE)"] && m.flow?.probeBlock == ToolRules.fixFirst && m.flow?.block == ToolRules.fixFirst
      && ran.count == ranBefore + 1)
  reply = goodReply
  m.close()
  ran = []
  m.open(pkgPath)
  m.probe()
  check("sheet: a quarantined program does not run before the owner allows it", ran.count == 1 && m.flow?.probeBlock?.contains("허용") == true
    && m.flow?.block?.contains("허용") == true)
  m.setTrust(true)
  m.probe()
  check("sheet: nor without its required settings", ran.count == 1 && m.flow?.probeBlock?.contains("RPC 주소") == true)
  m.set("rpcUrl", " https://rpc.fake.invalid ")
  m.set("accounts", "acct-fake-1\n acct-fake-2")
  m.probe()
  check("sheet: 도구 목록 확인 runs probe with the settings as --set, and --trust once the owner allowed it",
    ran.last == ["tool", "probe", pkgPath, "--data-root", D, "--set", "rpcUrl=https://rpc.fake.invalid", "--set", "accounts=acct-fake-1", "--set", "accounts=acct-fake-2",
      "--trust"] && m.flow?.probe == .done && m.flow?.tools.count == 5)
  check("sheet: defaults from the manifest; a check-only tool, an undeclared tool or a bad name off",
    m.flow?.choices == ["chain_info": .off, "get_balance": .approval, "send_tx": .approval, "debug_dump": .off, "bad name!": .off] && m.flow?.readAllowed == false)
  m.choose("get_balance", .read)
  m.choose("bad name!", .approval)
  m.choose("debug_dump", .approval)
  m.choose("chain_info", .approval)
  var readFree = pkg
  readFree.secrets = []
  readFree.read = ["chain_info"]
  var readKeyed = readFree
  readKeyed.secrets = pkg.secrets
  check("sheet: only what the bot takes — 답변 중에 씀 for a declared read tool without keys, ✅ 후 실행 for a declared one, else off",
    m.flow?.choices["get_balance"] == .approval && m.flow?.choices["bad name!"] == .off && m.flow?.choices["debug_dump"] == .off
      && m.flow?.choices["chain_info"] == .off && ToolRules.options("chain_info", pkg) == [.off] && ToolRules.options("debug_dump", pkg) == [.off]
      && ToolRules.options("chain_info", readFree) == [.read, .approval, .off] && ToolRules.options("chain_info", readKeyed) == [.approval, .off]
      && ToolRules.options("send_tx", readFree) == [.approval, .off])
  var approvalCheck = pkg
  approvalCheck.approval = ["get_balance", "send_tx", "chain_info"]
  check("a preflight check is never ✅ 후 실행 beside its tool: off by default, and refused in the bot's words when picked",
    ToolRules.choices(probed, approvalCheck, current: nil, keep: [:])["chain_info"] == .off
      && ToolRules.choices(probed, readFree, current: nil, keep: [:])["chain_info"] == .read
      && ToolRules.choices(probed, readKeyed, current: nil, keep: [:])["chain_info"] == .off
      && ToolRules.preflightProblem(approvalCheck, ["send_tx": .approval, "chain_info": .approval]) == "chain_info: send_tx의 사전 확인 도구라 ✅ 후 실행으로 고를 수 없어요"
      && ToolRules.preflightProblem(approvalCheck, ["send_tx": .approval, "chain_info": .off]) == nil)
  m.set("rpcUrl", "https://other.fake.invalid")
  m.install()
  check("sheet: a setting changed after the list was read makes it stale; 추가 waits for a new list",
    m.flow?.stale == true && m.flow?.block?.contains("다시 확인") == true && ran.count == 2)
  m.set("rpcUrl", "https://rpc.fake.invalid")
  check("sheet: back to the same settings, the list holds again; the required key is still missing",
    m.flow?.stale == false && m.flow?.block == "키를 넣어 주세요: 키 파일")
  m.setSecret("FAKE_CHAIN_KEY_FILE", "/tmp/FAKE/keys/chain.key")
  check("sheet: everything there, 추가 can run", m.flow?.block == nil)
  m.install()
  check("추가: install with the settings, the picked tools and --trust (the owner allowed it)",
    ran[2] == ["tool", "install", pkgPath, "--data-root", D, "--set", "rpcUrl=https://rpc.fake.invalid", "--set", "accounts=acct-fake-1", "--set", "accounts=acct-fake-2",
      "--approval", "get_balance,send_tx", "--trust"])
  check("추가: the confirm names the command, each tool's mode and the key, under 실행",
    asked.count == 1 && asked[0].hasPrefix(ToolRules.confirmTitle) && asked[0].contains(Risk.runsCode.rawValue)
      && asked[0].contains("실행: /tmp/FAKE/data/tools/fake-chain/bin/fake-chain --rpc https://rpc.fake.invalid") && asked[0].contains("✅ 후 실행: get_balance, send_tx")
      && asked[0].contains("답변 중에 써요: 없음") && asked[0].contains("키 (.env): FAKE_CHAIN_KEY_FILE"))
  check("추가: mcpServers.fake-chain = the install's server, verbatim, through 설정's save",
    savedServers.count == 1 && savedServers[0].id == "fake-chain" && savedServers[0].name == "Fake Chain" && canonical(savedServers[0].server) == canonical(server))
  check("추가: then the key, one app-save secret request (the picked file's path), never on a command line",
    secretRequests.count == 1 && canonical(secretRequests[0]) == canonical(["kind": "secret", "key": "FAKE_CHAIN_KEY_FILE", "value": "/tmp/FAKE/keys/chain.key"])
      && !ran.joined().contains { $0.contains("chain.key") })
  check("추가: one restart, after the config and the key; the sheet closes, the list is read again",
    events == ["config", "secret", "applied"] && applied == 1 && m.flow == nil && m.note?.1 == .ok && ran.last == ["tool", "list", "--data-root", D]
      && m.list.map(\.id) == ["fake-chain", "fake-notes"])
  let field = ToolRules.field("fake-chain", "Fake Chain")
  check("the save's field: mcpServers.<id>, risky (실행), a block (no form check)",
    field.path == ["mcpServers", "fake-chain"] && field.risk == .runsCode && field.id == "mcpServers.fake-chain")

  // Cancelled at the confirm: a fresh install goes again, nothing is saved.
  ran = []
  events = []
  answer = false
  m.open(pkgPath)
  m.setTrust(true)
  m.set("rpcUrl", "https://rpc.fake.invalid")
  m.set("accounts", "acct-fake-1\nacct-fake-2")
  m.probe()
  m.choose("chain_info", .off)
  m.setSecret("FAKE_CHAIN_KEY_FILE", "/tmp/FAKE/keys/chain.key")
  m.install()
  check("cancelled at the confirm: the fresh install is removed again, nothing saved, the form stays with its key",
    ran.last == ["tool", "remove", "fake-chain", "--data-root", D] && events.isEmpty && m.flow?.step == .form && m.flow?.errors.first?.hasPrefix("저장 안 함") == true
      && m.flow?.secretValues["FAKE_CHAIN_KEY_FILE"] != nil)
  answer = true
  saveReply = ["ok": false, "error": "mcpServers.fake-chain.command: FAKE 오류"]
  ran = []
  m.install()
  check("a config save that fails: the fresh install is removed again, no key sent, the bot's words shown",
    ran.last == ["tool", "remove", "fake-chain", "--data-root", D] && events == ["config"] && secretRequests.count == 1
      && m.flow?.errors == ["mcpServers.fake-chain.command: FAKE 오류"] && m.flow?.step == .form && m.flow?.secretValues["FAKE_CHAIN_KEY_FILE"] != nil)
  saveReply = ["ok": true]
  events = []
  var wrongServer = server
  wrongServer["tools"] = ["chain_info"]
  let saveReplyFn = reply
  reply = { op in if case .install = op { return ["ok": true, "id": "fake-chain", "server": wrongServer] } else { return saveReplyFn(op) } }
  ran = []
  m.install()
  check("an install whose server has other tools than picked is not saved (and is removed again)",
    events.isEmpty && ran.last == ["tool", "remove", "fake-chain", "--data-root", D] && m.flow?.errors.first?.contains("달라요") == true)
  // The bot refuses: a server written by hand has the package's id (its words, exactly as `tool install` prints them).
  let clash = "설정에 같은 id(fake-chain)의 MCP 서버가 이미 있어요 · 이 패키지로 설치한 서버가 아니라 바꾸지 않아요"
  reply = { op in if case .install = op { return ["ok": false, "error": clash, "problems": [clash]] } else { return saveReplyFn(op) } }
  ran = []
  m.install()
  check("an install the bot refuses (a hand-written server has the id): its words as they are; nothing saved, nothing to remove",
    m.flow?.errors == [clash] && m.flow?.step == .form && events.isEmpty && ran.map { $0[1] } == ["install"])
  reply = saveReplyFn
  m.close()
  check("취소 closes the sheet", m.flow == nil)

  // Superseded and closed runs.
  hold = true
  stopped = 0
  m.open(pkgPath)
  let pendingInspect = held.removeLast()
  m.close()
  pendingInspect.1(inspectReply)
  check("closed while inspecting: the run is stopped and its late reply dropped", m.flow == nil && stopped == 1)
  hold = false
  m.open(pkgPath)
  m.setTrust(true)
  m.set("rpcUrl", "https://rpc.fake.invalid")
  hold = true
  m.probe()
  let running = held.removeLast()
  m.set("rpcUrl", "https://second.fake.invalid")
  m.probe()
  running.1(probeReply)
  check("while the list is read, 다시 확인 waits; a setting changed meanwhile leaves the list stale",
    held.isEmpty && m.flow?.probe == .done && m.flow?.stale == true && m.flow?.probedWith?.first?.value == "https://rpc.fake.invalid")
  m.close()
  m.refresh()
  let olderList = held.removeLast()
  m.refresh()
  let newerList = held.removeLast()
  olderList.1(json(#"{"ok":true,"tools":[{"id":"fake-stale","name":"S"}]}"#))
  newerList.1(listReply)
  check("a newer list read stops the older; the older's reply is dropped", stopped == 2 && m.list.map(\.id) == ["fake-chain", "fake-notes"])
  hold = false

  // 편집: the form from the config; nothing new → nothing saved, no restart.
  config = ["mcpServers": ["fake-chain": server, "fake-manual": ["command": "/tmp/FAKE/bin/fake-manual", "tools": ["look"]]]]
  envSet = ["FAKE_CHAIN_KEY_FILE"]
  var installedInspect = inspectReply
  var p2 = installedInspect["package"] as? [String: Any] ?? [:]
  p2["installed"] = true
  p2["quarantined"] = false
  p2["path"] = "/tmp/FAKE/data/tools/fake-chain"
  installedInspect["package"] = p2
  // The list as the bot gives it once the key file is there (nothing missing).
  let listReady = json(
    #"""
    {"ok":true,"tools":[{"id":"fake-chain","name":"Fake Chain","version":"1.2.0","description":"FAKE","path":"/tmp/FAKE/data/tools/fake-chain","configured":true,"commandOk":true,"settingsMissing":[],"secretsMissing":[]},
     {"id":"fake-notes","name":"Fake Notes","version":"0.3","path":"/tmp/FAKE/data/tools/fake-notes","configured":false,"commandOk":false,"settingsMissing":2,"secretsMissing":false}]}
    """#)
  reply = { op in
    switch op {
    case .inspect: return installedInspect
    case .list: return listReady
    default: return saveReplyFn(op)
    }
  }
  m.listed(listReady)
  ran = []
  events = []
  asked = []
  applied = 0
  let cards = m.cards()
  check("cards: installed packages first (with the config's tools), then a server only the config has",
    cards.map(\.id) == ["fake-chain", "fake-notes", "fake-manual"] && cards[0].approval == ["get_balance", "send_tx"] && cards[0].read.isEmpty
      && cards[2].managed == false && cards[2].read == ["look"] && cards[2].command == "/tmp/FAKE/bin/fake-manual")
  m.edit(cards[0])
  check("편집: the installed copy is inspected; settings from its install record; tools and keys from the config",
    ran == [["tool", "inspect", "/tmp/FAKE/data/tools/fake-chain", "--data-root", D]]
      && m.flow?.values == ["rpcUrl": "https://rpc.fake.invalid", "accounts": "acct-fake-1\nacct-fake-2"] && m.flow?.unrecovered.isEmpty == true
      && m.flow?.choices == ["get_balance": .approval, "send_tx": .approval] && m.flow?.fromConfig == true && m.flow?.secretsSaved == ["FAKE_CHAIN_KEY_FILE"]
      && m.flow?.replacing == true && m.flow?.block == nil)
  let configured = ToolRules.server("fake-chain", server)
  let readBack = ToolRules.currentValues(pkg, server: configured)
  check("편집 without a record: settings read back only where an arg (or env value) is exactly {{key}}; the rest asked again",
    readBack == ["rpcUrl": "https://rpc.fake.invalid"] && ToolRules.unrecovered(pkg, server: configured, values: readBack) == ["accounts", "net"]
      && ToolRules.unrecovered(pkg, server: nil, values: [:]).isEmpty && ToolRules.recordValues("not json") == nil
      && ToolRules.recordValues(#"{"settings":{"a":"x","b":["y","z"],"c":3}}"#) == ["a": ["x"], "b": ["y", "z"]]
      && ToolRules.manifestGuide(#"{"guide":"docs/use.md"}"#) == "docs/use.md" && ToolRules.manifestGuide(nil) == "guide.md")
  m.install()
  check("편집 with nothing changed: install runs, no confirm, no save, no key, no restart",
    ran.map { $0[1] } == ["inspect", "install", "list"] && !ran[1].contains("--trust") && asked.isEmpty && events.isEmpty && applied == 0 && m.flow == nil
      && m.note?.1 == .neutral)
  m.edit(cards[0])
  m.setSecret("FAKE_CHAIN_KEY_FILE", "/tmp/FAKE/keys/new.key")
  m.install()
  check("편집 with a new key file only: no config save, the key saved, one restart",
    events == ["secret", "applied"] && canonical(secretRequests.last) == canonical(["kind": "secret", "key": "FAKE_CHAIN_KEY_FILE", "value": "/tmp/FAKE/keys/new.key"]))
  m.edit(cards[0])
  m.set("rpcUrl", "")
  check("편집: a required setting emptied blocks 저장", m.flow?.block?.contains("RPC 주소") == true)
  m.close()
  m.listed(listReply)  // the bot: the key file .env names is not there
  m.edit(cards[0])
  check("편집: a key the bot says is missing (its file gone) is not 저장됨 though .env names it; 저장 waits for it",
    m.flow?.secretsSaved.isEmpty == true && m.flow?.block == "키를 넣어 주세요: 키 파일")
  m.close()
  m.listed(listReady)

  // 빼기.
  events = []
  ran = []
  asked = []
  m.remove(cards[0])
  check("빼기: asked first, then the config entry out, one restart, then the files",
    asked.first?.contains("Fake Chain") == true && events == ["delete", "applied"] && deleted == ["fake-chain"] && ran.first == ["tool", "remove", "fake-chain", "--data-root", D]
      && m.removing == nil && m.note?.1 == .ok)
  events = []
  ran = []
  m.remove(cards[2])
  check("빼기 a server only the config has: the config only", events == ["delete", "applied"] && deleted.last == "fake-manual" && ran.isEmpty)
  events = []
  answer = false
  m.remove(cards[1])
  check("빼기 not confirmed: nothing", events.isEmpty && ran.isEmpty)
  answer = true
  check("빼기's config request: the entry deleted, that path confirmed",
    canonical(ToolRules.deleteOp(id: "fake-chain", sha: "abc")) == canonical(["kind": "config", "mode": "patch", "baseSha": "abc", "changes": [["path": ["mcpServers", "fake-chain"], "delete": true]]])
      && ToolRules.deleteConfirmed("fake-chain") == ["mcpServers.fake-chain"])

  // Older bots.
  reply = { _ in older }
  ran = []
  m.refresh()
  check("an older bot: the list says unsupported", m.listState == .unsupported)
  m.listed(listReply)

  // A fresh 추가 on a new page, as the bot answers it (install's secrets as objects, the list once the tool is in).
  func addFresh(_ x: ToolsModel) {
    x.open(pkgPath)
    x.setTrust(true)
    x.set("rpcUrl", "https://rpc.fake.invalid")
    x.set("accounts", "acct-fake-1\nacct-fake-2")
    x.probe()
    x.choose("chain_info", .off)
    x.setSecret("FAKE_CHAIN_KEY_FILE", "/tmp/FAKE/keys/chain.key")
    x.install()
  }
  let freshReply: (ToolOp) -> [String: Any]? = { op in
    switch op {
    case .inspect: return inspectReply
    case .probe: return probeReply
    case .install: return ["ok": true, "id": "fake-chain", "server": server, "secrets": [["env": "FAKE_CHAIN_KEY_FILE", "label": "키 파일", "kind": "file", "required": true]]]
    case .remove: return ["ok": true]
    case .list: return listReady
    }
  }
  let manualOnly: [String: Any] = ["mcpServers": ["fake-manual": ["command": "/tmp/FAKE/bin/fake-manual", "tools": ["look"]]]]

  // A key the save tool refuses after the config saved: said plainly; the card says 키 필요 until a later save takes it,
  // though the bot's list lacks nothing. The package has a guide and 답변 규칙 lacks the line: offered once, accepted.
  let mk = ToolsModel()
  mk.fx = m.fx
  config = manualOnly
  mirrorConfig = true
  envSet = []
  reply = freshReply
  secretReply = ["ok": false, "error": "키 파일을 찾지 못했어요 · 이 맥에 있는 파일의 전체 경로(/… 또는 ~/…)를 넣어 주세요"]
  let agentsBefore = Data("# 답변 규칙 (FAKE)\n\n- `knowledge/decisions.md` — 팀 결정 (FAKE).\n\n끝.\n".utf8)
  agentsData = agentsBefore
  answer = true
  pointerAnswer = true
  docReply = ["ok": true]
  events = []
  ran = []
  asked = []
  docRequests = []
  addFresh(mk)
  check("a key refused after the config saved: said plainly, and the card says 키 필요 though the bot's list lacks nothing",
    Array(events.prefix(3)) == ["config", "secret", "applied"] && mk.flow == nil && mk.note?.1 == .warn
      && mk.note?.0.contains("도구는 추가했지만 키를 저장하지 못했어요") == true && mk.note?.0.contains("FAKE_CHAIN_KEY_FILE: 키 파일을 찾지 못했어요") == true
      && mk.keyFailed == ["fake-chain": ["FAKE_CHAIN_KEY_FILE"]] && mk.cards().first { $0.id == "fake-chain" }?.statuses == [.needsKey])
  check("추가 of a package with a guide: 답변 규칙's line offered once, after the saves; the doc request exactly (kind doc, its base sha)",
    asked.count == 2 && asked[1].hasPrefix(ToolRules.guideQuestion) && asked[1].contains(ToolRules.guideLine) && events.last == "doc" && docRequests.count == 1
      && canonical(docRequests[0])
        == canonical([
          "kind": "doc", "file": "agents", "baseSha": sha256Hex(agentsBefore),
          "text": "# 답변 규칙 (FAKE)\n\n- `knowledge/decisions.md` — 팀 결정 (FAKE).\n\(ToolRules.guideLine)\n\n끝.\n",
        ]) && !mk.pointerMissing && mk.pointerNote?.1 == .ok)
  secretReply = ["ok": true]
  reply = { op in if case .inspect = op { return installedInspect } else { return freshReply(op) } }
  if let card = mk.cards().first(where: { $0.id == "fake-chain" }) { mk.edit(card) }
  mk.setSecret("FAKE_CHAIN_KEY_FILE", "/tmp/FAKE/keys/chain.key")
  events = []
  asked = []
  mk.install()
  check("…saved later through 편집: the card is 준비됨 again; 편집 offers nothing",
    events == ["secret", "applied"] && mk.keyFailed.isEmpty && mk.cards().first { $0.id == "fake-chain" }?.statuses == [.ready] && asked.isEmpty)

  // The offer declined: nothing written, the card keeps a quiet note; its 넣기 whose save fails undoes nothing.
  let mp = ToolsModel()
  mp.fx = m.fx
  config = manualOnly
  reply = freshReply
  let agentsBare = Data("# 답변 규칙 (FAKE)\n".utf8)
  agentsData = agentsBare
  pointerAnswer = false
  docRequests = []
  asked = []
  addFresh(mp)
  check("its offer declined: nothing written; the card keeps a quiet note to add it later",
    docRequests.isEmpty && mp.pointerMissing && mp.cards().first { $0.id == "fake-chain" }?.guide == true && asked.last?.hasPrefix(ToolRules.guideQuestion) == true
      && mp.note?.1 == .ok)
  pointerAnswer = true
  docReply = ["ok": false, "conflict": true, "error": "다른 곳에서 바뀜 · 다시 불러오기"]
  ran = []
  mp.addPointer()
  check("넣기 whose save fails: said; the tool stays (nothing removed), the note stays",
    docRequests.count == 1
      && canonical(docRequests[0])
        == canonical(["kind": "doc", "file": "agents", "baseSha": sha256Hex(agentsBare), "text": "# 답변 규칙 (FAKE)\n\n\(ToolRules.guideLine)\n"])
      && ran.isEmpty && mp.pointerMissing && mp.pointerNote?.1 == .warn && mp.pointerNote?.0.contains("다른 곳에서 바뀜") == true && mp.list.map(\.id).contains("fake-chain"))
  docReply = ["ok": true]

  // No offer for a package without a guide, nor when 답변 규칙 already names knowledge/tools/.
  var noGuide = inspectReply
  var p3 = noGuide["package"] as? [String: Any] ?? [:]
  p3["guide"] = false
  noGuide["package"] = p3
  reply = { op in if case .inspect = op { return noGuide } else { return freshReply(op) } }
  config = manualOnly
  asked = []
  docRequests = []
  addFresh({ let x = ToolsModel(); x.fx = m.fx; return x }())
  let noOfferWithoutGuide = asked.count == 1 && docRequests.isEmpty
  reply = freshReply
  config = manualOnly
  agentsData = Data("# 답변 규칙 (FAKE)\n\n- 도구 안내는 `knowledge/tools/`에 있어요 (FAKE)\n".utf8)
  asked = []
  let ml = ToolsModel()
  ml.fx = m.fx
  addFresh(ml)
  check("no offer for a package without a guide, nor when 답변 규칙 already names knowledge/tools/",
    noOfferWithoutGuide && asked.count == 1 && docRequests.isEmpty && !ml.pointerMissing && ml.note?.1 == .ok)
  mirrorConfig = false

  // 답변 규칙's line, pure.
  let gl = ToolRules.guideLine
  check("답변 규칙 line: word for word",
    gl == "- `knowledge/tools/` — 설치한 도구의 사용 안내 (도구마다 `knowledge/tools/<도구 id>.md`). 그 도구를 쓰기 전에 읽어요")
  let tpl = "# 안내\n\n- `knowledge/decisions.md` — 팀 결정.\n- `knowledge/hub/INDEX.md` — 프로젝트별 지식 (FAKE).\n\n끝.\n"
  let withLine = ToolRules.guidePointerAdded(to: tpl)
  check("답변 규칙 line: after the last knowledge line, once",
    withLine == "# 안내\n\n- `knowledge/decisions.md` — 팀 결정.\n- `knowledge/hub/INDEX.md` — 프로젝트별 지식 (FAKE).\n\(gl)\n\n끝.\n"
      && ToolRules.guidePointerAdded(to: withLine ?? "") == nil)
  check("답변 규칙 line: already in (the line, or any line naming `knowledge/tools/`): nothing to do",
    ToolRules.guidePointerAdded(to: "규칙\n\(gl)\n") == nil && ToolRules.guidePointerAdded(to: "- 도구 안내는 `knowledge/tools/`에 있어요 (FAKE)\n") == nil)
  check("답변 규칙 line: at the end without a knowledge list; an empty file gets the line alone",
    ToolRules.guidePointerAdded(to: "규칙") == "규칙\n\n\(gl)\n" && ToolRules.guidePointerAdded(to: "규칙\n") == "규칙\n\n\(gl)\n"
      && ToolRules.guidePointerAdded(to: "") == "\(gl)\n" && ToolRules.guideFile(dataRoot: "/tmp/FAKE/data", id: "fake-chain") == "/tmp/FAKE/data/workspace/knowledge/tools/fake-chain.md")

  // Chips.
  let cs = ConfigServer(id: "x", command: "/tmp/FAKE/x", args: [], env: [:], tools: [], approvalTools: ["a"], secretEnv: ["FAKE_K"])
  let ok = InstalledTool(id: "x", name: "X", version: "", description: "", path: "/p", configured: true, commandOk: true)
  var lacking = ok
  lacking.settingsMissing = ["rpcUrl"]
  lacking.secretsMissing = ["FAKE_K"]
  var noBin = ok
  noBin.commandOk = false
  check("chips: 준비됨 only when nothing is missing; 설정 필요, 키 필요, 실행 파일 없음 each when so",
    ToolRules.statuses(listed: ok, server: cs, commandExists: true, envKeys: ["FAKE_K"]) == [.ready]
      && ToolRules.statuses(listed: lacking, server: cs, commandExists: true, envKeys: ["FAKE_K"]) == [.needsSettings, .needsKey]
      && ToolRules.statuses(listed: noBin, server: cs, commandExists: true, envKeys: ["FAKE_K"]) == [.noCommand]
      && ToolRules.statuses(listed: ok, server: nil, commandExists: nil, envKeys: []) == [.needsSettings]
      && ToolRules.statuses(listed: ok, server: cs, commandExists: true, envKeys: []) == [.ready]
      && ToolRules.statuses(listed: nil, server: { var x = cs; x.secretEnv = ["FAKE_K", "FAKE_OPTIONAL"]; return x }(), commandExists: true, envKeys: ["FAKE_K"]) == [.ready]
      && ToolRules.statuses(listed: nil, server: cs, commandExists: false, envKeys: []) == [.noCommand, .needsKey]
      && ToolRules.statuses(listed: ok, server: cs, commandExists: true, envKeys: [], keyFailed: true) == [.needsKey]
      && ToolRules.statuses(listed: nil, server: cs, commandExists: true, envKeys: ["FAKE_K"], keyFailed: true) == [.needsKey]
      && ToolStatus.allCases.map(\.label) == ["준비됨", "설정 필요", "키 필요", "실행 파일 없음"] && ToolStatus.noCommand.level == .bad)

  // .env: which keys are set, never a value.
  check(".env: set keys only (export, quotes, = in values; empty, comments and longer names do not count; the last line wins)",
    ToolRules.envKeys(Data("FAKE_A=x\nexport FAKE_B = \"a=b\"\nFAKE_C=\nFAKE_D=''\n# FAKE_E=1\nFAKE_F_OLD=1\nFAKE_G=1\nFAKE_G=\nFAKE_H= # none\nFAKE_I='q'\r\n".utf8))
      == ["FAKE_A", "FAKE_B", "FAKE_F_OLD", "FAKE_I"])

  // 고급.
  func cmd(_ id: String, _ c: String, _ args: String = "", read: String = "", approval: String = "") -> (server: [String: Any]?, error: String?) {
    ToolRules.commandServer(id: id, command: c, args: args, read: read, approval: approval, taken: ["fake-chain"], home: "/tmp/FAKE/home", isExecutable: { $0.hasPrefix("/tmp/FAKE/") })
  }
  check("고급: a plain server by its command: the config's rules for id, command and tool names, at least one tool",
    canonical(cmd("fake-srv", "~/bin/fake-mcp", "--port\n 7000 \n", read: "look, find", approval: "do_it").server)
      == canonical(["command": "~/bin/fake-mcp", "args": ["--port", "7000"], "tools": ["look", "find"], "approvalTools": ["do_it"]])
      && cmd("Fake", "/tmp/FAKE/x", read: "a").error != nil && cmd("fake-chain", "/tmp/FAKE/x", read: "a").error?.contains("이미") == true
      && cmd("fake-srv", "bin/x", read: "a").error != nil && cmd("fake-srv", "/usr/bin/none-fake", read: "a").error?.contains("없어요") == true
      && cmd("fake-srv", "/tmp/FAKE/x").error != nil && cmd("fake-srv", "/tmp/FAKE/x", read: "a b!").error != nil
      && cmd("fake-srv", "/tmp/FAKE/x", read: "a", approval: "a").error?.contains("한 곳") == true
      && ToolRules.suggestId("/opt/FAKE/My_MCP Server.js") == "my-mcp-server")
  saveReply = ["ok": true]
  events = []
  m.openCommand()
  m.setCommand {
    $0.cmdPath = "/tmp/FAKE/bin/fake-srv"
    $0.cmdRead = "look"
  }
  check("고급: the ID follows the command's name", m.flow?.cmdId == "fake-srv")
  m.setCommand { $0.cmdId = "fake-own" }
  m.setCommand { $0.cmdPath = "/tmp/FAKE/bin/other" }
  check("고급: an ID typed by the owner stays when the command changes", m.flow?.cmdId == "fake-own")
  m.setCommand {
    $0.cmdId = "fake-srv"
    $0.cmdPath = "/tmp/FAKE/bin/fake-srv"
  }
  m.addCommand()
  check("고급: confirmed, then mcpServers.<id> through the same save, one restart",
    events == ["config", "applied"] && savedServers.last?.id == "fake-srv"
      && canonical(savedServers.last?.server) == canonical(["command": "/tmp/FAKE/bin/fake-srv", "tools": ["look"]]) && m.flow == nil)
  check("confirm text: a block for each part, no key line without keys",
    !ToolRules.confirmText(name: "x", server: ["command": "/x", "tools": ["a"]], replacing: false).contains("키 (.env)")
      && ToolRules.confirmText(name: "x", server: ["command": "/x"], replacing: true).contains("지금 설정을 바꿔요"))
  check("icon: the manifest's inside the package, else icon.png; nothing outside it",
    ToolRules.iconFile(nil, package: "/tmp/FAKE/p", source: "/x.zip") == "/tmp/FAKE/p/icon.png" && ToolRules.iconFile("img/i.png", package: "", source: "/tmp/FAKE/q") == "/tmp/FAKE/q/img/i.png"
      && ToolRules.iconFile("../i.png", package: "/tmp/FAKE/p", source: "") == nil && ToolRules.iconFile("/etc/i.png", package: "/tmp/FAKE/p", source: "") == nil
      && ToolRules.iconFile("/tmp/FAKE/p/i.png", package: "/tmp/FAKE/p", source: "") == "/tmp/FAKE/p/i.png")
  var readAsked: [String] = []
  let readFake: (String) -> String? = { readAsked.append($0); return "# FAKE 안내\u{07}\n본문" }
  check("guide: text as given, or a file inside the package read (control characters out); never a file outside it",
    ToolRules.guideText("  짧은 안내 FAKE \n둘째 줄 ", base: "/tmp/FAKE/p", read: readFake) == "짧은 안내 FAKE \n둘째 줄"
      && ToolRules.guideText("guide.md", base: "/tmp/FAKE/p", read: readFake) == "# FAKE 안내\n본문"
      && ToolRules.guideText("../guide.md", base: "/tmp/FAKE/p", read: readFake) == nil && ToolRules.guideText("/etc/x.md", base: "/tmp/FAKE/p", read: readFake) == nil
      && readAsked == ["/tmp/FAKE/p/guide.md"] && ToolRules.guideText(" ", base: "/p", read: readFake) == nil
      && ToolRules.guideText(String(repeating: "가", count: 4100), base: "/p", read: readFake)?.count == 4001)
  let valueKey = ToolSecret(env: "FAKE_API_KEY", label: "API 키", kind: .value, required: true)
  check("keys as the save tool takes them: one line, no quotes or backslashes, a key file by its path",
    ToolRules.secretProblem(valueKey, "fake-value-1") == nil && ToolRules.secretProblem(valueKey, "a\"b") != nil && ToolRules.secretProblem(valueKey, "a\\b") != nil
      && ToolRules.secretProblem(valueKey, "a\nb") != nil && ToolRules.secretProblem(valueKey, "a\tb") != nil
      && ToolRules.secretProblem(pkg.secrets[0], "keys/x.key") == "파일을 골라 주세요" && ToolRules.secretProblem(pkg.secrets[0], "~/keys/x.key") == nil
      && ToolRules.secretProblem(valueKey, String(repeating: "f", count: 4096)) == nil
      && ToolRules.secretProblem(valueKey, String(repeating: "😀", count: 2049)) != nil)  // 2049 characters, 4098 UTF-16 units
  check("errors never carry a typed key", ToolRules.scrub("refused: fake-secret-value-1", " fake-secret-value-1 ") == "refused: •••")
  check("the section: 도구, no form fields (cards and the sheet instead)", toolSettingsSection.id == "tools" && toolSettingsSection.fields.isEmpty)
}
#endif
