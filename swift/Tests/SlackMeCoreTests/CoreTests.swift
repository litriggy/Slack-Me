// TS: test/core.test.ts — agent C's 15 of its 22 tests (A: claude args ×2; B: send-guard, poster, connector env; D:
// owner memory, knowledge). Display names are the TS names.
import Foundation
import SlackMeCore
@testable import SlackMeSlack
import SlackMeTesting
import Testing

private let OWNER = "U0FAKEOWNER"
private let P = TriggerPolicy(
  channels: ["C0FAKECHANX", "C0FAKECHANQ"], approverUserId: OWNER, botUserId: "U0FAKEBOT1", questionChannels: ["C0FAKECHANQ"], allowDMs: false)

/// TS `msg(o)`: `{ channel: "C0FAKECHANX", user: "U0FAKECOLL1", text: "", ts: "1.1", ...o }`.
private func msg(
  channel: String = "C0FAKECHANX", channelType: String? = nil, user: String? = "U0FAKECOLL1", botId: String? = nil, subtype: String? = nil,
  text: String = "", ts: String = "1.1", threadTs: String? = nil
) -> IncomingMessage {
  IncomingMessage(channel: channel, channelType: channelType, user: user, botId: botId, subtype: subtype, text: text, ts: ts, threadTs: threadTs)
}

/// A PostedLog over an empty scratch state dir (no posted.jsonl: only the old marker counts).
private func emptyPosted() throws -> (PostedLog, TempDataRoot) {
  let root = try TempDataRoot(copyFixture: false)
  return (PostedLog(stateDir: root.paths.stateDir), root)
}

@Suite("core.test.ts (agent C)")
struct CoreTests {
  // TS: owner already answered: a later line of his own counts; bot replies, earlier lines and others don't
  @Test("owner already answered: a later line of his own counts; bot replies, earlier lines and others don't")
  func ownerAlreadyAnswered() throws {
    let (posted, root) = try emptyPosted()
    defer { root.remove() }
    let q = ConversationLine(ts: "1700000100.000100", user: "U0FAKECOLL1", text: "다음 주 배포 일정 공유 부탁드려요")
    func his(_ ts: String, _ text: String) -> ConversationLine { ConversationLine(ts: ts, user: OWNER, text: text) }
    func answered(_ conv: [ConversationLine]) -> Bool { Trigger.ownerAnsweredAfter(conv, messageTs: q.ts, ownerId: OWNER, posted: posted) }
    #expect(answered([q, his("1700000200.000100", "넵넵")]), "he replied after")
    #expect(!answered([his("1700000000.000100", "일정 정리 중이에요"), q]), "his line before the question")
    #expect(!answered([q, his("1700000200.000100", ":robot_face: 넵 확인해볼게요")]), "the bot's own ack")
    #expect(!answered([q, ConversationLine(ts: "1700000200.000100", user: "U0FAKECOLL2", text: "저도요")]), "someone else")
    #expect(!answered([ConversationLine(ts: q.ts, user: OWNER, text: "<@\(OWNER)> 이거 답해줘")]), "the message itself")
    #expect(answered([q, his("1700000199.9", "목요일로 할게요")]), "ts compared as numbers")
  }

  // TS: trigger: mention of approver, bot mention, question channel
  @Test("trigger: mention of approver, bot mention, question channel")
  func triggerMentions() throws {
    let (posted, root) = try emptyPosted()
    defer { root.remove() }
    func r(_ m: IncomingMessage) -> TriggerReason? { Trigger.triggerReason(m, P, posted: posted) }
    #expect(r(msg(text: "<@\(OWNER)> 이거 봐줘")) == .mention)
    #expect(r(msg(text: "<@\(OWNER)|Alex> 이거 봐줘")) == .mention, "MCP labelled form")
    #expect(r(msg(text: "<@\(OWNER)X> 다른 사람")) == nil)
    #expect(r(msg(text: "<@U0FAKEBOT1> 질문")) == .botMention)
    #expect(r(msg(channel: "C0FAKECHANQ", text: "staging 주소가 뭐예요?")) == .question)
    #expect(r(msg(channel: "C0FAKECHANQ", text: "배포 끝났습니다")) == nil)
    #expect(r(msg(channel: "C0FAKECHANX", text: "staging 주소가 뭐예요?")) == nil)
  }

