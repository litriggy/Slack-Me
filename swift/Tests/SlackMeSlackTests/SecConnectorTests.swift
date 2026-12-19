// Wave-2 security fixes for the connector canary and the version gate (REVIEW-W2 L1, L2), end to end: a stub claude
// that runs the --settings hook like Claude Code (HookingClaude), the real slackme-guard, temp data roots only.
import Darwin
import Foundation
import SlackMeGuards
import SlackMeSlack
import SlackMeTesting
import Testing

private func sq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

private func realPath(_ p: String) -> String? {
  guard let r = realpath(p, nil) else { return nil }
  defer { free(r) }
  return String(cString: r)
}

@Suite("connector: wave-2 security", .serialized)
struct SecConnectorTests {
  // L2
  @Test("a live post starts exactly the claude the gate checked: `claude` re-pointed between the check and the post never runs")
  func checkedFileRuns() async throws {
    let bin = try #require(SlackTest.guardBinary, "slackme-guard must be built next to the tests")
    let root = try TempDataRoot()
    let checked = try StubCLI()
    let other = try StubCLI()
    let hc = try HookingClaude()
    let links = try TempDataRoot.makeTempDir("slackme-links-")
    defer {
      root.remove()
      checked.remove()
      other.remove()
      hc.remove()
      FS.rm(links, recursive: true)
    }
    try hc.version("2.1.346 (Claude Code)")
    // `claude` on the runs' PATH is a symlink, as an installer leaves it. While the canary runs, an update re-points it.
    let link = JSPath.join(links, "claude")
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: JSPath.join(checked.binDir, "claude"))
    let update = "if [ \"${SEND_GUARD_VERIFY-}\" = \"1\" ]; then ln -sfn \(sq(JSPath.join(other.binDir, "claude"))) \(sq(link)); fi\n"
    try checked.install("claude", extraScript: update + hc.script)
    let unguarded = SlackTest.result(SlackTest.link("C0FAKECHAN1", "1700000000.000999", thread: "1700000000.000100"))
    try other.install("claude", responses: [StubResponse(stdout: unguarded + "\n")])

    let setup = ConnectorSetup(
      paths: root.paths, env: root.env(["PATH": "\(links):/usr/bin:/bin:/usr/sbin:/sbin"]), cfg: try root.config(), guardBinary: bin, home: "/home/fake")
    let canary = ConnectorCanary(setup: setup, nonce: { "fakefakefakefake" })
    try hc.event(channel: ConnectorCanary.channel, threadTs: ConnectorCanary.threadTs, message: ConnectorCanary.text(nonce: "fakefakefakefake"), canary: true)
    let gate = ClaudeVersionGate(stateDir: root.paths.stateDir, versionText: { await setup.claudeVersionText() }, canary: canary)
    let poster = ConnectorPoster(setup: setup, gate: gate)
    let sealed = try Outbox(stateDir: root.paths.stateDir).seal(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", text: "the decided text")
    try hc.event(channel: "C0FAKECHAN1", threadTs: "1700000000.000100", message: "the decided text")
    try hc.sent(SlackTest.link("C0FAKECHAN1", "1700000000.000200", thread: "1700000000.000100"))

    #expect(try await poster.post(sealed, verifyOnly: false) == "1700000000.000200")
    #expect(realPath(link) == realPath(JSPath.join(other.binDir, "claude")), "the update did land between the check and the post")
    #expect(other.calls("claude").isEmpty, "the re-pointed claude never ran (it would have posted unguarded)")
    let runs = checked.calls("claude").filter { $0.arguments.first == "-p" }
    #expect(runs.map { $0.environment["SEND_GUARD_VERIFY"] == "1" } == [true, false], "the canary and the live post: the checked file both times")
    // The next check looks at the file `claude` names now; this one does not even report a version: nothing goes out.
    let verdict = await gate.verify()
    #expect(verdict.executable == realPath(link) && verdict.problem == "claude 버전을 읽지 못함 (가드 canary 확인 불가)")
  }

