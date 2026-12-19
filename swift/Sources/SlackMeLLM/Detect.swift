import Foundation
import SlackMeKit

/// Model CLI detection for `slackme-bot doctor` (plan §3) → state/backends.json, which the app shows. claude is the
/// main model; agy runs only review stage A (the legacy agyArgs call); codex is detection only in this build.
///
/// Search order per CLI: config bins (backends.bins.<id>; agy also review.agyBin) → the bot's PATH → ~/.local/bin →
/// the system dirs (/opt/homebrew/bin, /usr/local/bin) → the newest nvm node's bin → ~/.bun/bin → ~/.volta/bin. The
/// first existing file wins. It is "ok" when it is executable, its `#!` interpreter resolves (codex is `#!/usr/bin/env
/// node`: the CLI's own dir comes first on its child PATH, so an nvm install finds its node) and `--version` exits 0;
/// otherwise "not_runnable" with the reason. Login (shapes unverified, owner probe 8: exit code first, JSON only if it
/// parses): `claude auth status --json`, `codex login status`, `agy login --status`; nothing they print is kept beyond
/// the state and claude's auth method. HOME and the system dirs are parameters: tests use a fixture HOME and stub CLIs.
public enum Detect {
  public enum State: String, Sendable { case ok, missing, notRunnable = "not_runnable" }
  public enum Login: String, Sendable {
    case loggedIn = "logged_in"
    case loggedOut = "logged_out"
    case unknown
  }

  /// One CLI's row of backends.json.
  public struct Found: Sendable, Equatable {
    public var id: BackendID
    public var state: State
    public var path: String?
    /// Where it was found: "config", "PATH", "~/.local/bin", a system dir, "nvm", "~/.bun/bin", "~/.volta/bin".
    public var source: String?
    public var version: String?
    /// Why it is not runnable (Korean, for the app).
    public var problem: String?
    public var login: Login
    /// claude only: the auth method `claude auth status` reports, when it is a plain string.
    public var loginMethod: String?
    public init(id: BackendID, state: State, path: String? = nil, source: String? = nil, version: String? = nil, problem: String? = nil, login: Login = .unknown, loginMethod: String? = nil) {
      self.id = id
      self.state = state
      self.path = path
      self.source = source
      self.version = version
      self.problem = problem
      self.login = login
      self.loginMethod = loginMethod
    }
  }

  public static let defaultSystemDirs = ["/opt/homebrew/bin", "/usr/local/bin"]
  static let commandTimeout: Duration = .seconds(15)

  /// The configured executable for a CLI (trimmed, "~/" expanded), in order; bare names are searched like the default.
  static func configured(_ id: BackendID, _ cfg: Config) -> [String] {
    let v = id == .agy ? cfg.review.agyBin : cfg.backends.bins[id]
    return [v].compactMap { $0.map(jsTrim) }.filter { !$0.isEmpty }
  }

  /// <home>/.nvm/versions/node/<newest>/bin (numeric version order), when there is one.
  static func newestNvm(home: String) -> String? {
    let root = JSPath.join(home, ".nvm", "versions", "node")
    let versions = ((try? FS.readdir(root)) ?? []).compactMap { name -> ([Int], String)? in
      let parts = jsSplit(jsStartsWith(name, "v") ? jsSlice(name, 1) : name, ".").map { Int($0) }
      guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
      return (parts.map { $0! }, name)
    }
    guard let newest = versions.max(by: { $0.0.lexicographicallyPrecedes($1.0) }) else { return nil }
    return JSPath.join(root, newest.1, "bin")
  }

  /// Every place to look, in order: (file, source).
  public static func candidates(_ id: BackendID, config: Config, env: BotEnv, home: String, systemDirs: [String] = defaultSystemDirs) -> [(path: String, source: String)] {
    candidates(name: id.rawValue, configured: configured(id, config), env: env, home: home, systemDirs: systemDirs)
  }

