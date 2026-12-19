// Shared helpers for the guard tests: the built slackme-guard binary, running a hook command the way Claude Code
// does (a shell, the event JSON on stdin, the env it really gets), and event builders.
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing

enum GuardTest {
  /// The slackme-guard `swift test` built next to this test bundle (never argv[0]); nil when it is not there.
  static var binary: String? {
    TestProducts.executable("slackme-guard")
  }

  /// What a hook run did.
  struct Run: Sendable {
    var code: Int32
    var stdout: String
    var stderr: String
  }

  /// `/bin/sh -c <command>` with `stdin` (Claude Code runs hooks this way). -1: killed / timed out.
  static func sh(_ command: String, stdin: String, env: [String: String]) async throws -> Run {
    let r = try await ProcessRunner.run(ProcessSpec("/bin/sh", ["-c", command], environment: env, stdin: Array(stdin.utf8), timeout: .seconds(30)))
    return Run(code: r.codeOrMinusOne, stdout: r.stdoutText, stderr: r.stderrText)
  }

  static func sh(_ command: String, event: JSONValue, env: [String: String]) async throws -> Run {
    try await sh(command, stdin: JSONWriter.stringify(event), env: env)
  }

  /// A Slack tool call event.
  static func slack(_ tool: String, _ input: JSONValue = [:]) -> JSONValue {
    ["tool_name": .string("mcp__claude_ai_Slack__" + tool), "tool_input": input]
  }

  /// slack_send_message with these fields.
  static func send(_ input: JSONValue) -> JSONValue { slack("slack_send_message", input) }

  /// In-process: one `slackme-guard` run (no binary needed).
  static func cli(_ argv: [String], _ stdin: String, env: [String: String], clock: any Clock = SystemClock(), home: String = "/home/fake") -> GuardCLI.Outcome {
    GuardCLI.run(argv: argv, stdin: Array(stdin.utf8), env: env, clock: clock, home: home, cwd: "/", executablePath: "/nonexistent/slackme-guard")
  }

  static func cli(_ argv: [String], event: JSONValue, env: [String: String], clock: any Clock = SystemClock()) -> GuardCLI.Outcome {
    cli(argv, JSONWriter.stringify(event), env: env, clock: clock)
  }
}
