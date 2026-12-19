// trigger.ts (ported by wave 0; owner from wave 1: agent C). The 6th test of test/posted.test.ts lives here because it
// needs triggerReason/ownerAnsweredAfter; plus the trigger vectors against the exporter's posted.jsonl world.
import Foundation
import SlackMeCore
import SlackMeTesting
import Testing

@Suite("posted loop guard + trigger")
struct TriggerTests {
  // loop guard without the marker: our unmarked post never triggers, and our ack is not 'the owner answered'
  @Test("loop guard without the marker: our unmarked post never triggers, and our ack is not 'the owner answered'")
  func loopGuard() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let clock = FakeClock(1_768_446_245_678)
    let posted = PostedLog(stateDir: root.paths.stateDir, clock: clock)
    var tick = 0
    func now() -> String {
      defer { tick += 1 }
      return String(format: "%.6f", Double(clock.nowMs()) / 1000 + Double(tick) * 0.001)
    }
    let ack = now()
    posted.remember(channel: "D9", ts: ack, text: "넵 확인해볼게요")
    let q = ConversationLine(ts: String(format: "%.6f", jsNumber(ack) - 5), user: "U0FAKECOLL1", text: "이번 주 배포 일정 공유해 주실 수 있나요", channel: "D9")
    #expect(!Trigger.ownerAnsweredAfter([q, .init(ts: ack, user: "U0FAKEOWNER", text: "넵 확인해볼게요", channel: "D9")], messageTs: q.ts, ownerId: "U0FAKEOWNER", posted: posted), "the bot's ack")
    #expect(
      Trigger.ownerAnsweredAfter(
        [q, .init(ts: String(format: "%.6f", jsNumber(ack) + 40), user: "U0FAKEOWNER", text: "넵 오늘 오후에 정리해서 올릴게요", channel: "D9")],
        messageTs: q.ts, ownerId: "U0FAKEOWNER", posted: posted),
      "his own reply")

    let post = now()
    posted.remember(channel: "CX", ts: post, text: "제가 ✅ 누르면 GitHub에 라인 코멘트로 올라가요 <@U0FAKEOWNER>")
    let p = TriggerPolicy(channels: ["CX"], approverUserId: "U0FAKEOWNER", botUserId: "U0FAKEBOT1", questionChannels: [], allowDMs: true)
    #expect(
      Trigger.triggerReason(.init(channel: "CX", user: "U0FAKEOWNER", text: "제가 ✅ 누르면 GitHub에 라인 코멘트로 올라가요 <@U0FAKEOWNER>", ts: post), p, posted: posted) == nil,
      "an unmarked bot post that mentions him does not re-trigger")
    #expect(Trigger.triggerReason(.init(channel: "CX", user: "U0FAKEOWNER", text: "<@U0FAKEOWNER> 이거 봐줘", ts: now()), p, posted: posted) == .mention, "his real self-mention still does")
  }

  @Test("trigger vectors: isDmChannel, looksLikeQuestion, mentions, triggerReason, ownerAnsweredAfter, threadReason")
  func vectors() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let world = try #require(try Vectors.load("posted").first { $0.fn == "world" }?.output.arrayValue)
    let text = world.map { JSONWriter.stringify($0) }.joined(separator: "\n") + "\n{torn line\n\n"
    try FS.writeFile(JSPath.join(root.paths.stateDir, "posted.jsonl"), text)
    let posted = PostedLog(stateDir: root.paths.stateDir, clock: FakeClock(1_768_446_245_678))
    func s(_ v: JSONValue?, _ k: String) -> String? { v?[k]?.stringValue }
    let bad = Vectors.check(try Vectors.load("trigger")) { v in
      switch v.fn {
      case "isDmChannel": return .bool(Trigger.isDmChannel(s(v.input, "id") ?? "", type: s(v.input, "type")))
      case "looksLikeQuestion": return .bool(Trigger.looksLikeQuestion(s(v.input, "text") ?? ""))
      case "mentions": return .bool(Trigger.mentions(s(v.input, "text") ?? "", s(v.input, "userId") ?? ""))
      case "triggerReason":
        let m = v["message"]
        let pol = v["policy"]
        let msg = IncomingMessage(
          channel: s(m, "channel") ?? "", channelType: s(m, "channelType"), user: s(m, "user"), botId: s(m, "botId"), subtype: s(m, "subtype"),
          text: s(m, "text") ?? "", ts: s(m, "ts") ?? "", threadTs: s(m, "threadTs"))
        let strs = { (k: String) in (pol?[k]?.arrayValue ?? []).compactMap(\.stringValue) }
        let policy = TriggerPolicy(
          channels: strs("channels"), approverUserId: s(pol, "approverUserId") ?? "", botUserId: s(pol, "botUserId") ?? "",
          questionChannels: strs("questionChannels"), allowDMs: pol?["allowDMs"]?.boolValue ?? false, activeThreads: Set(strs("activeThreads")))
        return .optional(Trigger.triggerReason(msg, policy, posted: posted)?.rawValue)
      case "ownerAnsweredAfter":
        let conv = (v["conv"]?.arrayValue ?? []).map { ConversationLine(ts: s($0, "ts") ?? "", user: s($0, "user") ?? "", text: s($0, "text") ?? "", channel: s($0, "channel")) }
        return .bool(Trigger.ownerAnsweredAfter(conv, messageTs: s(v.input, "messageTs") ?? "", ownerId: s(v.input, "ownerId") ?? "", posted: posted))
      case "threadReason":
        let r = RecordReader(v.input)
        return .optional(Trigger.threadReason(
          authorIsOwner: r.bool("authorIsOwner"), text: r.string("text"), ts: r.optString("ts"), channel: r.optString("channel"),
          ownerInThread: r.bool("ownerInThread"), botActiveInThread: r.bool("botActiveInThread"), previousIsBot: r.bool("previousIsBot"), posted: posted)?.rawValue)
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }
}
