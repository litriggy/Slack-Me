// `slackme-bot tool inspect|probe|install|remove|list` (Swift only): tool packages for 설정 › 도구. Each run prints
// exactly ONE JSON line (the command file prints what `run` returns), exit 0 — a soft failure is `"ok":false` with
// `"error"` (the first problem) and `"problems"` — and exit 2 on a usage error. Problem lines are fixed Korean texts;
// nothing from .env is ever printed, and nothing a package's server says beyond its tool list.
//
//   inspect <path>      the manifest and file checks (ToolFiles.open): nothing in the package runs
//   probe <path>        starts the server once with the settings filled in, HOME and PATH as LocalPack gives a server
//                       the bot starts, and no secret; tools/list through MCPClient. A quarantined package needs --trust
//                       (the owner said they trust it) and then runs from a scratch copy without the quarantine (the
//                       package itself is left as it is): macOS kills a quarantined program that was never run before
//                       (SIGKILL at exec, seen with an ad-hoc signed server unpacked from a quarantined zip), so without
//                       it nothing is started
//   install <path>      copies the package to <data>/tools/<id>/ (an older version replaced, <data>/state/tools/<id>/
//                       kept), removes com.apple.quarantine only with --trust (a quarantined package is refused without),
//                       its guide → <data>/workspace/knowledge/tools/<id>.md, and prints the mcpServers entry the app
//                       saves through app-save (this command never writes the config)
//   remove <id>         deletes <data>/tools/<id>/ and the guide (the state folder stays)
//   list                every installed package with its state in this install
// <path> may also be this install's folder of an installed package (list's "path"): inspect shows its settings and
// secrets again, install from it changes the settings or tools (the state folder stays).
// probe, install, remove and list need the data root named (the command file checks: --data-root or SLACKME_DATA_ROOT).
import Darwin
import Foundation
import SlackMeKit

public enum ToolCommand {
  public enum Sub: String, Sendable, CaseIterable { case inspect, probe, install, remove, list }

  /// The parsed arguments (after the command name, without --data-root).
  public struct Options: Sendable, Equatable {
    public var sub: Sub
    /// The package path (inspect, probe, install) or the id (remove).
    public var target = ""
    public var sets: [ToolSettingInput] = []
    /// install: --read (nil: not given, none).
    public var read: [String]?
    /// install: --approval (nil: not given, none).
    public var approval: [String]?
    public var trust = false

    public init(sub: Sub, target: String = "", sets: [ToolSettingInput] = [], read: [String]? = nil, approval: [String]? = nil, trust: Bool = false) {
      self.sub = sub
      self.target = target
      self.sets = sets
      self.read = read
      self.approval = approval
      self.trust = trust
    }

    /// The subcommands that run from or write into a data root: it must be named.
    public var needsDataRoot: Bool { sub != .inspect }
  }

