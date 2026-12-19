// Ported from test/posted.test.ts: 5 of its 6 tests (the 6th, "loop guard without the marker", needs trigger.ts and
// lives in SlackMeCoreTests/PostedLoopGuardTests.swift). Each keeps its TS name. Plus the posted vectors.
import Foundation
import SlackMeTesting
import Testing

/// A fresh Slack-like ts per call, as the TS test's now(): seconds with 6 decimals, 1 ms apart.
private final class TsMaker: @unchecked Sendable {
  let clock: FakeClock
  var tick = 0
  init(_ clock: FakeClock) { self.clock = clock }
  func now() -> String {
    defer { tick += 1 }
    return String(format: "%.6f", Double(clock.nowMs()) / 1000 + Double(tick) * 0.001)
  }
  func at(_ ms: Int) -> String { String(format: "%.6f", Double(ms) / 1000) }
}

@Suite("posted")
struct PostedTests {
  // fingerprint: letters and digits only, survives links, mentions, emoji, markup and the old prefix
  @Test("fingerprint: letters and digits only, survives links, mentions, emoji, markup and the old prefix")
  func fingerprint() {
    #expect(PostedLog.fingerprint(":robot_face: *#7 봤는데* 이슈 <https://example.com/pr/7|PR> 3개 <@U0FAKEUSER1> :white_check_mark:") == "7봤는데이슈pr3개")
    #expect(PostedLog.fingerprint("> 🤖 넵 확인해볼게요") == "넵확인해볼게요")
    #expect(PostedLog.fingerprint("넵 `확인`해볼게요!") == "넵확인해볼게요")
  }

  // legacy marker: posts from before the marker was dropped are still recognised by text
  @Test("legacy marker: posts from before the marker was dropped are still recognised by text")
  func legacyMarker() {
    #expect(PostedLog.hasLegacyMarker(":robot_face: x"))
    #expect(PostedLog.hasLegacyMarker("> :robot_face: *[자동응답]*"))
    #expect(PostedLog.hasLegacyMarker("🤖 안녕"))
    #expect(!PostedLog.hasLegacyMarker("넵 확인해볼게요"))
  }

  // isOwnPost: by recorded ts, by fingerprint in the same channel, short texts only near the post time
  @Test("isOwnPost: by recorded ts, by fingerprint in the same channel, short texts only near the post time")
  func isOwnPost() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let clock = FakeClock(1_768_446_245_678)
    let p = PostedLog(stateDir: root.paths.stateDir, clock: clock)
    let t = TsMaker(clock)
    let ts1 = t.now()
    p.remember(channel: "C1", ts: ts1, text: "#7 봤는데 실질적인 이슈 3개 있어요\n1) 같은 주문이 두 번 저장됨")
    #expect(p.isOwnPost(.init(text: "아무 글", ts: ts1, channel: "C1")), "recorded ts")
    #expect(p.isOwnPost(.init(text: "#7 봤는데 실질적인 이슈 3개 있어요 1) 같은 주문이 두 번 저장됨", ts: t.now(), channel: "C1")), "same text retyped, other ts")
    #expect(!p.isOwnPost(.init(text: "#7 봤는데 실질적인 이슈 3개 있어요 1) 같은 주문이 두 번 저장됨", ts: t.now(), channel: "C2")), "other channel")