  // TS: trigger: ignores bots, self, approver, edits, DMs, thread replies for question mode
  @Test("trigger: ignores bots, self, approver, edits, DMs, thread replies for question mode")
  func triggerIgnores() throws {
    let (posted, root) = try emptyPosted()
    defer { root.remove() }
    func r(_ m: IncomingMessage) -> TriggerReason? { Trigger.triggerReason(m, P, posted: posted) }
    #expect(r(msg(botId: "B1", text: "<@\(OWNER)>")) == nil)
    #expect(r(msg(user: "U0FAKEBOT1", text: "<@\(OWNER)>")) == nil)
    #expect(r(msg(user: OWNER, text: "<@\(OWNER)|Alex> 이거 해 주세요")) == .mention, "owner self-mention invokes the bot")
    #expect(r(msg(user: OWNER, text: "그냥 메모")) == nil, "owner's ordinary message")
    #expect(r(msg(user: OWNER, text: ":robot_face: **[자동응답]**\n<@\(OWNER)> 승인해 주세요")) == nil, "bot reply never re-triggers")
    #expect(r(msg(text: ":robot_face: echo <@\(OWNER)>")) == nil, "bot-prefixed text from anyone")
    #expect(r(msg(user: OWNER, text: "<@U0FAKEBOT1> 알려줘")) == .botMention)
    #expect(r(msg(subtype: "message_changed", text: "<@\(OWNER)>")) == nil)
    #expect(r(msg(channelType: "im", text: "<@\(OWNER)>")) == nil)
    #expect(r(msg(channel: "C0FAKECHANQ", text: "왜 그래요?", ts: "2.2", threadTs: "1.1")) == nil)
  }

  // TS: trigger: channels outside the allowlist are ignored, even direct mentions
  @Test("trigger: channels outside the allowlist are ignored, even direct mentions")
  func triggerAllowlist() throws {
    let (posted, root) = try emptyPosted()
    defer { root.remove() }
    #expect(Trigger.triggerReason(msg(channel: "C0FAKEOTHR1", text: "<@\(OWNER)> 급해요"), P, posted: posted) == nil)
    #expect(Trigger.triggerReason(msg(channel: "C0FAKEOTHR1", text: "<@U0FAKEBOT1> 질문"), P, posted: posted) == nil)
  }

  // TS: trigger: 1:1 DMs to the approver (when enabled); never group DMs, own DMs or trivia
  @Test("trigger: 1:1 DMs to the approver (when enabled); never group DMs, own DMs or trivia")
  func triggerDMs() throws {
    let (posted, root) = try emptyPosted()
    defer { root.remove() }
    var D = P
    D.allowDMs = true
    #expect(Trigger.triggerReason(msg(channel: "D0FAKEDM001", text: "staging 주소 알려줘"), D, posted: posted) == .dm)
    #expect(Trigger.triggerReason(msg(channel: "D0FAKEDM001", text: "staging 주소 알려줘"), P, posted: posted) == nil, "off unless enabled")
    #expect(Trigger.triggerReason(msg(channel: "D0FAKEDM001", user: OWNER, text: "메모"), D, posted: posted) == nil, "own DM")
    #expect(Trigger.triggerReason(msg(channel: "D0FAKEDM001", text: "ㅇ"), D, posted: posted) == nil, "trivial")
    #expect(Trigger.triggerReason(msg(channel: "G0FAKEMPIM1", channelType: "mpim", text: "질문?"), D, posted: posted) == nil, "group DM")
    #expect(Trigger.triggerReason(msg(channel: "D0FAKEDM001", botId: "B1", text: "알림"), D, posted: posted) == nil, "bot DM")
  }

