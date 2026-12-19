// Wave 2: the shipped slackme-bot itself (main.swift → Commands+C → BotAssembly → PollLoop), run in the e2e sandbox —
// a temp data root named with --data-root, SLACKME_CODE_ROOT = the staged code root (the fake pack, never an install's),
// stub claude/gh first on PATH, the built slackme-guard beside it. It boots (canary included), holds state/poll.pid,
// and on SIGTERM (what the TS bot's takeover sends on a rollback, and the app on quit) exits 0 and lets poll.pid go.
import Darwin
import Foundation
@testable import SlackMeCore
import SlackMeKit
import SlackMeTesting
import Testing

@Suite("e2e: the built binary", .serialized)
@BotActor
struct BinaryTests {
  @Test("slackme-bot run --data-root boots in the sandbox, holds poll.pid, exits 0 on SIGTERM and releases it")
  func runAndStop() async throws {
    let bot = try #require(LaunchTests.builtBot, "slackme-bot is not built (swift build first)")
    let w = try E2EWorld(shadow: true)
    defer { Task { await w.teardown() } }
    let env = [
      "PATH": w.stub.path(), "HOME": w.home, "LANG": "en_US.UTF-8", "SLACKME_CODE_ROOT": E2EStage.codeRoot,
      "SLACKME_TEST_STATE_DIR": w.root.paths.stateDir,
    ]
    let cwd = JSPath.join(w.root.base, "cwd")
    try FS.mkdirp(cwd)
    let p = try ProcessRunner.start(ProcessSpec(bot, ["run", "--data-root", w.root.paths.dataRoot], environment: env, cwd: cwd, registry: nil))
    var lines: [String] = []
    let booted = Task { @BotActor () -> [String] in
      var seen: [String] = []
      for await (fd, line) in p.lines {
        if fd == 1 { seen.append(line) }
        if line.contains("[boot] SlackMe 봇 시작") { break }
      }
      return seen
    }
    let timeout = Task {
      try? await Task.sleep(for: .seconds(60))
      booted.cancel()
    }
    lines = await booted.value
    timeout.cancel()
    let boot = lines.first { $0.contains("[boot] SlackMe 봇 시작") } ?? ""
    #expect(boot.contains("SHADOW 모드(게시 안 함)") && !boot.contains("가드 점검 실패") && !boot.contains("팩 문제"), "\(lines.suffix(8))")
    let pidFile = TakeOver.pidFile(stateDir: w.root.paths.stateDir)
    #expect((try? FS.readText(pidFile)).map(jsTrim) == String(p.pid), "poll.pid names the running bot")
    kill(p.pid, SIGTERM)
    let r = await p.wait()
    #expect(r.exitCode == 0 && r.signal == nil, "a clean exit on SIGTERM: exit \(String(describing: r.exitCode)) signal \(String(describing: r.signal)); stderr \(jsSlice(r.stderrText, -600))")
    #expect(!FS.exists(pidFile), "poll.pid released on the way out")
  }
}
