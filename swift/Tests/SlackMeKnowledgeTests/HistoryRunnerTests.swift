// The production git/gh runner of the history export, against a stub `git` script first on the child's PATH (never the
// real git or gh).
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

@Suite("history runner")
struct HistoryRunnerTests {
  @Test("ProcessHistoryRunner: the connector env (Slack secrets stripped), stdout, execFile's failure text, ENOENT")
  func runner() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-bin-")
    defer { FS.rm(dir, recursive: true) }
    try FS.writeFile(
      JSPath.join(dir, "git"),
      "#!/bin/sh\nif [ \"$1\" = fail ]; then echo 'fatal: not a git repository' >&2; exit 128; fi\nprintf '%s|%s|%s' \"$1\" \"${SLACK_BOT_TOKEN:-none}\" \"${GH_TOKEN:-none}\"\n",
      mode: 0o755)
    let env = BotEnv(["PATH": "\(dir):/usr/bin:/bin", "SLACK_BOT_TOKEN": "xoxb-FAKE-0000000000", "GH_TOKEN": "FAKEghtoken", "PRIVATE_TERMS": "zz"])
    let r = ProcessHistoryRunner(env: env)
    #expect(try await r.run("git", ["ok"], timeoutMs: nil) == "ok|none|FAKEghtoken")
    do {
      _ = try await r.run("git", ["fail", "x y"], timeoutMs: 5000)
      Issue.record("expected a failure")
    } catch {
      #expect(jsMessage(error) == "Command failed: git fail x y\nfatal: not a git repository\n")
    }
    do {
      _ = try await r.run("nope-FAKE", [], timeoutMs: nil)
      Issue.record("expected ENOENT")
    } catch {
      #expect(jsMessage(error) == "spawn nope-FAKE ENOENT")
    }
  }
}