  // TS: trigger: replies in a thread the bot is part of continue the conversation
  @Test("trigger: replies in a thread the bot is part of continue the conversation")
  func triggerFollowup() throws {
    let (posted, root) = try emptyPosted()
    defer { root.remove() }
    var T = P
    T.activeThreads = ["C0FAKECHANX:100.1"]
    #expect(Trigger.triggerReason(msg(text: "0x0000000000000000000000000000000000000001 10개요", ts: "100.5", threadTs: "100.1"), T, posted: posted) == .followup)
    #expect(Trigger.triggerReason(msg(text: "0x00… 10개요", ts: "100.5", threadTs: "999.9"), T, posted: posted) == nil, "unrelated thread")
    #expect(Trigger.triggerReason(msg(user: OWNER, text: "메모", ts: "100.6", threadTs: "100.1"), T, posted: posted) == nil, "owner still needs a self-mention")
    #expect(Trigger.triggerReason(msg(text: ":robot_face: echo", ts: "100.7", threadTs: "100.1"), T, posted: posted) == nil, "bot reply")
    var other = T
    other.activeThreads = ["C0FAKEOTHR1:100.1"]
    #expect(Trigger.triggerReason(msg(channel: "C0FAKEOTHR1", text: "x", ts: "100.5", threadTs: "100.1"), other, posted: posted) == nil, "allowlist still applies")
  }

  // TS: threadReason: untagged replies in the owner's threads
  @Test("threadReason: untagged replies in the owner's threads")
  func threadReason() throws {
    let (posted, root) = try emptyPosted()
    defer { root.remove() }
    func r(authorIsOwner: Bool = false, text: String = "이거 어느 브랜치예요?", ownerInThread: Bool = false, botActive: Bool = false, previousIsBot: Bool = false) -> TriggerReason? {
      Trigger.threadReason(
        authorIsOwner: authorIsOwner, text: text, ts: nil, channel: nil, ownerInThread: ownerInThread, botActiveInThread: botActive,
        previousIsBot: previousIsBot, posted: posted)
    }
    #expect(r(ownerInThread: true) == .thread, "colleague in owner's thread")
    #expect(r() == nil, "colleague in a thread without the owner")
    #expect(r(authorIsOwner: true, text: "0x00…, 1개", botActive: true, previousIsBot: true) == .followup, "owner answering the bot")
    #expect(r(authorIsOwner: true, botActive: true, previousIsBot: false) == nil, "owner talking to colleagues")
    #expect(r(authorIsOwner: true, ownerInThread: true) == nil, "owner never triggers via ownerInThread")
    #expect(r(text: ":robot_face: x", ownerInThread: true) == nil, "bot reply")
  }