  // L1
  @Test("canary: a fresh scratch root per run (removed after), a nonce'd text; a stale MATCH that cannot be removed does not pass it")
  func freshRootAndNonce() async throws {
    let bin = try #require(SlackTest.guardBinary)
    let hc = try HookingClaude()
    let r = try ConnectorRig(guardBinary: bin, extraScript: hc.script)
    defer {
      chmod(JSPath.join(r.root.paths.state("guard-canary"), "state"), 0o700)
      r.remove()
      hc.remove()
    }
    try hc.version("2.1.346 (Claude Code)")
    try hc.skipHooks()  // a claude that ignores hooks: only a stale log line could make this pass
    // Left over from an earlier canary (the old shared layout): a MATCH of the right length that cannot be deleted.
    let old = JSPath.join(r.root.paths.state("guard-canary"), "state")
    try FS.mkdirp(old)
    let stale = [jsLength(ConnectorCanary.text), jsLength(ConnectorCanary.text(nonce: "0000000000000000"))].map { "2026-01-01T00:00:00.000Z MATCH len=\($0)\n" }
    try FS.writeFile(JSPath.join(old, "guard-verify.log"), stale.joined())
    chmod(old, 0o500)
    let nonces = ["aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb"]
    let next = NonceList(nonces)
    let canary = ConnectorCanary(setup: r.setup, nonce: { next.take() })
    let exe = try #require(canary.resolve())
    #expect(await canary.run(executable: exe) == "claude가 send-guard 훅을 실행하지 않음 (guard-verify.log에 기록 없음)")
    // Each run asked for its own text, and left no scratch root behind.
    try hc.event(channel: ConnectorCanary.channel, threadTs: ConnectorCanary.threadTs, message: ConnectorCanary.text(nonce: nonces[1]), canary: true)
    chmod(old, 0o700)
    FS.rm(JSPath.join(old, "guard-verify.log"))
    try FileManager.default.removeItem(atPath: JSPath.join(hc.dir, "skip-hook"))
    #expect(await canary.run(executable: exe) == nil, "a hook-honouring claude sending this run's text passes")
    let prompts = r.calls.filter { $0.arguments.first == "-p" }.map(\.stdinText)
    #expect(prompts.count == 2 && prompts[0].contains("canary \(nonces[0])") && prompts[1].contains("canary \(nonces[1])"))
    let left = (try? FS.readdir(r.root.paths.state("guard-canary"))) ?? []
    #expect(!left.contains { $0.hasPrefix("run-") }, "the run roots are removed: \(left)")
    // A model sending an earlier run's text (a replay) is a MISMATCH.
    try hc.event(channel: ConnectorCanary.channel, threadTs: ConnectorCanary.threadTs, message: ConnectorCanary.text(nonce: nonces[0]), canary: true)
    let third = ConnectorCanary(setup: r.setup, nonce: { "cccccccccccccccc" })
    #expect(await third.run(executable: exe) == "send-guard가 실행됐지만 canary 텍스트가 맞지 않음")
  }

  // L1
  @Test("canary: one at a time per data root — a run waits for the lock another gate or process holds, and gives up after its wait")
  func oneAtATime() async throws {
    let bin = try #require(SlackTest.guardBinary)
    let hc = try HookingClaude()
    let r = try ConnectorRig(guardBinary: bin, extraScript: hc.script)
    defer {
      r.remove()
      hc.remove()
    }
    try hc.version("2.1.346 (Claude Code)")
    try hc.event(channel: ConnectorCanary.channel, threadTs: ConnectorCanary.threadTs, message: ConnectorCanary.text(nonce: "dddddddddddddddd"), canary: true)
    try FS.mkdirp(r.root.paths.stateDir)
    let fd = open(r.root.paths.state("guard-canary.lock"), O_RDWR | O_CREAT, 0o600)
    defer { close(fd) }
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0, "another process's canary holds the lock")
    let canary = ConnectorCanary(setup: r.setup, nonce: { "dddddddddddddddd" }, lockWait: .milliseconds(300))
    let exe = try #require(canary.resolve())
    #expect(await canary.run(executable: exe) == "다른 canary가 끝나지 않음 (state/guard-canary.lock)")
    #expect(r.calls.filter { $0.arguments.first == "-p" }.isEmpty, "no claude run while another canary runs")
    // Released while this one waits: it goes ahead.
    let waiting = Task { await ConnectorCanary(setup: r.setup, nonce: { "dddddddddddddddd" }, lockWait: .seconds(30)).run(executable: exe) }
    try await Task.sleep(for: .milliseconds(300))
    flock(fd, LOCK_UN)
    #expect(await waiting.value == nil)
  }
}

/// Nonces handed out in order.
private final class NonceList: @unchecked Sendable {
  private let lock = NSLock()
  private var list: [String]
  init(_ l: [String]) { list = l }
  func take() -> String { lock.withLock { list.isEmpty ? "zzzzzzzzzzzzzzzz" : list.removeFirst() } }
}