  public struct UsageError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
  }

  /// The help line (`slackme-bot help`).
  public static let usageLine =
    "inspect <package> | probe <package> [--set key=value]… [--trust] | install <package> [--set key=value]… [--read a,b] [--approval c] [--trust] | remove <id> | list — tool packages, one JSON line (all but inspect need --data-root <dir>)"
  static let usageText =
    "사용법: slackme-bot tool inspect <패키지> | probe <패키지> [--set 키=값]… [--trust] | install <패키지> [--set 키=값]… [--read 도구,…] [--approval 도구,…] [--trust] | remove <id> | list --data-root <폴더>"
  public static let dataRootText = "slackme-bot tool: 데이터 폴더를 정해 주세요 — --data-root <폴더> 또는 SLACKME_DATA_ROOT=<폴더>"

  /// `<sub> <target>? [options]`: options only where they belong (`--set` repeats, the others at most once); anything
  /// else is a usage error.
  public static func parse(_ args: [String]) throws(UsageError) -> Options {
    guard let first = args.first, let sub = Sub(rawValue: first) else { throw UsageError(message: usageText) }
    var o = Options(sub: sub)
    var positional: [String] = []
    var seen: Set<String> = []
    let allowed: [String] =
      switch sub {
      case .probe: ["--set", "--trust"]
      case .install: ["--set", "--read", "--approval", "--trust"]
      default: []
      }
    var i = 1
    while i < args.count {
      let a = args[i]
      guard jsStartsWith(a, "--") else {
        positional.append(a)
        i += 1
        continue
      }
      guard allowed.contains(a) else { throw UsageError(message: "tool \(sub.rawValue): 알 수 없는 인자 \(jsSlice(a, 0, 40)) · \(usageText)") }
      if a != "--set" {
        guard seen.insert(a).inserted else { throw UsageError(message: "tool: \(a)는 한 번만 줄 수 있어요") }
      }
      if a == "--trust" {
        o.trust = true
        i += 1
        continue
      }
      guard i + 1 < args.count else { throw UsageError(message: "tool \(sub.rawValue): \(a) 뒤에 값이 필요해요") }
      let v = args[i + 1]
      switch a {
      case "--set":
        let eq = jsIndexOf(v, "=")
        guard eq > 0 else { throw UsageError(message: "tool \(sub.rawValue): --set 뒤에는 키=값이 와요") }
        o.sets.append(ToolSettingInput(key: jsSlice(v, 0, eq), value: jsSlice(v, eq + 1)))
      case "--read": o.read = names(v)
      default: o.approval = names(v)
      }
      i += 2
    }
    switch sub {
    case .list:
      if !positional.isEmpty { throw UsageError(message: "tool list: 인자를 받지 않아요 · \(usageText)") }
    case .remove:
      guard positional.count == 1, ToolManifest.idPattern.test(positional[0]) else {
        throw UsageError(message: "tool remove: 도구 id 하나가 필요해요 (소문자·숫자·-) · \(usageText)")
      }
      o.target = positional[0]
    default:
      guard positional.count == 1, !positional[0].isEmpty else { throw UsageError(message: "tool \(sub.rawValue): 패키지 경로 하나가 필요해요 · \(usageText)") }
      o.target = positional[0]
    }
    return o
  }

  /// "a,b" → ["a", "b"] (trimmed, empty ones dropped, each once).
  static func names(_ v: String) -> [String] {
    var out: [String] = []
    for n in jsSplit(v, ",").map(jsTrim) where !n.isEmpty && !out.contains(where: { jsStrictEquals($0, n) }) { out.append(n) }
    return out
  }

  /// The line one run prints.
  public static func run(_ o: Options, _ ctx: ToolContext) async -> JSONValue {
    switch o.sub {
    case .inspect: return await inspect(o.target, ctx)
    case .probe: return await probe(o, ctx)
    case .install: return await install(o, ctx)
    case .remove: return remove(o.target, ctx)
    case .list: return await list(ctx)
    }
  }

  enum Text {
    static let quarantined = "인터넷에서 받은 패키지예요 (macOS 격리 표시) · 만든 사람을 믿을 수 있으면 신뢰한다고 확인해 주세요"
    static func missingTools(_ names: [String]) -> String { "선언한 도구가 서버의 도구 목록에 없어요: \(names.joined(separator: ", "))" }
    static func notRead(_ t: String) -> String { "--read \(t): 패키지가 읽기 도구로 선언하지 않았어요" }
    static func unknownTool(_ t: String) -> String { "--approval \(t): 패키지에 없는 도구예요" }
    static func both(_ t: String) -> String { "\(t): 읽기와 승인 후 실행 중 하나만 골라 주세요" }
    static func preflightApproval(_ check: String, _ tool: String) -> String { "\(check): \(tool)의 사전 확인 도구라 승인 후 실행으로 고를 수 없어요" }
    static let noTools = "도구를 하나 이상 골라 주세요 (--read, --approval)"
    static func collision(_ id: String) -> String { "설정에 같은 id(\(id))의 MCP 서버가 이미 있어요 · 이 패키지로 설치한 서버가 아니라 바꾸지 않아요" }
    static func installFailed(_ why: String) -> String { "설치하지 못했어요 (\(jsSlice(why, 0, 160)))" }
    static func notInstalled(_ id: String) -> String { "설치된 도구가 아니에요: \(id)" }
    static func removeFailed(_ id: String) -> String { "지우지 못했어요: \(id)" }
    static let scratchFailed = "확인용 복사본을 만들지 못했어요"
  }

  static func failure(_ problems: [String]) -> JSONValue {
    .object(JSObject([("ok", false), ("error", .string(problems.first ?? "")), ("problems", .array(problems.map { .string($0) }))]))
  }

  // MARK: inspect

  /// `{"ok":true,"package":{"path",…manifest fields…,"guide","icon","quarantined","signed","installed"},"problems":[…]}`;
  /// `{"ok":false,"error","problems"}` when the path holds no package manifest at all.
  public static func inspect(_ path: String, _ ctx: ToolContext) async -> JSONValue {
    let pkg: ToolPackage
    switch await ToolFiles.open(path, ctx) {
    case let .success(p): pkg = p
    case let .failure(r): return failure(r.problems)
    }
    var o = JSObject([("path", .string(pkg.root))] + pkg.manifest.fields)
    o["guide"] = .bool(pkg.guide)
    o["icon"] = .bool(pkg.icon)
    o["quarantined"] = .bool(pkg.quarantined)
    o["signed"] = .bool(pkg.signed)
    o["installed"] = ToolLayout.installed(ctx.paths, id: pkg.manifest.id).map { .string($0.version) } ?? .null
    return .object(JSObject([("ok", true), ("package", .object(o)), ("problems", .array(pkg.problems.map { .string($0) }))]))
  }

  // MARK: probe

  /// `{"ok":true,"tools":[{"name","description","inputSchema"}],"problems":[…]}` (a problem: declared tools the server
  /// does not list). Not run when the package has problems, a setting is missing, or it is quarantined without --trust.
  public static func probe(_ o: Options, _ ctx: ToolContext) async -> JSONValue {
    let pkg: ToolPackage
    switch await ToolFiles.open(o.target, ctx) {
    case let .success(p): pkg = p
    case let .failure(r): return failure(r.problems)
    }
    if !pkg.problems.isEmpty { return failure(pkg.problems) }
    let m = pkg.manifest
    let (values, setProblems) = m.values(o.sets, secrets: knownSecrets(ctx))
    if !setProblems.isEmpty { return failure(setProblems) }
    if pkg.quarantined && !o.trust { return failure([Text.quarantined]) }
    var root = pkg.root
    var scratch: String?
    if pkg.quarantined {
      let dir = JSPath.join(ctx.inbox, "probe-\(ctx.pid)-\(UInt32.random(in: 0...UInt32.max))")
      let copy = JSPath.join(dir, JSPath.basename(pkg.root))
      do {
        try FS.mkdirp(dir, mode: 0o700)
        try FileManager.default.copyItem(atPath: pkg.root, toPath: copy)
      } catch {
        FS.rm(dir, recursive: true)
        return failure([Text.scratchFailed])
      }
      ToolFiles.unquarantine(copy)
      root = copy
      scratch = dir
    }
    defer { if let scratch { FS.rm(scratch, recursive: true) } }
    let stateDir = ToolLayout.stateDir(ctx.paths, id: m.id)
    try? FS.mkdirp(stateDir, mode: 0o700)
    let (args, env) = m.render(values, stateDir: stateDir)
    let server = Config.MCPServer(id: m.id, command: JSPath.join(root, m.command), args: args, env: env)
    let launch = MCPLaunch(
      server: m.id, command: server.command, args: args.map { expandHome($0, home: ctx.home) },
      environment: LocalPack.environment(server, secrets: false, home: ctx.home, env: ctx.env), cwd: ctx.paths.dataRoot, timeout: ctx.listTimeout)
    let tools: [MCPTool]
    do {
      tools = try await MCPClient.listTools(launch, log: ctx.log)
    } catch {
      return failure([jsMessage(error)])
    }
    let listed = tools.map(\.name)
    let declared = m.read + m.approval + m.preflight.map(\.check)
    var missing: [String] = []
    for t in declared where !listed.contains(where: { jsStrictEquals($0, t) }) && !missing.contains(where: { jsStrictEquals($0, t) }) { missing.append(t) }
    let out: [JSONValue] = tools.map { t in
      .object(JSObject([("name", .string(t.name)), ("description", t.description.map(JSONValue.string) ?? .null), ("inputSchema", t.inputSchema ?? .null)]))
    }
    return .object(JSObject([("ok", true), ("tools", .array(out)), ("problems", missing.isEmpty ? [] : [.string(Text.missingTools(missing))])]))
  }

  // MARK: install

  /// `{"ok":true,"id","server":{"command","args","env","secretEnv","tools","approvalTools","preflight"},"secrets":[…]}`:
  /// the mcpServers entry for the app to save (app-save `config`), and the secrets for it to ask for (app-save `secret`).
  public static func install(_ o: Options, _ ctx: ToolContext) async -> JSONValue {
    let pkg: ToolPackage
    switch await ToolFiles.open(o.target, ctx) {
    case let .success(p): pkg = p
    case let .failure(r): return failure(r.problems)
    }
    if !pkg.problems.isEmpty { return failure(pkg.problems) }
    let m = pkg.manifest
    let (values, setProblems) = m.values(o.sets, secrets: knownSecrets(ctx))
    let read = o.read ?? []
    let approval = o.approval ?? []
    let problems = setProblems + choiceProblems(m, read: read, approval: approval)
    if !problems.isEmpty { return failure(problems) }
    if pkg.quarantined && !o.trust { return failure([Text.quarantined]) }
    let dest = ToolLayout.installDir(ctx.paths, id: m.id)
    if let mine = configuredServers(ctx.paths)[m.id], !jsStartsWith(expandHome(mine.command, home: ctx.home), dest + "/") {
      return failure([Text.collision(m.id)])
    }
    do {
      try place(pkg, at: dest, trust: o.trust, ctx)
    } catch {
      return failure([Text.installFailed(jsMessage(error))])
    }
    let preflight = m.preflight.filter { p in approval.contains { jsStrictEquals($0, p.tool) } }
    let record: JSObject = [
      "version": .string(m.version), "settings": .object(JSObject(m.settings.compactMap { s in values[s.key].map { (s.key, .array($0.map { .string($0) })) } })),
      "read": .array(read.map { .string($0) }), "approval": .array(approval.map { .string($0) }),
    ]
    let stateDir = ToolLayout.stateDir(ctx.paths, id: m.id)
    let guideFile = ToolLayout.guideFile(ctx.paths, id: m.id)
    do {
      try FS.writeFile(ToolLayout.recordFile(ctx.paths, id: m.id), JSONWriter.stringify(.object(record), indent: 2) + "\n", mode: 0o600)
      try FS.mkdirp(stateDir, mode: 0o700)
      if let g = m.guide {
        try FS.mkdirp(JSPath.dirname(guideFile), mode: 0o700)
        try FS.writeFile(guideFile, try FS.readFile(JSPath.join(dest, g)), mode: 0o644)
      } else {
        FS.rm(guideFile)
      }
    } catch {
      return failure([Text.installFailed(jsMessage(error))])
    }
    let (args, env) = m.render(values, stateDir: stateDir)
    let server = JSObject([
      ("command", .string(JSPath.join(dest, m.command))), ("args", .array(args.map { .string($0) })),
      ("env", .object(JSObject(env.map { ($0.key, .string($0.value)) }))), ("secretEnv", .array(m.secrets.map { .string($0.env) })),
      ("tools", .array(read.map { .string($0) })), ("approvalTools", .array(approval.map { .string($0) })),
      ("preflight", .object(JSObject(preflight.map { ($0.tool, .string($0.check)) }))),
    ])
    return .object(JSObject([("ok", true), ("id", .string(m.id)), ("server", .object(server)), ("secrets", .array(m.secrets.map(\.json)))]))
  }

  /// The owner's choice of tools: read ones the package declares as read; approval ones it declares at all (a read tool
  /// may wait for ✅ too, never the other way round); none in both; never a preflight tool of a chosen approval tool as
  /// an approval tool; at least one.
  static func choiceProblems(_ m: ToolManifest, read: [String], approval: [String]) -> [String] {
    var p: [String] = []
    let has = { (list: [String], t: String) in list.contains { jsStrictEquals($0, t) } }
    for t in read where !has(m.read, t) { p.append(Text.notRead(t)) }
    for t in approval where !has(m.approval, t) && !has(m.read, t) { p.append(Text.unknownTool(t)) }
    for t in read where has(approval, t) { p.append(Text.both(t)) }
    for pf in m.preflight where has(approval, pf.tool) && has(approval, pf.check) { p.append(Text.preflightApproval(pf.check, pf.tool)) }
    if read.isEmpty && approval.isEmpty { p.append(Text.noTools) }
    return p
  }

  /// The package copied to `dest` (a fresh copy first, then swapped in, the old one removed last), its quarantine
  /// removed when the owner trusts it.
  static func place(_ pkg: ToolPackage, at dest: String, trust: Bool, _ ctx: ToolContext) throws {
    let dir = JSPath.dirname(dest)
    let name = JSPath.basename(dest)
    let fresh = JSPath.join(dir, ".\(name).new-\(ctx.pid)")
    let old = JSPath.join(dir, ".\(name).old-\(ctx.pid)")
    try FS.mkdirp(dir, mode: 0o700)
    FS.rm(fresh, recursive: true)
    FS.rm(old, recursive: true)
    do {
      try FileManager.default.copyItem(atPath: pkg.root, toPath: fresh)
      // The copy is what runs and what the guide is read from: checked again (the package may have changed since).
      if let p = ToolFiles.walk(fresh).problems.first { throw BotError(p) }
      if trust { ToolFiles.unquarantine(fresh) }
      FS.rm(JSPath.join(fresh, ToolLayout.recordName))
      if ToolFiles.lexists(dest) { try FS.rename(dest, old) }
      do {
        try FS.rename(fresh, dest)
      } catch {
        if ToolFiles.lexists(old) { try? FS.rename(old, dest) }
        throw error
      }
    } catch {
      FS.rm(fresh, recursive: true)
      throw error
    }
    FS.rm(old, recursive: true)
  }

  // MARK: remove

  /// `{"ok":true}`: the package's folder and guide are gone (its state folder stays).
  public static func remove(_ id: String, _ ctx: ToolContext) -> JSONValue {
    let dir = ToolLayout.installDir(ctx.paths, id: id)
    let guide = ToolLayout.guideFile(ctx.paths, id: id)
    guard ToolFiles.lexists(dir) || ToolFiles.lexists(guide) else { return failure([Text.notInstalled(id)]) }
    FS.rm(dir, recursive: true)
    FS.rm(guide)
    if ToolFiles.lexists(dir) || ToolFiles.lexists(guide) { return failure([Text.removeFailed(id)]) }
    return .object(["ok": true])
  }

  // MARK: list

  /// `{"ok":true,"tools":[{"id","name","version","description","path","configured","commandOk","settingsMissing",
  /// "secretsMissing"}]}`, by id. configured: the config's mcpServers runs this package (its id, a command inside the
  /// package); commandOk: the command can run here; settingsMissing: required settings install was not given;
  /// secretsMissing: secrets whose .env line is missing (required ones) or names no file (`kind: file`). No value is
  /// ever printed.
  public static func list(_ ctx: ToolContext) async -> JSONValue {
    let dir = ToolLayout.toolsDir(ctx.paths)
    let ids = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { n in
      var st = Darwin.stat()
      return ToolManifest.idPattern.test(n) && lstat(JSPath.join(dir, n), &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }.jsSorted()
    let configured = configuredServers(ctx.paths)
    let dotenv = envFile(ctx.paths)
    var out: [JSONValue] = []
    for id in ids {
      let path = ToolLayout.installDir(ctx.paths, id: id)
      let m = ToolLayout.installed(ctx.paths, id: id)
      let mine = configured[id].map { jsStartsWith(expandHome($0.command, home: ctx.home), path + "/") } ?? false
      var commandOk = false
      if let m, ToolManifest.isCommandPath(m.command) {
        commandOk = await ToolFiles.command(JSPath.join(path, m.command), rel: m.command, arm64Host: ctx.arm64Host).problems.isEmpty
      }
      let settingsMissing = m.map { $0.missing(recordedSettings(ctx.paths, id: id)) } ?? []
      let secretsMissing = (m?.secrets ?? []).filter { s in
        let v = jsTrim(dotenv[s.env] ?? "")
        if v.isEmpty { return s.required }
        guard s.kind == .file else { return false }
        var st = Darwin.stat()
        return stat(expandHome(v, home: ctx.home), &st) != 0 || (st.st_mode & S_IFMT) == S_IFDIR
      }.map(\.env)
      out.append(.object(JSObject([
        ("id", .string(id)), ("name", .string(m?.name ?? id)), ("version", .string(m?.version ?? "")), ("description", .string(m?.description ?? "")),
        ("path", .string(path)), ("configured", .bool(mine)), ("commandOk", .bool(commandOk)),
        ("settingsMissing", .array(settingsMissing.map { .string($0) })), ("secretsMissing", .array(secretsMissing.map { .string($0) })),
      ])))
    }
    return .object(JSObject([("ok", true), ("tools", .array(out))]))
  }

  // MARK: this install

  /// The config's mcpServers entries by id (command and secretEnv), read from the raw file so a config that fails
  /// validation elsewhere still answers.
  static func configuredServers(_ paths: Paths) -> [String: (command: String, secretEnv: [String])] {
    guard let text = try? FS.readText(paths.configFile), let v = try? JSONParser.parse(text), let servers = v["mcpServers"]?.objectValue else { return [:] }
    var out: [String: (command: String, secretEnv: [String])] = [:]
    for (id, s) in servers {
      out[id] = (s["command"]?.stringValue ?? "", (s["secretEnv"]?.arrayValue ?? []).compactMap(\.stringValue))
    }
    return out
  }

  /// <data>/.env as dotenv reads it.
  static func envFile(_ paths: Paths) -> [String: String] {
    guard let text = try? FS.readText(paths.envFile) else { return [:] }
    var out: [String: String] = [:]
    for (k, v) in Dotenv.parse(text) { out[k] = v }
    return out
  }

  /// The settings install was given (none: no record).
  static func recordedSettings(_ paths: Paths, id: String) -> [String: [String]] {
    guard let text = try? FS.readText(ToolLayout.recordFile(paths, id: id)), let v = try? JSONParser.parse(text), let s = v["settings"]?.objectValue else {
      return [:]
    }
    var out: [String: [String]] = [:]
    for (k, list) in s { out[k] = (list.arrayValue ?? []).compactMap(\.stringValue) }
    return out
  }

  /// What the egress checks know as secrets in this install (the config's secretEnv files and values too): a setting
  /// holding one is refused (settings are saved in the config as they are).
  static func knownSecrets(_ ctx: ToolContext) -> [String] {
    var names: [String] = []
    for (_, s) in configuredServers(ctx.paths) { names += s.secretEnv }
    return Egress.knownSecrets(env: ctx.env, secretFileEnvs: names, home: ctx.home)
  }
}