  /// The same search for any CLI without a config (`slackme-bot onboard`: claude, gh, git): `configured` are the
  /// configured executables in order (empty: none), `name` the default bare name.
  public static func candidates(name: String, configured: [String], env: BotEnv, home: String, systemDirs: [String] = defaultSystemDirs) -> [(path: String, source: String)] {
    var out: [(String, String)] = []
    var names: [String] = []
    for c in configured {
      let p = expandHome(c, home: home)
      if jsIncludes(p, "/") { out.append((p, "config")) } else if !names.contains(p) { names.append(p) }
    }
    if names.isEmpty { names = [name] }
    var dirs: [(String, String)] = jsSplit(env["PATH"] ?? "", ":").filter { !$0.isEmpty }.map { ($0, "PATH") }
    dirs.append((JSPath.join(home, ".local", "bin"), "~/.local/bin"))
    dirs += systemDirs.map { ($0, $0) }
    if let nvm = newestNvm(home: home) { dirs.append((nvm, "nvm")) }
    dirs.append((JSPath.join(home, ".bun", "bin"), "~/.bun/bin"))
    dirs.append((JSPath.join(home, ".volta", "bin"), "~/.volta/bin"))
    for n in names { for (d, s) in dirs { out.append((JSPath.join(d, n), s)) } }
    return out
  }

  /// The first candidate that is an executable regular file, nil when there is none (`slackme-bot onboard`).
  public static func firstExecutable(name: String, configured: [String] = [], env: BotEnv, home: String, systemDirs: [String] = defaultSystemDirs) -> String? {
    candidates(name: name, configured: configured, env: env, home: home, systemDirs: systemDirs).first { isRegularFile($0.path) && isExecutable($0.path) }?.path
  }

  static func isRegularFile(_ p: String) -> Bool {
    var st = Darwin.stat()
    return fstatat(AT_FDCWD, p, &st, 0) == 0 && (st.st_mode & S_IFMT) == S_IFREG
  }

  static func isExecutable(_ p: String) -> Bool { access(p, X_OK) == 0 }

  /// The `#!` line's interpreter problem, if any (`/usr/bin/env x` must find x on `path`).
  static func interpreterProblem(_ file: String, path: String) -> String? {
    guard let fh = FileHandle(forReadingAtPath: file) else { return nil }
    defer { try? fh.close() }
    let head = Array((try? fh.read(upToCount: 512)) ?? Data())
    guard head.starts(with: Array("#!".utf8)) else { return nil }
    let first = String(decoding: head.prefix { $0 != 0x0A }.dropFirst(2), as: UTF8.self)
    let words = jsSplit(jsTrim(first), " ").filter { !$0.isEmpty }
    guard let interp = words.first else { return "#! 줄이 비어 있음" }
    if JSPath.basename(interp) == "env", let name = words.dropFirst().first(where: { !jsStartsWith($0, "-") }) {
      return ProcessRunner.resolveExecutable(name, path: path) == nil ? "\(name) 없음 (#!\(jsTrim(first)))" : nil
    }
    return isExecutable(interp) ? nil : "\(interp) 없음 (#!\(jsTrim(first)))"
  }

  /// The child PATH for a CLI: its own dir first, then the bot's PATH.
  static func childPath(_ file: String, env: BotEnv) -> String {
    let rest = env["PATH"] ?? ""
    return rest.isEmpty ? JSPath.dirname(file) : "\(JSPath.dirname(file)):\(rest)"
  }

  static func run(_ file: String, _ args: [String], env: [String: String], home: String) async -> ProcessResult? {
    try? await ProcessRunner.run(ProcessSpec(file, args, environment: env, cwd: home, timeout: commandTimeout, killGrace: .seconds(2)))
  }

  /// Finds and checks one CLI. `stripEnv` = the pack's describe stripEnv (the checks run with the connector env).
  public static func detect(
    _ id: BackendID, config: Config, env: BotEnv, home: String, systemDirs: [String] = defaultSystemDirs, stripEnv: [String] = []
  ) async -> Found {
    guard let (file, source) = candidates(id, config: config, env: env, home: home, systemDirs: systemDirs).first(where: { isRegularFile($0.path) }) else {
      return Found(id: id, state: .missing)
    }
    var f = Found(id: id, state: .notRunnable, path: file, source: source)
    guard isExecutable(file) else {
      f.problem = "실행 권한 없음"
      return f
    }
    let path = childPath(file, env: env)
    if let p = interpreterProblem(file, path: path) {
      f.problem = p
      return f
    }
    var childEnv = ChildEnvs.connector(env: env, stripEnv: stripEnv)
    childEnv["PATH"] = path
    guard let v = await run(file, ["--version"], env: childEnv, home: home), v.exitCode == 0, !v.timedOut else {
      f.problem = "--version 실패"
      return f
    }
    f.state = .ok
    f.version = jsSplit(jsTrim(v.stdoutText), "\n").first.map(jsTrim)
    let loginArgs: [String] =
      switch id {
      case .claude: ["auth", "status", "--json"]
      case .codex: ["login", "status"]
      case .agy: ["login", "--status"]
      }
    if let r = await run(file, loginArgs, env: childEnv, home: home), !r.timedOut {
      f.login = r.exitCode == 0 ? .loggedIn : r.exitCode == 1 ? .loggedOut : .unknown
      // The whole output as one JSON value (it may be pretty-printed), else its last line.
      if id == .claude, let j = (try? JSONParser.parse(jsTrim(r.stdoutText))) ?? ClaudeResultLine.last(in: r.stdoutText)?.value {
        if let b = j["loggedIn"]?.boolValue { f.login = b ? .loggedIn : .loggedOut }
        f.loginMethod = j["authMethod"]?.stringValue
      }
    }
    return f
  }

