// SEAMS L5 / plan §4: the claude version gate and its canary state (state/guard-canary.json), and the self-check's
// canary step. The canary itself is faked here (SlackMeSlackTests runs the real one against a stub claude).
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing
import os

private let NOW = 1_768_446_245_678

/// A canary that counts its runs and answers what it is told (optionally slowly).
private final class FakeCanary: GuardCanary, Sendable {
  private let state = OSAllocatedUnfairLock<(runs: Int, answer: String?)>(initialState: (0, nil))
  let delay: Duration
  init(answer: String? = nil, delay: Duration = .zero) {
    self.delay = delay
    state.withLock { $0.answer = answer }
  }
  var runs: Int { state.withLock { $0.runs } }
  func answer(_ a: String?) { state.withLock { $0.answer = a } }
  func run() async -> String? {
    if delay > .zero { try? await Task.sleep(for: delay) }
    return state.withLock { s in
      s.runs += 1
      return s.answer
    }
  }
}

/// A `claude --version` the test can change.
private final class Version: Sendable {
  private let v = OSAllocatedUnfairLock<String?>(initialState: "2.1.346 (Claude Code)")
  func set(_ s: String?) { v.withLock { $0 = s } }
  var text: @Sendable () async -> String? { { self.v.withLock { $0 } } }
}

@Suite("version gate")
struct GateTests {
  @Test("a new claude version runs the canary once; a pass is recorded and later posts go through without a run")
  func passRecorded() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-gate-")
    defer { FS.rm(dir, recursive: true) }
    let canary = FakeCanary()
    let version = Version()
    let gate = ClaudeVersionGate(stateDir: dir, clock: FakeClock(NOW), versionText: version.text, canary: canary)
    #expect(await gate.check() == nil)
    #expect(await gate.check() == nil)
    #expect(canary.runs == 1)
    #expect(try FS.readText(GuardCanaryState.file(stateDir: dir)) == "{\n  \"version\": \"2.1.346\",\n  \"passedAt\": 1768446245678\n}")
    #expect(GuardCanaryState(stateDir: dir).passedVersion == "2.1.346")
    // claude updated underneath the running bot: the canary runs again before the next live post.
    version.set("2.1.400 (Claude Code)")
    #expect(await gate.check() == nil)
    #expect(canary.runs == 2)
    #expect(GuardCanaryState(stateDir: dir).passedVersion == "2.1.400")
  }

  @Test("a failed canary withholds posts and is retried only after 30 minutes")
  func failureWithholds() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-gate-")
    defer { FS.rm(dir, recursive: true) }
    let canary = FakeCanary(answer: "claude가 send-guard 훅을 실행하지 않음")
    let clock = FakeClock(NOW)
    let gate = ClaudeVersionGate(stateDir: dir, clock: clock, versionText: Version().text, canary: canary)
    #expect(await gate.check() == "claude 2.1.346: 가드 canary 실패 (claude가 send-guard 훅을 실행하지 않음)")
    #expect(await gate.check() == "claude 2.1.346: 가드 canary 실패 (30분 뒤 다시 시도)")
    #expect(canary.runs == 1)
    clock.advance(ClaudeVersionGate.retryAfterMs)
    canary.answer(nil)
    #expect(await gate.check() == nil)
    #expect(canary.runs == 2)
    #expect(GuardCanaryState(stateDir: dir).passedVersion == "2.1.346")
  }

  @Test("unreadable or too old claude, or no canary for a new version: withheld without a run")
  func withheldWithoutRun() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-gate-")
    defer { FS.rm(dir, recursive: true) }
    let canary = FakeCanary()
    let version = Version()
    let gate = ClaudeVersionGate(stateDir: dir, clock: FakeClock(NOW), versionText: version.text, canary: canary)
    version.set(nil)
    #expect(await gate.check() == "claude 버전을 읽지 못함 (가드 canary 확인 불가)")
    version.set("2.1.294")
    #expect(await gate.check() == "claude 2.1.294는 가드의 onFailure:block을 모름 (2.1.295 이상 필요)")
    #expect(canary.runs == 0)
    let noCanary = ClaudeVersionGate(stateDir: dir, clock: FakeClock(NOW), versionText: Version().text, canary: nil)
    #expect(await noCanary.check() == "claude 2.1.346: 가드 canary를 아직 통과하지 않음 (마지막 통과: 없음)")
    try GuardCanaryState(stateDir: dir).recordPass(version: "2.1.346", atMs: NOW)
    #expect(await noCanary.check() == nil, "an already-passed version posts without a canary")
  }

  @Test("concurrent posts share one canary run")
  func sharedRun() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-gate-")
    defer { FS.rm(dir, recursive: true) }
    let canary = FakeCanary(delay: .milliseconds(200))
    let gate = ClaudeVersionGate(stateDir: dir, clock: FakeClock(NOW), versionText: Version().text, canary: canary)
    let results = await withTaskGroup(of: String?.self) { g in
      for _ in 0..<6 { g.addTask { await gate.check() } }
      var out: [String?] = []
      for await r in g { out.append(r) }
      return out
    }
    #expect(results.count == 6 && results.allSatisfy { $0 == nil })
    #expect(canary.runs == 1)
  }

  @Test("the boot self-check runs the canary only when every other check passed")
  func selfCheckCanary() async throws {
    let bin = try #require(GuardTest.binary, "slackme-guard must be built next to the tests")
    let root = try TempDataRoot()
    defer { root.remove() }
    let canary = FakeCanary(answer: "MATCH 없음")
    let gate = ClaudeVersionGate(stateDir: root.paths.stateDir, clock: FakeClock(NOW), versionText: Version().text, canary: canary)
    let ok = GuardSelfChecker(paths: root.paths, env: root.env(), guardBinary: bin, versionText: Version().text, gate: gate)
    #expect(await ok.problems() == ["claude 2.1.346: 가드 canary 실패 (MATCH 없음)"])
    #expect(canary.runs == 1)
    let old = GuardSelfChecker(paths: root.paths, env: root.env(), guardBinary: bin, versionText: { "2.1.200" }, gate: gate)
    #expect(await old.problems().count == 1)
    #expect(canary.runs == 1, "no canary while another check failed")
  }
}
