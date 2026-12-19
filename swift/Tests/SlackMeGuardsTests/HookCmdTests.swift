// Ported from test/hookcmd.test.ts (6 of 7; the codeReviewArgs test is agent A's).
// Hooks must start from a path with spaces (a shared install sits inside an app bundle) and a guard must block on ANY
// failure: Claude Code lets a PreToolUse call through on every exit code except 2.
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing

/// A temp dir with spaces and a quote in its name, holding a fake hook binary that exits with its last argument.
private struct QuotedDir {
  let dir: String
  let script: String
  init() throws {
    dir = try TempDataRoot.makeTempDir("acs hook 's test-")
    script = JSPath.join(dir, "exit with arg")
    // `'<bin>' <sub> --data-root '<root>' '<code>'`: the code is the 4th argument.
    try FS.writeFile(script, "#!/bin/sh\nexit \"$4\"\n")
    chmod(script, 0o755)
  }
  func remove() { FS.rm(dir, recursive: true) }
}

private let shellEnv = ["PATH": "/usr/bin:/bin"]

@Suite("hookcmd")
struct HookCmdTests {
  // TS: hookcmd: quoted paths with spaces and quotes run
  @Test("hookcmd: quoted paths with spaces and quotes run")
  func quotedPaths() async throws {
    let q = try QuotedDir()
    defer { q.remove() }
    let ok = HookCommand.command(.siteResult, binary: q.script, dataRoot: q.dir, args: ["0"])
    #expect(try await GuardTest.sh(ok, event: [:], env: shellEnv).code == 0)
    let three = HookCommand.command(.siteResult, binary: q.script, dataRoot: q.dir, args: ["3"])
    #expect(try await GuardTest.sh(three, event: [:], env: shellEnv).code == 3, "a PostToolUse hook keeps its own exit code")
    #expect(HookCommand.shq("a'b") == "'a'\\''b'")
  }

  // TS: hookcmd: a guard passes only on 0 and blocks on everything else
  @Test("hookcmd: a guard passes only on 0 and blocks on everything else")
  func guardBlocksOnAnyFailure() async throws {
    let q = try QuotedDir()
    defer { q.remove() }
    func run(_ args: [String], binary: String? = nil) async throws -> Int32 {
      try await GuardTest.sh(HookCommand.guardCommand(.send, binary: binary ?? q.script, dataRoot: q.dir, args: args), event: [:], env: shellEnv).code
    }
    #expect(try await run(["0"]) == 0)
    #expect(try await run(["2"]) == 2)
    #expect(try await run(["1"]) == 2, "a crash blocks")
    #expect(try await run([], binary: JSPath.join(q.dir, "missing guard")) == 2, "a missing guard blocks")
  }

  // TS: hookcmd: the real guards pass their boot self-check
  @Test("hookcmd: the real guards pass their boot self-check")
  func realGuardsPass() async throws {
    let bin = try #require(GuardTest.binary, "slackme-guard must be built next to the tests")
    let root = try TempDataRoot()
    defer { root.remove() }
    let check = GuardSelfChecker(paths: root.paths, env: root.env(), guardBinary: bin, versionText: { "2.1.346 (Claude Code)" }, gate: nil)
    #expect(await check.problems() == [])
    // The send self-check is side-effect free: the blocked send never touches the outbox.
    #expect(!FS.exists(JSPath.join(root.paths.stateDir, "outbox.json")))
  }

  // TS: hookcmd: a guard entry blocks on a timeout or a killed hook too (onFailure)
  @Test("hookcmd: a guard entry blocks on a timeout or a killed hook too (onFailure)")
  func guardEntryBlocksOnFailure() throws {
    let h = HookCommand.guardHook(.send, matcher: "mcp__claude_ai_Slack__.*", binary: "/x y/slackme-guard", dataRoot: "/d", args: ["0"])
    #expect(h == HookSpec(event: "PreToolUse", matcher: "mcp__claude_ai_Slack__.*", command: HookCommand.guardCommand(.send, binary: "/x y/slackme-guard", dataRoot: "/d", args: ["0"]), timeout: 120, onFailure: "block"))
    let settings = try JSONParser.parse(HookCommand.settingsJSON([h]))
    let entry = settings["hooks"]?["PreToolUse"]?.arrayValue?.first?["hooks"]?.arrayValue?.first
    #expect(entry == ["type": "command", "command": .string(h.command), "timeout": 120, "onFailure": "block"])
  }