  // TS: bot replies are recognised however the Slack MCP renders them (loop guard)
  // (Its two `unquote` asserts test mcpfetch.ts unquote = SlackMeSlack's MCPParse.unquote, ported in wave 2;
  // threadTsFromLink is Kit's Permalink.threadTs.)
  @Test("bot replies are recognised however the Slack MCP renders them (loop guard)")
  func loopGuardRendering() throws {
    let (posted, root) = try emptyPosted()
    defer { root.remove() }
    #expect(PostedLog.hasLegacyMarker("> :robot_face: *[자동응답]*\n> :lock: 승인 요청 <@\(OWNER)>"), "blockquoted")
    #expect(PostedLog.hasLegacyMarker("🤖 *[자동응답]* 안녕"), "emoji rendered")
    #expect(PostedLog.hasLegacyMarker(":robot_face: x"))
    #expect(!PostedLog.hasLegacyMarker("링크도 공유해줘봐"))
    // the bot's own approval prompt (owner account, @mentions the owner) must never trigger
    let prompt = "> :robot_face: *[자동응답]*\n> :lock: *실행 승인 요청* `#a1b2c3d4`\n> <@\(OWNER)|Alex> 이 메시지에 :white_check_mark: 를 달면 실행"
    #expect(Trigger.triggerReason(msg(user: OWNER, text: prompt, ts: "5.5", threadTs: "1.1"), P, posted: posted) == nil)
    #expect(MCPParse.unquote("> a\n>\n> b") == "a\n\nb")
    #expect(MCPParse.unquote("a\n> b") == "a\n> b", "only undo a full blockquote")
    #expect(
      Permalink.threadTs(fromLink: "https://x/archives/C0FAKECHAN1/p1700000200000100?thread_ts=1700000100.000100&cid=C0FAKECHAN1", ts: "1700000200.000100")
        == "1700000100.000100")
    #expect(Permalink.threadTs(fromLink: "https://x/archives/C0FAKECHAN1/p1700000100000100", ts: "1700000100.000100") == nil)
  }

  @Test("a read model's JSON with a raw newline or tab inside a string still parses; anything else keeps the strict error")
  func readJsonRepair() throws {
    let raw = "결과예요:\n{\"messages\":[{\"ts\":\"1.2\",\"text\":\"첫 줄\n둘째\t줄 \\\"인용\\\" \u{1}\"}]}\n끝"
    #expect(throws: (any Error).self) { try JSONParser.parse(jsSlice(raw, jsIndexOf(raw, "{"), jsLastIndexOf(raw, "}") + 1)) }
    let v = try MCPParse.extractJson(raw)
    #expect(v["messages"]?.arrayValue?.first?["text"] == "첫 줄\n둘째\t줄 \"인용\" \u{1}")
    #expect(MCPParse.escapingControls("{\"a\":\"x\ny\"}\n") == "{\"a\":\"x\\ny\"}\n", "only inside strings")
    let broken = "{\"a\": [1,}"
    let strict = (try? JSONParser.parse(broken)).map { _ in "" } ?? "error"
    #expect(strict == "error")
    #expect(throws: (any Error).self) { try MCPParse.extractJson(broken) }
  }

  // TS: signal body: only ids and timestamps get through
  @Test("signal body: only ids and timestamps get through")
  func signalBody() {
    #expect(
      Signal.parse(#"{"channel":"C0FAKECHAN1","ts":"1700000200.000100","thread_ts":"1700000100.000100","user":"U0FAKEUSER1"}"#)
        == SignalRef(channel: "C0FAKECHAN1", ts: "1700000200.000100", threadTs: "1700000100.000100", user: "U0FAKEUSER1"))
    #expect(Signal.parse(#"{"channel":"C0FAKECHAN1"}"#) == SignalRef(channel: "C0FAKECHAN1"))
    #expect(Signal.parse(#"{"channel":"evil; rm","ts":"x","text":"hello"}"#) == SignalRef())
    #expect(Signal.parse("not json") == SignalRef())
  }

  // TS: looksLikeQuestion
  @Test("looksLikeQuestion")
  func looksLikeQuestion() {
    #expect(Trigger.looksLikeQuestion("배포 승인 어떻게 해요"))
    #expect(Trigger.looksLikeQuestion("is this right?"))
    #expect(!Trigger.looksLikeQuestion("ㅇㅋ"))
    #expect(!Trigger.looksLikeQuestion("배포 완료했습니다."))
  }

  // TS: parseAnswer: reply, skip, and action types no pack handles are refused
  @Test("parseAnswer: reply, skip, and action types no pack handles are refused")
  func parseAnswerRefusesUnknown() async {
    #expect(await Answer.parse("<skip/>", pack: NoPack()) == AnswerParsed(skip: true, reply: ""))
    #expect(await Answer.parse("<reply>보내드릴게요</reply>", pack: NoPack()) == AnswerParsed(skip: false, reply: "보내드릴게요"))
    let evil = await Answer.parse(
      #"<reply>x</reply><action>{"type":"raw_call_FAKE","to":"0x0000000000000000000000000000000000000001","data":"0x"}</action>"#, pack: NoPack())
    #expect(evil.intent == nil, "unknown action types are refused")
    #expect(JSRegex("^type: ").test(evil.intentError ?? ""))
    #expect(JSRegex("action JSON 파싱 실패").test(await Answer.parse("<reply>x</reply><action>{not json</action>", pack: NoPack()).intentError ?? ""))
  }

  // TS: approvals: single execution claim, expiry, reject, daily total
  @Test("approvals: single execution claim, expiry, reject, daily total")
  func approvalsClaim() async throws {
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let ap = Approvals(ttlMs: 60_000, name: "a.json", dir: root.paths.stateDir)
    let intent: JSObject = ["type": "fake_ping", "n": 1]
    let a = try await ap.create(ApprovalDraft(intent: intent, summary: "ping 1", amount: "1 FAKE", channel: "C", threadTs: "1", requestMsgTs: "1", approvalMsgTs: "2", requester: "U"))
    #expect(ap.get(a.id)?.summary == "ping 1", "display-ready summary kept with the record")
    #expect(ap.get(a.id)?.amount == "1 FAKE")
    #expect(ap.get(a.id)?.expiresAt == (ap.get(a.id)?.createdAt ?? 0) + 60_000, "the deadline the app counts down to")
    let first = try ap.claimForExecution(a.id)
    if case .claimed? = first {} else { Issue.record("first claim wins: \(String(describing: first))") }
    #expect(try ap.claimForExecution(a.id) == nil, "duplicate reaction cannot execute twice")
    let b = try await ap.create(ApprovalDraft(intent: intent, channel: "C", threadTs: "1", requestMsgTs: "1", approvalMsgTs: "3", requester: "U"))
    #expect(try ap.claimForExecution(b.id, now: jsDateNow() + 120_000) == .expired)
    let c = try await ap.create(ApprovalDraft(intent: intent, channel: "C", threadTs: "1", requestMsgTs: "1", approvalMsgTs: "4", requester: "U"))
    #expect(try ap.reject(c.id))
    #expect(try ap.claimForExecution(c.id) == nil)
  }

  // TS: approvals: equal actions in a thread are found whatever the key order
  @Test("approvals: equal actions in a thread are found whatever the key order")
  func approvalsRecentSame() async throws {
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let ap = Approvals(ttlMs: 60_000, name: "a.json", dir: root.paths.stateDir)
    let a = try await ap.create(
      ApprovalDraft(intent: ["type": "fake_ping", "n": 1, "to": "x"], channel: "C", threadTs: "1.1", requestMsgTs: "1.2", approvalMsgTs: "", requester: "U"))
    _ = try ap.claimForExecution(a.id)
    try ap.finish(a.id, status: .done, result: "r")
    #expect(try await ap.recentSame(["to": "x", "n": 1, "type": "fake_ping"], threadTs: "1.1")?.id == a.id)
    #expect(try await ap.recentSame(["to": "y", "n": 1, "type": "fake_ping"], threadTs: "1.1") == nil)
    #expect(stableKey(["b": [1, ["d": 1, "c": 2]], "a": 1]) == #"{"a":1,"b":[1,{"c":2,"d":1}]}"#)
  }

  // TS: redact + mrkdwn
  @Test("redact + mrkdwn")
  func redactAndMrkdwn() {
    let slackToken = ["xoxb", "FAKE56789012", "abc"].joined(separator: "-")
    #expect(Egress.redact("tok \(slackToken) and key 0123456789abcdef01234567", secrets: ["0x0123456789abcdef01234567"]) == "tok [redacted] and key [redacted]")
    #expect(Answer.toMrkdwn("## Title\n**b** [x](https://a.b)") == "*Title*\n*b* <https://a.b|x>")
  }

  // TS: scope: verdict parsing fails closed; private terms block output
  @Test("scope: verdict parsing fails closed; private terms block output")
  func scopeVerdict() {
    #expect(Scope.parseVerdict("in_scope") == .inScope)
    #expect(Scope.parseVerdict("personal") == .personal)
    #expect(Scope.parseVerdict("in_scope but also personal") == .personal)
    #expect(Scope.parseVerdict("I think yes") == .offTopic)
    #expect(Scope.parseVerdict("") == .offTopic)
    #expect(Egress.containsPrivateTerm("연락처는 Someone@Example.com 입니다", terms: ["someone@example.com"]) == "someone@example.com")
    #expect(Egress.containsPrivateTerm("배포 승인 방법", terms: ["someone@example.com", "ab"]) == nil)
  }
}
