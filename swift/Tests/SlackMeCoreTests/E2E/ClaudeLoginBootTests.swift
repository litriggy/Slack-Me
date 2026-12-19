// The real composition root with no Claude token in .env (the e2e world has none) and the bot's own login missing:
// the boot says so plainly (log + dashboard row) instead of every model run failing on its own and the hook canary
// failing misleadingly, and it clears once the login is there.
import Foundation
@testable import SlackMeCore
import SlackMeKit
import SlackMeTesting
import Testing

@Suite("e2e: the bot's Claude login at boot", .serialized)
@BotActor
struct ClaudeLoginBootTests {
  @Test("no token, no bot login: the boot logs \"Claude 연결이 필요해요\" with a dashboard row, no hook canary; it clears after a login")
  func missingThenFixed() async throws {
    let w = try E2EWorld(shadow: true)
    defer { Task { await w.teardown() } }
    w.world.auth = ["loggedIn": false, "authMethod": "none", "apiProvider": "firstParty"]
    try w.save()
    let loop = try await w.boot()
    try await loop.start()
    let need = "[boot] Claude 연결이 필요해요 (설정 › Claude 연결)"
    let lines = w.logs.lines
    #expect(lines.contains(need), "\(lines)")
    let bootLine = try #require(lines.firstIndex { $0.hasPrefix("[boot] SlackMe 봇 시작") })
    #expect(lines.firstIndex(of: need).map { $0 < bootLine } == true, "said before the boot line")
    let row = StatusLine(label: "Claude 연결", value: PollLoop.claudeLoginNeeded, warn: true)
    #expect(loop.claudeLoginLine == row && loop.botLines().first == row)
    let rows = try JSONParser.parse(w.state("health.json"))["packStatus"]?.arrayValue ?? []
    #expect(rows.contains(row.json), "on the dashboard (after the pack's rows): \(rows)")
    #expect(loop.bootHookCheck == nil && !w.claudeCalls.contains { $0.kind == .hookCanary }, "no misleading hook canary without a login")
    // The check ran with exactly the env answering runs get: login mode (no token), so the owner's HOME (the keychain)
    // with the bot's own CLAUDE_CONFIG_DIR.
    let auth = try #require(w.claudeCalls.first { $0.kind == .authStatus })
    #expect(auth.call.arguments == ["auth", "status", "--json"])
    #expect(auth.call.environment["HOME"] == w.home && auth.call.environment["CLAUDE_CONFIG_DIR"] == JSPath.join(w.paths.sandboxHome, ".claude"))

    // `onboard login` happened: the next check clears the row and starts the hook check.
    w.world.auth = nil
    try w.save()
    #expect(await loop.checkClaudeLogin())
    loop.startHookCheck()
    #expect(loop.claudeLoginLine == nil && w.logs.lines.contains("[boot] Claude 연결됨"))
    try await w.wait("the hook check after the login") { loop.hookCheckLine != nil }
    #expect(loop.hookCheckLine == StatusLine(label: "가드 확인(훅)", value: "통과 · 2.1.346"))
    loop.stop()
  }

  @Test("a logged-in bot: one check, no row, the hook check as before")
  func loggedIn() async throws {
    let w = try E2EWorld(shadow: true)
    defer { Task { await w.teardown() } }
    let loop = try await w.boot()
    try await loop.start()
    #expect(loop.claudeLoginLine == nil && !w.logs.lines.contains { $0.contains("Claude 연결") })
    #expect(w.claudeCalls.filter { $0.kind == .authStatus }.count == 1)
    try await w.wait("the boot hook check") { loop.hookCheckLine != nil }
    loop.stop()
  }
}