  // TS: claude version: parsed from the CLI's text, compared part by part
  @Test("claude version: parsed from the CLI's text, compared part by part")
  func versionParse() {
    #expect(ClaudeVersion.parse("2.1.346 (Claude Code)\n") == [2, 1, 346])
    #expect(ClaudeVersion.parse("claude 10.0.3") == [10, 0, 3])
    #expect(ClaudeVersion.parse("Claude Code") == nil)
    #expect(ClaudeVersion.parse(nil) == nil)
    #expect(ClaudeVersion.atLeast([2, 1, 295], [2, 1, 295]), "the minimum itself")
    #expect(ClaudeVersion.atLeast([2, 1, 346], [2, 1, 295]))
    #expect(ClaudeVersion.atLeast([2, 2, 0], [2, 1, 295]))
    #expect(ClaudeVersion.atLeast([3, 0, 0], [2, 1, 295]))
    #expect(!ClaudeVersion.atLeast([2, 1, 294], [2, 1, 295]))
    #expect(!ClaudeVersion.atLeast([2, 0, 999], [2, 1, 295]))
    #expect(!ClaudeVersion.atLeast([1, 9, 999], [2, 1, 295]))
  }

  // TS: hookcmd: an old or unreadable claude fails the self-check (the bot then stays in shadow)
  @Test("hookcmd: an old or unreadable claude fails the self-check (the bot then stays in shadow)")
  func oldOrUnreadableClaude() async throws {
    let bin = try #require(GuardTest.binary, "slackme-guard must be built next to the tests")
    let root = try TempDataRoot()
    defer { root.remove() }
    func problems(_ version: String?) async -> [String] {
      await GuardSelfChecker(paths: root.paths, env: root.env(), guardBinary: bin, versionText: { version }, gate: nil).problems()
    }
    let old = await problems("2.1.294 (Claude Code)")
    #expect(old.count == 1)
    #expect(old.first.map { JSRegex(#"2\.1\.294.*2\.1\.295"#).test($0) } == true)
    let none = await problems(nil)
    #expect(none.count == 1)
    #expect(none.first.map { JSRegex(#"2\.1\.295"#).test($0) } == true)
    #expect(await problems("garbage").count == 1)
  }
}

@Suite("hookcmd extras")
struct HookCmdExtraTests {
  @Test("self-check: a missing slackme-guard binary fails both read checks (the bot stays in shadow)")
  func missingBinary() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let p = await GuardSelfChecker(paths: root.paths, env: root.env(), guardBinary: "/nonexistent dir/slackme-guard", versionText: { "2.1.346" }, gate: nil).problems()
    #expect(p.contains("send-guard 읽기 허용: 종료 코드 2 (기대 0)"))
    #expect(p.contains("review-bash-guard 읽기 허용: 종료 코드 2 (기대 0)"))
  }

  @Test("self-check: no review repos, no review-bash check (a PR review cannot run); the send guard is still checked")
  func reviewBashOnlyWhenReviewsCanRun() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let p = await GuardSelfChecker(
      paths: root.paths, env: root.env(), guardBinary: "/nonexistent dir/slackme-guard", versionText: { "2.1.346" }, gate: nil, reviewBash: false
    ).problems()
    #expect(p.contains("send-guard 읽기 허용: 종료 코드 2 (기대 0)"))
    #expect(!p.contains { $0.hasPrefix("review-bash-guard") })
  }

  @Test("self-check: TS problem texts for old and unreadable versions, byte for byte")
  func problemTexts() async throws {
    let bin = try #require(GuardTest.binary)
    let root = try TempDataRoot()
    defer { root.remove() }
    #expect(await GuardSelfChecker(paths: root.paths, env: root.env(), guardBinary: bin, versionText: { "2.1.294 (Claude Code)" }, gate: nil).problems()
      == ["claude 2.1.294는 가드의 onFailure:block을 모름 (2.1.295 이상 필요)"])
    #expect(await GuardSelfChecker(paths: root.paths, env: root.env(), guardBinary: bin, versionText: { nil }, gate: nil).problems()
      == ["claude 버전을 읽지 못함 (가드의 onFailure:block에 2.1.295 이상 필요)"])
    #expect(ClaudeVersion.parse("v00012.3.4x") == [12, 3, 4], "Number() of each part, as TS")
  }

  @Test("the session hook command never blocks, even when its binary is missing")
  func sessionEventCommand() async throws {
    let cmd = HookCommand.sessionEvent(binary: "/nonexistent dir/slackme-guard", dataRoot: "/nonexistent")
    let r = try await GuardTest.sh(cmd, stdin: "{}", env: shellEnv)
    #expect(r.code == 0)
  }
}
