import SlackMeKit

// review.ts exec / must: the review's own children (gh, git) through ProcessRunner, in E's child registry (so
// killChildren() stops them and nothing else of the bot's). Env: the connector env (PLAN §4(b): every gh/git child gets
// it; TS passed process.env).

public struct ExecOut: Sendable, Equatable {
  /// `code ?? -1`
  public var code: Int32
  public var stdout: String
  public var stderr: String
}

public struct ReviewExec: Sendable {
  public let ctx: ReviewContext

  public init(ctx: ReviewContext) { self.ctx = ctx }

  /// exec: never throws for a non-zero exit; a child that cannot start throws "`cmd` 실행 실패: spawn cmd ENOENT".
  public func exec(
    _ cmd: String, _ args: [String], cwd: String? = nil, env: [String: String]? = nil, input: String = "", timeoutMs: Int? = nil,
    maxBytes: Int = 64 << 20
  ) async throws -> ExecOut {
    let spec = ProcessSpec(
      cmd, args, environment: env ?? ctx.connectorEnv(), cwd: cwd, stdin: Array(input.utf8), timeout: timeoutMs.map { .milliseconds($0) },
      stdoutLimit: maxBytes, registry: ctx.children)
    do {
      let r = try await ProcessRunner.run(spec)
      return ExecOut(code: r.codeOrMinusOne, stdout: r.stdoutText, stderr: r.stderrText)
    } catch {
      throw BotError("\(cmd) 실행 실패: \(jsMessage(error))")
    }
  }

  /// must: stdout, or "`cmd a b c` → code: stderr|stdout" (trimmed, 300 chars).
  public func must(
    _ cmd: String, _ args: [String], cwd: String? = nil, input: String = "", timeoutMs: Int? = nil, maxBytes: Int = 64 << 20
  ) async throws -> String {
    let r = try await exec(cmd, args, cwd: cwd, input: input, timeoutMs: timeoutMs, maxBytes: maxBytes)
    if r.code != 0 {
      let why = jsSlice(jsTrim(r.stderr.isEmpty ? r.stdout : r.stderr), 0, 300)
      throw BotError("\(cmd) \(args.prefix(3).joined(separator: " ")) → \(r.code): \(why)")
    }
    return r.stdout
  }
}
