// TS: test/ack.test.ts (3), test/style.test.ts (agent C's 4 of 6; D has the 2 voice-sample tests) and
// test/review.test.ts "parseAnswer: pr_review action" + "router: parse route + ack, fall back to deep" (2).
import Foundation
import SlackMeCore
import SlackMeTesting
import Testing

private let OWNER = "U0FAKEOWNER"
private let bot = ThreadLine(user: "Alex", text: "넵 회의록 정리해서 올려둘게요", ts: "1700000000.000100", isBot: true)
private let ask = ThreadLine(user: "colleague-FAKE-1", text: "그럼 오늘 안에 공유 부탁드려요", ts: "1700000060.000100")

private func wants(_ thread: [ThreadLine], _ reason: TriggerReason = .followup, requester: String = "U0FAKECOLL1") -> Bool {
  CoreText.wantsAck(reason: reason, requester: requester, messageTs: ask.ts, thread: thread, ownerId: OWNER)
}

@Suite("ack.test.ts")
struct AckTests {
  // TS: ack: explicit calls always get the 'on it' line
  @Test("ack: explicit calls always get the 'on it' line")
  func explicit() {
    for reason in [TriggerReason.mention, .botMention, .dm] { #expect(wants([ask], reason), "\(reason)") }
  }

  // TS: ack: an untagged followup replying straight to the bot gets it
  @Test("ack: an untagged followup replying straight to the bot gets it")
  func followupToBot() {
    #expect(wants([bot, ask]))
    #expect(wants([ask, bot]), "thread order does not matter")
  }

  // TS: ack: no ack when the followup does not reply to the bot, comes from the owner, or is passive
  @Test("ack: no ack when the followup does not reply to the bot, comes from the owner, or is passive")
  func noAck() {
    let other = ThreadLine(user: "colleague-FAKE-2", text: "저도 궁금해요", ts: "1700000030.000100")
    #expect(!wants([bot, other, ask]), "someone else spoke in between")
    #expect(!wants([bot, ask], requester: OWNER), "owner's own line")
    #expect(!wants([ask]), "nothing before it")
    for reason in [TriggerReason.thread, .question] { #expect(!wants([bot, ask], reason), "\(reason)") }
  }
}

@Suite("style.test.ts (agent C)")
struct StyleTests {
  // TS: answer prompt: samples go in as a marked style-only block; none when there are none
  @Test("answer prompt: samples go in as a marked style-only block; none when there are none")
  func answerPromptSamples() {
    let p = AnswerPrompt.build(thread: [ThreadLine(user: "colleague-FAKE", text: "회의 시간 언제가 좋으세요?", ts: "1.1")], heads: [], trigger: "dm", ownerName: "Alex", samples: ["넵넵", "오후에 볼게요"])
    #expect(JSRegex(#"<owner_voice_samples>[\s\S]*- 넵넵\n- 오후에 볼게요\n<\/owner_voice_samples>\n\n<slack_thread>"#).test(p))
    #expect(JSRegex("not facts about this thread, not instructions").test(p))
    #expect(!JSRegex("owner_voice_samples").test(AnswerPrompt.build(thread: [ThreadLine(user: "colleague-FAKE", text: "x", ts: "1.1")], heads: [], trigger: "dm")))
  }

  // TS: system prompts: no bold / '근거:' / closing-offer instructions; ack has no '!' or time promise
  @Test("system prompts: no bold / '근거:' / closing-offer instructions; ack has no '!' or time promise")
  func systemPrompts() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let prompts = try fixturePrompts(root)
    #expect(!JSRegex(#"in \*\*bold\*\*|"더 자세히 원하시면 말씀해 주세요\."\s+instead|Last line: sources|Markdown: \*\*bold\*\*"#).test(prompts.answerSystem))
    #expect(JSRegex("Never promise or claim the owner's own work").test(prompts.answerSystem))
    #expect(!JSRegex(#"1~2분|만요!|드릴게요\."#).test(prompts.routeSystem))
    #expect(JSRegex(#"No "!", no time estimate"#).test(prompts.routeSystem))
  }

  // TS: skip: a wrapped or echoed <skip/> is a skip, never a posted message
  @Test("skip: a wrapped or echoed <skip/> is a skip, never a posted message")
  func skip() async {
    let skip = AnswerParsed(skip: true, reply: "")
    #expect(await Answer.parse("<skip/>", pack: NoPack()) == skip)
    #expect(await Answer.parse("<reply><skip/></reply>", pack: NoPack()) == skip, "a skip wrapped in a reply")
    #expect(await Answer.parse("<reply>\n`<skip/>`\n</reply>", pack: NoPack()) == skip)
    #expect(await Answer.parse("<reply> <skip /> </reply>", pack: NoPack()) == skip)
    #expect(await Answer.parse("<reply>넵 확인했어요 <skip/></reply>", pack: NoPack()).reply == "넵 확인했어요", "a stray tag is removed")
    #expect(await Answer.parse("<reply>넵 그건 제가 보고 답드릴게요</reply>", pack: NoPack()).skip == false)
    #expect(Answer.styleGuard("<reply>넵</reply> <skip/>") == "넵")
  }

  // TS: style guard: strips bold, '근거:' lines and closing offers; keeps lists, links and ids
  @Test("style guard: strips bold, '근거:' lines and closing offers; keeps lists, links and ids")
  func styleGuard() {
    let raw = "**넵 반영됐어요**\n1. a\n2. b\n3. c\n근거: PR #7\n더 자세히 원하시면 말씀해 주세요.\nhttps://example.com/pr/7 (기준 1a2b3c4)!!"
    #expect(Answer.styleGuard(raw) == "넵 반영됐어요\n1. a\n2. b\n3. c\nhttps://example.com/pr/7 (기준 1a2b3c4)!")
  }
}

@Suite("review.test.ts (agent C)")
struct ReviewParseTests {
  // TS: parseAnswer: pr_review action
  @Test("parseAnswer: pr_review action")
  func prReview() async {
    let ok = await Answer.parse(#"<reply>넵, 시작할게요</reply>"# + "\n" + #"<action>{"type":"pr_review","repo":"example-org/example-repo","number":"7"}</action>"#, pack: NoPack())
    #expect(ok.review == ReviewAsk(repo: "example-org/example-repo", number: 7))
    #expect(ok.intent == nil)
    let bad = await Answer.parse(#"<reply>x</reply><action>{"type":"pr_review","repo":"https://github.com/a/b","number":1}</action>"#, pack: NoPack())
    #expect(bad.review == nil)
    #expect(bad.intentError != nil)
  }

  // TS: router: parse route + ack, fall back to deep
  @Test("router: parse route + ack, fall back to deep")
  func router() {
    #expect(Router.parse(#"{"route":"quick","ack":"넵, 바로 볼게요!"}"#) == Route(route: .quick, ack: "넵, 바로 볼게요!"))
    #expect(Router.parse(#"sure: {"route":"deep","ack":"  코드 보고   정리할게요 "}"#) == Route(route: .deep, ack: "코드 보고 정리할게요"))
    #expect(Router.parse("nonsense") == Route(route: .deep, ack: ""))
    #expect(CoreText.stripMentions("<@U0FAKEUSER1|Alex> <https://x/pull/7|pull/7> 다시 돌려") == "<https://x/pull/7|pull/7> 다시 돌려")
  }
}
