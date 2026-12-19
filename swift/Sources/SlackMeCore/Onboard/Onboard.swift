// `slackme-bot onboard status|discover|login|channel` (Swift only): the first-time setup done by Claude instead of by hand.
// Usable before any config exists. Each run prints exactly ONE JSON line on stdout (the command file prints what
// `run` returns), progress only on stderr, exit 0 (a soft failure is `"ok":false` with `"error"`), exit 2 on a usage
// error. Nothing from .env is ever printed beyond a boolean, and no problem line quotes raw model or CLI output.
//
//   status    the claude CLI (path, version), the owner's own Claude login (`claude auth status --json` with the
//             connector env: the normal login), the bot's (the same command with the env answering runs get),
//             whether .env holds a Claude token, and gh. No model call.
//   discover  one `claude -p` run over the owner's claude.ai Slack connector (read-only tools, the send guard as its
//             hook, structured output) for the profile and the channels worth answering in, plus a local scan for git
//             work trees with a GitHub remote, ranked by the owner's own recent commits, plus the owner's Rex host
//             labels (`rex hosts`, OnboardRex; none without rex). Each part may fail alone.
//   login     the bot's own Claude login, so no token is pasted: `claude auth login --claudeai` with the env answering
//             runs get in login mode (ChildEnvs.bot: the bot's own CLAUDE_CONFIG_DIR, the owner's HOME so macOS finds
//             the login keychain; claude names the keychain item per config dir). It opens the browser and waits for
//             the localhost callback (no TTY needed); then `claude auth status` with that env decides.
//   channel   the channels the owner pastes (links or ids), each to its id (from the input alone) and name (the Web API
//             with the owner's user token, else one connector run as discover's): OnboardChannel.
import Foundation
import SlackMeKit
import SlackMeLLM
import SlackMeSlack

public enum Onboard {
  public enum Sub: String, Sendable, CaseIterable { case status, discover, login, channel }

  /// The parsed arguments (after the command name, without --data-root).
  public struct Options: Sendable, Equatable {
    public var sub: Sub
    /// discover: the Slack part (`--no-slack` turns it off).
    public var slack = true
    /// discover: the local repo scan (`--no-repos` turns it off).
    public var repos = true
    /// discover: the model of the Slack run (`--model`; nil: `OnboardSlack.defaultModel`).
    public var model: String?
    /// discover: the owner's Rex hosts (`--no-rex` turns it off).
    public var rex = true
    /// channel: the links or ids, as given (at least one).
    public var inputs: [String] = []
    public init(sub: Sub, slack: Bool = true, repos: Bool = true, model: String? = nil, rex: Bool = true, inputs: [String] = []) {
      self.sub = sub
      self.slack = slack
      self.repos = repos
      self.model = model
      self.rex = rex
      self.inputs = inputs
    }
  }

