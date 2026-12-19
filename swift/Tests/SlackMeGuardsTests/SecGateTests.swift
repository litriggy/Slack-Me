// Wave-2 security fix L2 (REVIEW-W2) for the version gate itself: when the canary knows the claude as a file, the gate
// resolves that file once, reads the version from exactly it, runs the canary with it and hands it out for the post to
// start; check() stays verify().problem. The canary and the file are fakes here (SlackMeSlackTests runs the real ones).
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing
import os

private let NOW = 1_768_446_245_678

/// A canary that also names its claude as a file, recording what it was asked.
private final class FileCanary: GuardCanary, ClaudeExecutable, Sendable {
  private let state = OSAllocatedUnfairLock<(file: String?, version: String?, versionAsked: [String], ran: [String])>(
    initialState: ("/fake/claude/versions/2.1.346/claude", "2.1.346 (Claude Code)", [], []))
  func set(file: String?, version: String?) { state.withLock { $0.file = file; $0.version = version } }
  var versionAsked: [String] { state.withLock { $0.versionAsked } }
  var ran: [String] { state.withLock { $0.ran } }
  func resolve() -> String? { state.withLock { $0.file } }
  func versionText(executable: String) async -> String? {
    state.withLock {
      $0.versionAsked.append(executable)
      return $0.version
    }
  }
  func run() async -> String? {
    state.withLock { $0.ran.append("(by name)") }
    return nil
  }
  func run(executable: String) async -> String? {
    state.withLock { $0.ran.append(executable) }
    return nil
  }
}

@Suite("version gate: wave-2 security")
struct SecGateTests {
  @Test("verify: the file is resolved once, its own --version read, the canary run with it, and handed out; check() is verify().problem")
  func handsOutTheCheckedFile() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-gate-")
    defer { FS.rm(dir, recursive: true) }
    let c = FileCanary()
    let byName = OSAllocatedUnfairLock(initialState: 0)
    let gate = ClaudeVersionGate(stateDir: dir, clock: FakeClock(NOW), versionText: { byName.withLock { $0 += 1 }; return "9.9.9" }, canary: c)
    let v = await gate.verify()
    #expect(v == ClaudeVersionGate.Verdict(executable: "/fake/claude/versions/2.1.346/claude", problem: nil))
    #expect(c.versionAsked == ["/fake/claude/versions/2.1.346/claude"] && c.ran == ["/fake/claude/versions/2.1.346/claude"])
    #expect(byName.withLock { $0 } == 0, "never `claude --version` by name when the file is known")
    #expect(GuardCanaryState(stateDir: dir).passedVersion == "2.1.346")
    // The file moved on (an update): the next verify resolves the new one; a version that passed already needs no run.
    c.set(file: "/fake/claude/versions/2.1.346-b/claude", version: "2.1.346 (Claude Code)")
    #expect(await gate.verify().executable == "/fake/claude/versions/2.1.346-b/claude")
    #expect(c.ran.count == 1)
    #expect(await gate.check() == nil)
  }

  @Test("verify: no claude file → withheld without a run; an unreadable or too old version → withheld, the file still named")
  func refusals() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-gate-")
    defer { FS.rm(dir, recursive: true) }
    let c = FileCanary()
    let gate = ClaudeVersionGate(stateDir: dir, clock: FakeClock(NOW), versionText: { "2.1.346" }, canary: c)
    c.set(file: nil, version: "2.1.346 (Claude Code)")
    #expect(await gate.verify() == ClaudeVersionGate.Verdict(executable: nil, problem: "claude 실행 파일을 찾지 못함 (가드 canary 확인 불가)"))
    #expect(await gate.check() == "claude 실행 파일을 찾지 못함 (가드 canary 확인 불가)")
    c.set(file: "/fake/claude", version: nil)
    #expect(await gate.verify() == ClaudeVersionGate.Verdict(executable: "/fake/claude", problem: "claude 버전을 읽지 못함 (가드 canary 확인 불가)"))
    c.set(file: "/fake/claude", version: "2.1.200")
    #expect(await gate.verify().problem == "claude 2.1.200는 가드의 onFailure:block을 모름 (2.1.295 이상 필요)")
    #expect(c.ran.isEmpty)
  }

  @Test("a canary that does not know its claude as a file: the gate checks by name and hands out no file")
  func byNameOnly() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-gate-")
    defer { FS.rm(dir, recursive: true) }
    struct NameCanary: GuardCanary { func run() async -> String? { nil } }
    let gate = ClaudeVersionGate(stateDir: dir, clock: FakeClock(NOW), versionText: { "2.1.346 (Claude Code)" }, canary: NameCanary())
    #expect(await gate.verify() == ClaudeVersionGate.Verdict(executable: nil, problem: nil))
  }

  @Test("ClaudeVersion.resolve: a bare name on the given PATH, symlinks resolved; nothing there → nil")
  func resolveFile() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-resolve-")
    defer { FS.rm(dir, recursive: true) }
    let real = JSPath.join(dir, "versions", "2.1.346")
    try FS.mkdirp(real)
    let exe = JSPath.join(real, "claude")
    try FS.writeFile(exe, "#!/bin/sh\necho 2.1.346\n")
    chmod(exe, 0o755)
    let bin = JSPath.join(dir, "bin")
    try FS.mkdirp(bin)
    try FileManager.default.createSymbolicLink(atPath: JSPath.join(bin, "claude"), withDestinationPath: exe)
    let resolved = try #require(ClaudeVersion.resolve(executable: "claude", path: "/nonexistent:\(bin)"))
    #expect(jsEndsWith(resolved, "/versions/2.1.346/claude") && !jsIncludes(resolved, "/bin/claude"))
    #expect(ClaudeVersion.resolve(executable: JSPath.join(bin, "claude"), path: nil) == resolved)
    #expect(ClaudeVersion.resolve(executable: "claude", path: "/nonexistent") == nil)
  }
}
