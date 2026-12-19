// Wave-2 security fix L10 (REVIEW-W2): the Swift app-save `secret` op takes the Slack user token of the Web API
// transport (plan §4: it lives in DATA_ROOT/.env, 0600) — only in its xoxp- shape, never echoed. Fixture data only.
import Foundation
import SlackMePack
import SlackMeTesting
import Testing

/// Built at run time, so no secret scanner mistakes this file for a leak.
private let slackToken = "\(["xo", "xp"].joined())-0000000000-FAKEFAKE-0000000000000-fakefakefakefakefakefakefakefake"

@Suite("app-save: wave-2 security")
struct SecSaveTests {
  @Test("app-save secret: SLACK_USER_TOKEN (xoxp-) into .env 0600, never echoed; a bot token or another shape refused")
  func slackUserToken() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    _ = await w.save(SaveWorld.initOp)
    let (r, raw) = await w.save(["kind": "secret", "key": "SLACK_USER_TOKEN", "value": .string(" \(slackToken)\n")])
    #expect(r == ["ok": true, "changed": ["SLACK_USER_TOKEN"]], "\(r)")
    #expect(!raw.contains(slackToken), "the value never comes back")
    #expect(JSRegex("^SLACK_USER_TOKEN=\(slackToken)$", "m").test(try w.text(".env")))
    #expect(JSRegex("^APPROVER_USER_ID=U0FAKEUSER1$", "m").test(try w.text(".env")), "other keys kept")
    #expect(w.mode(".env") == "600")
    let botToken = "\(["xo", "xb"].joined())-0000000000-0000000000000-FAKEFAKEFAKEFAKEFAKE"
    for bad in [botToken, "xoxp-FAKE", "xoxp-FAKE\nINJECT=1", fakeToken] {
      let (no, noRaw) = await w.save(["kind": "secret", "key": "SLACK_USER_TOKEN", "value": .string(bad)])
      #expect(no == ["ok": false, "error": "Slack 사용자 토큰(xoxp-…) 형식이 아니에요 · 앱 설정의 User OAuth Token을 그대로 붙여 넣어 주세요"])
      #expect(!noRaw.contains("INJECT") && !noRaw.contains(bad))
    }
    #expect(JSRegex("^SLACK_USER_TOKEN=\(slackToken)$", "m").test(try w.text(".env")), "a refused value never replaces the saved one")
    // The Claude keys keep their own shape check, and other SLACK_* keys stay refused.
    #expect(await w.save(["kind": "secret", "key": "CLAUDE_CODE_OAUTH_TOKEN", "value": .string(slackToken)]).0["ok"] == true)
    #expect(await w.save(["kind": "secret", "key": "SLACK_BOT_TOKEN", "value": .string(botToken)]).0 == ["ok": false, "error": "저장할 수 없는 항목이에요"])
  }
}