  /// How the sandboxed claude authenticates: only these env vars cross into its isolated home (claude.ts childEnv).
  public static func sandboxAuth(_ env: BotEnv) -> String {
    if !(env["ANTHROPIC_API_KEY"] ?? "").isEmpty { return "apiKey" }
    if !(env["CLAUDE_CODE_OAUTH_TOKEN"] ?? "").isEmpty { return "oauthToken" }
    return "login"
  }

  /// What each CLI is for in this build.
  public static func use(_ id: BackendID) -> String {
    switch id {
    case .claude: "main"
    case .agy: "review-a"
    case .codex: "detect-only"
    }
  }

  static func opt(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }

  /// state/backends.json (v1), one flat object per CLI under its id:
  /// `{"v":1,"checkedAt":ISO,"claude":{…},"codex":{…},"agy":{…}}`, each
  /// `{"state","path","source","version","problem","login","loginMethod","use","roles"}` (+ claude's "sandboxAuth"); an
  /// unknown value is null, `roles` = the roles that CLI runs in this build (RoleEligibility).
  public static func backendsJSON(_ found: [Found], config: Config, env: BotEnv, checkedAtMs: Int) -> JSONValue {
    var root: JSObject = ["v": 1, "checkedAt": .string(jsISOString(checkedAtMs))]
    for f in found {
      var o: JSObject = [
        "state": .string(f.state.rawValue), "path": opt(f.path), "source": opt(f.source), "version": opt(f.version),
        "problem": opt(f.problem), "login": .string(f.login.rawValue), "loginMethod": opt(f.loginMethod), "use": .string(use(f.id)),
        "roles": .array(ModelRole.allCases.filter { RoleEligibility.backend(for: $0) == f.id }.map { .string($0.rawValue) }),
      ]
      if f.id == .claude { o["sandboxAuth"] = .string(sandboxAuth(env)) }
      root[f.id.rawValue] = .object(o)
    }
    return .object(root)
  }

  /// One line of `doctor`'s output: id, state, version, where, login, what it runs here.
  public static func summary(_ f: Found, config: Config, env: BotEnv) -> String {
    var parts = [f.id.rawValue, f.state.rawValue]
    if let v = f.version { parts.append(v) }
    if let p = f.path { parts.append(f.source.map { "\(p) (\($0))" } ?? p) }
    if let problem = f.problem { parts.append("문제: \(problem)") }
    if f.state == .ok { parts.append("로그인: \(f.login.rawValue)\(f.loginMethod.map { " (\($0))" } ?? "")") }
    if f.id == .claude { parts.append("봇 실행 인증: \(sandboxAuth(env))") }
    let roles = ModelRole.allCases.filter { RoleEligibility.backend(for: $0) == f.id }.map(\.rawValue)
    parts.append("\(use(f.id))\(roles.isEmpty ? "" : ": \(roles.joined(separator: ", "))")")
    return parts.joined(separator: "  ")
  }

  /// Detects all three CLIs and writes state/backends.json (0600, atomic). Returns the rows.
  public static func doctor(
    config: Config, paths: Paths, env: BotEnv, home: String, systemDirs: [String] = defaultSystemDirs, stripEnv: [String] = [],
    clock: any Clock = SystemClock()
  ) async throws -> [Found] {
    var rows: [Found] = []
    for id in BackendID.allCases { rows.append(await detect(id, config: config, env: env, home: home, systemDirs: systemDirs, stripEnv: stripEnv)) }
    try JsonStore("backends.json", dir: paths.stateDir) { .null }.write(backendsJSON(rows, config: config, env: env, checkedAtMs: clock.nowMs()))
    return rows
  }
}