    p.remember(channel: "D1", ts: nil, text: "넵 확인해볼게요")
    #expect(p.isOwnPost(.init(text: "넵 확인해볼게요", ts: t.now(), channel: "D1")), "short ack, no ts, minutes later")
    let longAgo = t.at(clock.nowMs() - 3 * 24 * 3_600_000)
    #expect(!p.isOwnPost(.init(text: "넵 확인해볼게요", ts: longAgo, channel: "D1")), "his own identical short line days apart is his")
    #expect(!p.isOwnPost(.init(text: "아니요 회의는 다음 주에 하는 게 좋겠어요", ts: t.now(), channel: "D1")), "his real reply")
  }

  // review fixes: author-aware, time-limited text match, and a send that returned no ts
  @Test("review fixes: author-aware, time-limited text match, and a send that returned no ts")
  func reviewFixes() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let clock = FakeClock(1_768_446_245_678)
    let p = PostedLog(stateDir: root.paths.stateDir, clock: clock)
    let t = TsMaker(clock)
    p.remember(channel: "C7", ts: nil, text: "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다")
    let text = "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다"
    #expect(p.isOwnPost(.init(text: text, ts: t.now(), channel: "C7", user: "U0FAKEOWNER"), ownerId: "U0FAKEOWNER"), "no ts, text matches")
    #expect(!p.isOwnPost(.init(text: text, ts: t.now(), channel: "C7", user: "U0FAKECOLL2"), ownerId: "U0FAKEOWNER"), "a colleague quoting it is not us: the bot only posts from his account")
    let eightDaysOn = t.at(clock.nowMs() + 8 * 24 * 3_600_000)
    #expect(!p.isOwnPost(.init(text: text, ts: eightDaysOn, channel: "C7", user: "U0FAKEOWNER"), ownerId: "U0FAKEOWNER"), "same words a week later are his")
  }

  // shared installs: a marked post is ours only from our own account, but no bot's post is ever answered
  @Test("shared installs: a marked post is ours only from our own account, but no bot's post is ever answered")
  func sharedInstalls() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let p = PostedLog(stateDir: root.paths.stateDir)
    let owner = "U0FAKEOWNER"
    #expect(p.isOwnPost(.init(text: ":robot_face: 넵", user: owner), ownerId: owner), "our marked post")
    #expect(p.isOwnPost(.init(text: ":robot_face: 넵"), ownerId: owner), "author unknown: the old rule")
    #expect(!p.isOwnPost(.init(text: ":robot_face: 넵 확인해볼게요", user: "U0FAKECOLL1"), ownerId: owner), "a colleague's bot is not us")
    #expect(p.isBotPost(.init(text: ":robot_face: 넵 확인해볼게요", user: "U0FAKECOLL1"), ownerId: owner), "…but still a bot")
    #expect(!p.isBotPost(.init(text: "회의록 올렸어요", user: "U0FAKECOLL1"), ownerId: owner), "a person")
  }

  @Test("posted vectors: fingerprint, legacy marker, isOwnPost/isBotPost against one posted.jsonl world, rememberPost lines")
  func vectors() throws {
    let vs = try Vectors.load("posted")
    let root = try TempDataRoot()
    defer { root.remove() }
    let world = try #require(vs.first { $0.fn == "world" }?.output.arrayValue)
    try PostedWorld.write(world, stateDir: root.paths.stateDir)
    let p = PostedLog(stateDir: root.paths.stateDir, clock: FakeClock(PostedWorld.now))
    let bad = Vectors.check(vs) { v in
      switch v.fn {
      case "world": return v.output
      case "fingerprint": return .string(PostedLog.fingerprint(v["text"]?.stringValue ?? ""))
      case "hasLegacyMarker": return .bool(PostedLog.hasLegacyMarker(v["text"]?.stringValue ?? ""))
      case "isOwnPost":
        let m = PostedWorld.message(v["message"])
        let owner = v["ownerId"]?.stringValue
        return ["isOwnPost": .bool(p.isOwnPost(m, ownerId: owner)), "isBotPost": .bool(p.isBotPost(m, ownerId: owner))]
      case "rememberPost":
        p.remember(channel: v["channel"]?.stringValue ?? "", ts: v["ts"]?.stringValue, text: v["text"]?.stringValue ?? "")
        return .string(jsSplit(jsTrimEnd(try FS.readText(p.file)), "\n").last ?? "")
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }
}

/// The posted.jsonl world the exporter queried (also used by the trigger vectors in SlackMeCoreTests).
public enum PostedWorld {
  /// The exporter's fixed Date.now().
  public static let now = 1_768_446_245_678

  public static func write(_ entries: [JSONValue], stateDir: String) throws {
    let text = entries.map { JSONWriter.stringify($0) }.joined(separator: "\n") + "\n{torn line\n\n"
    try FS.writeFile(JSPath.join(stateDir, "posted.jsonl"), text, mode: 0o600)
  }

  public static func message(_ v: JSONValue?) -> PostedMessage {
    let r = RecordReader(v ?? .null)
    return PostedMessage(text: r.string("text"), ts: r.optString("ts"), channel: r.optString("channel"), user: r.optString("user"))
  }
}