  public struct UsageError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
  }

  /// The help line (`slackme-bot help`).
  public static let usageLine = "status | discover [--no-slack] [--no-repos] [--model <m>] | login | channel <link-or-id>… — first-time setup, one JSON line (discover [--no-rex]: without the Rex hosts) [--data-root <dir>]"
  static let usageText = "사용법: slackme-bot onboard status | discover [--no-slack] [--no-repos] [--no-rex] [--model <모델>] | login | channel <채널 링크 또는 ID>… [--data-root <폴더>]"

  private static let modelName = JSRegex(#"^[A-Za-z0-9][A-Za-z0-9._:\[\]-]{0,99}$"#)

  /// `<sub> [options]`: options only where they belong, each at most once; anything else is a usage error. `channel`
  /// takes one or more links or ids and no option.
  public static func parse(_ args: [String]) throws(UsageError) -> Options {
    guard let first = args.first, let sub = Sub(rawValue: first) else { throw UsageError(message: usageText) }
    if sub == .channel {
      let inputs = Array(args.dropFirst())
      if let bad = inputs.first(where: { jsStartsWith($0, "--") }) {
        throw UsageError(message: "onboard channel: 알 수 없는 인자 \(jsSlice(bad, 0, 40)) · \(usageText)")
      }
      if inputs.isEmpty { throw UsageError(message: "onboard channel: 채널 링크나 ID를 하나 이상 주세요 · \(usageText)") }
      return Options(sub: .channel, inputs: inputs)
    }
    var o = Options(sub: sub)
    var seen: Set<String> = []
    var i = 1
    while i < args.count {
      let a = args[i]
      guard sub == .discover, ["--no-slack", "--no-repos", "--no-rex", "--model"].contains(a) else {
        throw UsageError(message: "onboard \(sub.rawValue): 알 수 없는 인자 \(jsSlice(a, 0, 40)) · \(usageText)")
      }
      guard seen.insert(a).inserted else { throw UsageError(message: "onboard: \(a)는 한 번만 줄 수 있어요") }
      switch a {
      case "--no-slack": o.slack = false
      case "--no-repos": o.repos = false
      case "--no-rex": o.rex = false
      default:
        guard i + 1 < args.count, modelName.test(args[i + 1]) else { throw UsageError(message: "onboard discover: --model 뒤에 모델 이름이 필요해요") }
        o.model = args[i + 1]
        i += 1
      }
      i += 1
    }
    return o
  }

  /// The line one run prints.
  public static func run(_ o: Options, _ ctx: OnboardContext) async -> JSONValue {
    switch o.sub {
    case .status: return await status(ctx)
    case .discover: return await discover(ctx, slack: o.slack, repos: o.repos, model: o.model ?? OnboardSlack.defaultModel, rex: o.rex)
    case .login: return await login(ctx)
    case .channel: return await OnboardChannel.resolve(ctx, inputs: o.inputs)
    }
  }

  static func failure(_ error: String) -> JSONValue { .object(JSObject([("ok", false), ("error", .string(error))])) }
  static func opt(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }

  // MARK: status

  /// `{"ok":true,"claude":{"path","version","user":{"loggedIn","authMethod","email"},"bot":{"loggedIn","authMethod",
  /// "token"}},"gh":{"path","loggedIn"}}`. An unknown login state reads as not logged in ("unknown" method).
  public static func status(_ ctx: OnboardContext) async -> JSONValue {
    let claude = ctx.find("claude", configured: ctx.claudeConfigured)
    let gh = ctx.find("gh")
    async let version = OnboardCLI.version(claude, ctx)
    async let user = OnboardCLI.userAuth(claude, ctx)
    async let bot = OnboardCLI.botAuth(claude, ctx)
    async let ghIn = OnboardCLI.ghLoggedIn(gh, ctx)
    let none = OnboardCLI.AuthStatus(loggedIn: false, authMethod: claude == nil ? "none" : "unknown", email: nil)
    let u = await user ?? none
    let b = await bot ?? none
    return .object(JSObject([
      ("ok", true),
      ("claude", .object(JSObject([
        ("path", opt(claude)), ("version", opt(await version)),
        ("user", .object(JSObject([("loggedIn", .bool(u.loggedIn)), ("authMethod", .string(u.authMethod)), ("email", opt(u.email))]))),
        ("bot", .object(JSObject([("loggedIn", .bool(b.loggedIn)), ("authMethod", .string(b.authMethod)), ("token", .bool(ctx.envFileHasToken()))]))),
      ]))),
      ("gh", .object(JSObject([("path", opt(gh)), ("loggedIn", .bool(await ghIn))]))),
    ]))
  }

  // MARK: login

  enum LoginText {
    static let cannotStart = "claude를 실행하지 못했어요 · 다시 해 주세요"
    static let timeout = "로그인이 시간 안에 끝나지 않았어요 · 다시 해 주세요"
    static let cancelled = "로그인을 취소했어요"
    static let failed = "로그인하지 못했어요 · 다시 해 주세요"
    static let notStored = "로그인은 끝났지만 봇의 Claude가 로그인 상태가 아니에요 · 다시 해 주세요"
  }

  /// Terminal control sequences (CSI and OSC, e.g. a hyperlink around the sign-in link) out of a progress line.
  private static let terminalCodes = JSRegex(#"\u001B\[[0-9;?]*[A-Za-z]|\u001B\][^\u0007\u001B]*(?:\u0007|\u001B\\)"#, "g")

  /// `{"ok":true,"bot":{"loggedIn":true,"authMethod":"claude.ai"}}` or `{"ok":false,"error":"…"}`. claude's own lines go to
  /// stderr as progress (the sign-in link is there when no browser opened); a signal ending it is a cancel; success is
  /// what `claude auth status` says afterwards, not the exit code.
  public static func login(_ ctx: OnboardContext) async -> JSONValue {
    guard let claude = ctx.find("claude", configured: ctx.claudeConfigured) else { return failure(OnboardSlack.Problem.claudeMissing) }
    let env = ctx.loginEnv()
    let cwd = ctx.botCwd()
    let minutes = max(1, ctx.loginTimeout.components.seconds / 60)
    ctx.progress("onboard: 봇의 Claude 로그인 — 브라우저에서 승인해 주세요 (최대 \(minutes)분)")
    let p: RunningProcess
    do {
      p = try ProcessRunner.start(ProcessSpec(claude, ["auth", "login", "--claudeai"], environment: env, cwd: cwd, timeout: ctx.loginTimeout, killGrace: .seconds(3)))
    } catch {
      return failure(LoginText.cannotStart)
    }
    p.closeStdin()  // nothing is pasted: the browser returns the sign-in to claude's localhost callback
    for await (_, line) in p.lines {
      let l = jsTrim(terminalCodes.replace(line, with: ""))
      if !l.isEmpty { ctx.progress(l) }
    }
    let r = await p.wait()
    if let s = await OnboardCLI.authStatus(claude, env: env, cwd: cwd, timeout: ctx.statusTimeout), s.loggedIn {
      return .object(JSObject([("ok", true), ("bot", .object(JSObject([("loggedIn", true), ("authMethod", .string(s.authMethod))])))]))
    }
    if r.timedOut { return failure(LoginText.timeout) }
    if r.signal != nil { return failure(LoginText.cancelled) }
    return failure(r.exitCode == 0 ? LoginText.notStored : LoginText.failed)
  }

  // MARK: discover

  /// `{"ok":true,"profile":{…}|null,"channels":[…],"repos":[…],"rex":{"available","hosts":[…]},"problems":[…]}`: always
  /// ok (each part's failure is a problem line; the other parts still come back). `rex`: the Rex part runs and its key
  /// is there (the command line asks for it unless --no-rex; a caller that does not ask gets the line without it).
  public static func discover(_ ctx: OnboardContext, slack: Bool, repos: Bool, model: String, rex: Bool = false) async -> JSONValue {
    async let s: OnboardSlack.Found = slack ? OnboardSlack.discover(ctx, model: model) : OnboardSlack.Found()
    async let r: OnboardRepos.Found = repos ? OnboardRepos.discover(ctx) : OnboardRepos.Found()
    async let x: OnboardRex.Found? = rex ? OnboardRex.discover(ctx) : nil
    let (sf, rf, xf) = await (s, r, x)
    var line = JSObject([
      ("ok", true),
      ("profile", sf.profile?.json ?? .null),
      ("channels", .array(sf.channels.map(\.json))),
      ("repos", .array(rf.repos.map(\.json))),
    ])
    if let xf { line["rex"] = xf.json }
    line["problems"] = .array((sf.problems + rf.problems).map { .string($0) })
    return .object(line)
  }
}

/// What one onboard run works with. The command builds it from the bot's paths and env; tests put stub CLIs first on
/// PATH, use a fixture HOME, no system dirs and a fixed clock.
public struct OnboardContext: Sendable {
  public var paths: Paths
  /// The bot's environment (process env + .env).
  public var env: BotEnv
  /// The owner's home (BotEnv HOME, else NSHomeDirectory()): where CLIs and repos are looked for.
  public var home: String
  /// The pack's stripEnv fragments (the connector env strips them too).
  public var stripEnv: [String]
  /// slackme-guard: the send guard of the discover run.
  public var guardBinary: String
  /// Searched after PATH and ~/.local/bin (Detect.defaultSystemDirs).
  public var systemDirs: [String]
  /// config backends.bins.claude when a config loads (none before setup).
  public var claudeConfigured: [String]
  public var clock: any Clock
  /// The owner's day boundaries (the 30-day search window).
  public var timeZone: TimeZone
  public var statusTimeout: Duration = .seconds(15)
  public var discoverTimeout: Duration = .seconds(120)
  public var loginTimeout: Duration = .seconds(300)
  /// `onboard channel`'s connector run.
  public var channelTimeout: Duration = .seconds(60)
  /// `onboard channel`'s Slack Web API session (the composition root's; tests: a stub URLProtocol).
  public var session: URLSessionBox = .default
  /// Repo scan roots (nil: OnboardRepos.roots(home:)).
  public var repoRoots: [String]?
  /// A progress line (stderr).
  public var progress: @Sendable (String) -> Void

  public init(
    paths: Paths, env: BotEnv, home: String, stripEnv: [String] = [], guardBinary: String, systemDirs: [String] = Detect.defaultSystemDirs,
    claudeConfigured: [String] = [], clock: any Clock = SystemClock(), timeZone: TimeZone = .current, repoRoots: [String]? = nil,
    progress: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    self.paths = paths
    self.env = env
    self.home = home
    self.stripEnv = stripEnv
    self.guardBinary = guardBinary
    self.systemDirs = systemDirs
    self.claudeConfigured = claudeConfigured
    self.clock = clock
    self.timeZone = timeZone
    self.repoRoots = repoRoots
    self.progress = progress
  }

  /// A CLI as `doctor` finds it (configured first, then PATH, ~/.local/bin, the system dirs, nvm, bun, volta).
  func find(_ name: String, configured: [String] = []) -> String? {
    Detect.firstExecutable(name: name, configured: configured, env: env, home: home, systemDirs: systemDirs)
  }

  /// The owner's normal login (ChildEnvs.connector: every secret stripped), the CLI's own folder first on PATH (an npm
  /// install's `#!/usr/bin/env node` finds its node), as `doctor` runs it.
  func userEnv(for executable: String) -> [String: String] {
    var e = ChildEnvs.connector(env: env, stripEnv: stripEnv)
    let rest = e["PATH"] ?? ""
    e["PATH"] = rest.isEmpty ? JSPath.dirname(executable) : "\(JSPath.dirname(executable)):\(rest)"
    return e
  }

  /// Exactly the env answering runs get (ChildEnvs.bot: CLAUDE_CONFIG_DIR under <data>/.claude-home; HOME too when a
  /// token is set, the owner's home in login mode so the keychain is reachable).
  func botEnv() -> [String: String] { ChildEnvs.bot(paths: paths, env: env) }

  /// The env of the bot's `.login` mode, the one `onboard login` stores into and checks: `botEnv()` without a token (a
  /// token in env would win over the stored login and mask the result). Without a token it IS `botEnv()`.
  func loginEnv() -> [String: String] {
    var e = env
    e["CLAUDE_CODE_OAUTH_TOKEN"] = nil
    e["ANTHROPIC_API_KEY"] = nil
    return ChildEnvs.bot(paths: paths, env: e)
  }

  /// The bot's empty working dir for tool-less runs (RoleRouter's <data>/.claude-home/empty).
  func botCwd() -> String {
    let dir = JSPath.join(paths.sandboxHome, "empty")
    try? FS.mkdirp(dir, mode: 0o700)
    return dir
  }

  /// <data>/.env itself (not the merged env) has a Claude token: CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY.
  func envFileHasToken() -> Bool {
    guard let data = FileManager.default.contents(atPath: paths.envFile) else { return false }
    var v: [String: String] = [:]
    Dotenv.populate(&v, fileText: String(decoding: data, as: UTF8.self))
    return ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"].contains { !jsTrim(v[$0] ?? "").isEmpty }
  }
}

/// The claude / gh calls onboarding makes, read the way `doctor` reads them.
enum OnboardCLI {
  struct AuthStatus: Sendable, Equatable {
    var loggedIn: Bool
    var authMethod: String
    var email: String?
  }

  static func run(_ exe: String, _ args: [String], env: [String: String], cwd: String, timeout: Duration) async -> ProcessResult? {
    guard let r = try? await ProcessRunner.run(ProcessSpec(exe, args, environment: env, cwd: cwd, timeout: timeout, killGrace: .seconds(2))), !r.timedOut
    else { return nil }
    return r
  }

  /// `claude --version`'s first line.
  static func version(_ claude: String, env: [String: String], cwd: String, timeout: Duration) async -> String? {
    guard let r = await run(claude, ["--version"], env: env, cwd: cwd, timeout: timeout), r.exitCode == 0 else { return nil }
    let line = jsTrim(jsSplit(jsTrim(r.stdoutText), "\n").first ?? "")
    return line.isEmpty ? nil : jsSlice(line, 0, 120)
  }

  /// `claude auth status --json`: its loggedIn / authMethod / email; without JSON, exit 0 = logged in, 1 = not. nil:
  /// it did not answer (timeout, could not start, another exit code without JSON).
  static func authStatus(_ claude: String, env: [String: String], cwd: String, timeout: Duration) async -> AuthStatus? {
    guard let r = await run(claude, ["auth", "status", "--json"], env: env, cwd: cwd, timeout: timeout) else { return nil }
    return parseAuthStatus(stdout: r.stdoutText, exitCode: r.exitCode)
  }

  static func parseAuthStatus(stdout: String, exitCode: Int32?) -> AuthStatus? {
    // The whole output as one JSON value (it may be pretty-printed), else its last line.
    let j = (try? JSONParser.parse(jsTrim(stdout))) ?? ClaudeResultLine.last(in: stdout)?.value
    let loggedIn: Bool
    if let b = j?["loggedIn"]?.boolValue {
      loggedIn = b
    } else if exitCode == 0 || exitCode == 1 {
      loggedIn = exitCode == 0
    } else {
      return nil
    }
    let method = j?["authMethod"]?.stringValue.flatMap { jsTrim($0).isEmpty ? nil : jsSlice(jsTrim($0), 0, 40) }
    let email = j?["email"]?.stringValue.flatMap { jsTrim($0).isEmpty ? nil : jsSlice(jsTrim($0), 0, 200) }
    return AuthStatus(loggedIn: loggedIn, authMethod: method ?? (loggedIn ? "unknown" : "none"), email: email)
  }

  /// `gh auth status --hostname github.com` exits 0.
  static func ghLoggedIn(_ gh: String, env: [String: String], cwd: String, timeout: Duration) async -> Bool {
    await run(gh, ["auth", "status", "--hostname", "github.com"], env: env, cwd: cwd, timeout: timeout)?.exitCode == 0
  }

  // status's four checks, each nil / false without its CLI.
  static func version(_ claude: String?, _ ctx: OnboardContext) async -> String? {
    guard let claude else { return nil }
    return await version(claude, env: ctx.userEnv(for: claude), cwd: ctx.home, timeout: ctx.statusTimeout)
  }

  /// The owner's own login: the connector env (no token, their HOME).
  static func userAuth(_ claude: String?, _ ctx: OnboardContext) async -> AuthStatus? {
    guard let claude else { return nil }
    return await authStatus(claude, env: ctx.userEnv(for: claude), cwd: ctx.home, timeout: ctx.statusTimeout)
  }

  /// The bot's: the sandbox env answering runs get, in their empty dir.
  static func botAuth(_ claude: String?, _ ctx: OnboardContext) async -> AuthStatus? {
    guard let claude else { return nil }
    return await authStatus(claude, env: ctx.botEnv(), cwd: ctx.botCwd(), timeout: ctx.statusTimeout)
  }

  static func ghLoggedIn(_ gh: String?, _ ctx: OnboardContext) async -> Bool {
    guard let gh else { return false }
    return await ghLoggedIn(gh, env: ctx.userEnv(for: gh), cwd: ctx.home, timeout: ctx.statusTimeout)
  }

  /// The bot has no Claude: `claude auth status --json` with the sandbox env answering runs get says `"loggedIn":
  /// false`. Only its own JSON counts (a timeout, a crash or other output is not "missing"). PollLoop asks this at boot
  /// and every tick until it is fixed, when there is no token.
  static func botLoginMissing(claude: String, paths: Paths, env: BotEnv, timeout: Duration = .seconds(15)) async -> Bool {
    let cwd = JSPath.join(paths.sandboxHome, "empty")
    try? FS.mkdirp(cwd, mode: 0o700)
    guard let r = await run(claude, ["auth", "status", "--json"], env: ChildEnvs.bot(paths: paths, env: env), cwd: cwd, timeout: timeout) else { return false }
    let j = (try? JSONParser.parse(jsTrim(r.stdoutText))) ?? ClaudeResultLine.last(in: r.stdoutText)?.value
    return j?["loggedIn"]?.boolValue == false
  }
}
