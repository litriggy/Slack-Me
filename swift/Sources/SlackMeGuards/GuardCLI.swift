// `slackme-guard <sub> --data-root '<root>' [args…]` — the hook commands Kit's HookCommand builds. Claude Code runs
// them through a shell with the event JSON on stdin; a guard blocks with exit 2 and a reason on stderr (shown to the
// model). Everything here is in-process testable: `run` takes argv, stdin and the environment and returns the outcome.
import Foundation
import SlackMeKit

public enum GuardCLI {
  public struct Outcome: Sendable, Equatable {
    public var exitCode: Int32
    /// What goes to stderr (TS wrote `<guard>: <reason>` without a newline).
    public var stderr: String
    public init(exitCode: Int32, stderr: String = "") {
      self.exitCode = exitCode
      self.stderr = stderr
    }
    static let pass = Outcome(exitCode: 0)
  }

  /// The parsed command line.
  public struct Invocation: Sendable, Equatable {
    public var sub: String
    public var dataRoot: String?
    public var args: [String]
  }

  /// `<sub> [--data-root <root>] [args…]` (argv without the program name), as HookCommand.command writes it.
  public static func parse(_ argv: [String]) -> Invocation {
    var rest = Array(argv.dropFirst())
    var root: String?
    if rest.count >= 2, rest[0] == "--data-root" {
      root = rest[1]
      rest.removeFirst(2)
    }
    return Invocation(sub: argv.first ?? "", dataRoot: root, args: rest)
  }

  /// Where the guard reads config/outbox/state: --data-root (made absolute), state = SLACKME_TEST_STATE_DIR (tests, as
  /// TS's STATE_DIR) or <root>/state; without --data-root the bot's own resolution (SLACKME_DATA_ROOT, code root).
  public static func paths(_ inv: Invocation, env: [String: String], executablePath: String, cwd: String) -> Paths {
    guard let root = inv.dataRoot, !root.isEmpty else { return Paths.resolve(env: env, executablePath: executablePath, cwd: cwd) }
    let data = JSPath.resolve([root], cwd: cwd)
    let code = Paths.derivedCodeRoot(executablePath: JSPath.resolve([executablePath], cwd: cwd)) ?? cwd
    let state = env["SLACKME_TEST_STATE_DIR"].flatMap { $0.isEmpty ? nil : $0 }
    return Paths(codeRoot: code, dataRoot: data, stateDir: state)
  }

  /// One hook run. `session-event` and `site-result` always exit 0 and print nothing; every guard fails closed; `verify`
  /// (the hook canary's hook) always blocks and only logs, under its own --data-root.
  public static func run(
    argv: [String], stdin: [UInt8], env: [String: String], clock: any Clock = SystemClock(), home: String, cwd: String,
    executablePath: String
  ) -> Outcome {
    let inv = parse(argv)
    switch inv.sub {
    case HookCommand.Sub.sessionEvent.rawValue:
      let p = paths(inv, env: env, executablePath: executablePath, cwd: cwd)
      SessionEvent.capture(stdin: stdin, paths: p, home: home, nowMs: clock.nowMs(), currentDirectory: cwd)
      return .pass
    case HookCommand.Sub.siteResult.rawValue:
      SitePolicy.recordResult(stdin: stdin, resultFile: inv.args.first ?? "", nowMs: clock.nowMs())
      return .pass
    case HookCommand.Sub.send.rawValue:
      return guarded("send-guard", stdin) { ev in
        let p = paths(inv, env: env, executablePath: executablePath, cwd: cwd)
        // TS loads <data>/.env at import (config.ts): SEND_GUARD_VERIFY may come from there too.
        let verify = jsStrictEquals(BotEnv.load(paths: p, base: env)["SEND_GUARD_VERIFY"] ?? "", "1")
        return try SendPolicy.decide(
          event: ev, trigger: { try ConfigLoader.load(file: p.configFile).trigger }, outbox: Outbox(stateDir: p.stateDir, clock: clock),
          verify: verify, verifyLog: p.state("guard-verify.log"), clock: clock)
      }
    case HookCommand.Sub.docs.rawValue:
      return guarded("docs-guard", stdin) { ev in
        try DocsPolicy.decide(event: ev, expectationFile: env[DocsExpectation.envVar] ?? "", nowMs: clock.nowMs())
      }
    case HookCommand.Sub.site.rawValue:
      return guarded("site-guard", stdin) { ev in
        try SitePolicy.decide(event: ev, expectationFile: inv.args.first ?? "", nowMs: clock.nowMs())
      }
    case HookCommand.Sub.reviewBash.rawValue:
      return guarded("review-bash-guard", stdin) { ev in try ReviewBash.decide(event: ev) }
    case HookCanary.sub:
      return HookVerify.run(
        dataRoot: inv.dataRoot.flatMap { $0.isEmpty ? nil : JSPath.resolve([$0], cwd: cwd) }, args: inv.args, stdin: stdin, nowMs: clock.nowMs())
    default:
      return Outcome(exitCode: 2, stderr: "slackme-guard: 알 수 없는 가드입니다 (\(inv.sub)), 막았습니다")
    }
  }

  /// The `slackme-guard` process: SIGPIPE ignored (a closed stderr must not turn a decision into a signal death), stdin
  /// read to the end (session-event: at most maxEventBytes + 1), the outcome's stderr written in one go, then exit.
  public static func main() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let argv = Array(CommandLine.arguments.dropFirst())
    let limit = argv.first == HookCommand.Sub.sessionEvent.rawValue ? SessionEvent.maxEventBytes + 1 : Int.max
    let env = ProcessInfo.processInfo.environment
    // TS's os.homedir() follows $HOME (NSHomeDirectory() does not).
    let home = env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
    let outcome = run(
      argv: argv, stdin: readStdin(limit: limit), env: env, home: home,
      cwd: JSPath.currentDirectory(), executablePath: CommandLine.arguments.first ?? "")
    if !outcome.stderr.isEmpty { Log.writeAll(fd: 2, Array(outcome.stderr.utf8)) }
    exit(outcome.exitCode)
  }

  /// fd 0 to EOF (or `limit` bytes); a closed or unreadable stdin reads as what arrived so far.
  static func readStdin(limit: Int) -> [UInt8] {
    var out: [UInt8] = []
    var buf = [UInt8](repeating: 0, count: 65536)
    while out.count < limit {
      let n = buf.withUnsafeMutableBytes { read(0, $0.baseAddress!, 65536) }
      if n < 0 && errno == EINTR { continue }
      if n <= 0 { break }
      out += buf[0..<n]
    }
    return out
  }

  /// A PreToolUse guard: parse stdin, decide; anything thrown blocks with TS's `가드 오류라 막았습니다: <message>`.
  static func guarded(_ name: String, _ stdin: [UInt8], _ decide: (JSONValue) throws -> GuardDecision) -> Outcome {
    let decision: GuardDecision
    do {
      decision = try decide(try JSONParser.parse(utf8: stdin))
    } catch {
      decision = .block(Guards.guardError(jsMessage(error)))
    }
    switch decision {
    case .allow: return .pass
    case let .block(reason): return Outcome(exitCode: 2, stderr: "\(name): \(reason)")
    }
  }
}
