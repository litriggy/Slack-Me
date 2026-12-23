// Whom a message is for (CoreText.notForOwner), test/style.test.ts (agent C's 4 of 6; D has the 2 voice-sample tests)
// and test/review.test.ts "parseAnswer: pr_review action" + the router's parse (2).
import Foundation
import SlackMeCore
import SlackMeTesting
import Testing

private let OWNER = "U0FAKEOWNER"

private func held(_ reason: TriggerReason, _ to: Route.Addressee, requester: String = "U0FAKECOLL1") -> Bool {
  CoreText.notForOwner(reason: reason, requester: requester, ownerId: OWNER, to: to)
}

@Suite("addressee: the bot answers only what is asked of the owner")
struct AddresseeTests {
  @Test("a teammate's thread reply (followup, thread) is answered only when it is for the owner")
  func threadReplies() {
    for reason in [TriggerReason.followup, .thread] {
      #expect(!held(reason, .owner), "\(reason)")
      for to in [Route.Addressee.other, .anyone, .unknown] { #expect(held(reason, to), "\(reason) \(to)") }
    }
  }

  @Test("a channel question stays out when it is for someone else or has no addressee; a mention only when it is a cc")
  func questionsAndMentions() {
    #expect(!held(.question, .owner) && !held(.question, .anyone))
    #expect(held(.question, .other) && held(.question, .unknown))
    #expect(held(.mention, .other), "a cc for someone else")
    for to in [Route.Addressee.owner, .anyone, .unknown] { #expect(!held(.mention, to), "\(to)") }
  }

  @Test("the router's view of mentions: his reads @<his name>, others @<label> or @<id>; only others held back passive triggers")
  func mentions() {
    #expect(
      CoreText.readableMentions("<@U0FAKEOWNER|alex-handle> <@U0FAKEPAT1|pat> <@U0FAKEOTHR> 봐주세요", ownerId: OWNER, ownerName: "Alex")
        == "@Alex @pat @U0FAKEOTHR 봐주세요")
    #expect(CoreText.readableMentions("<@U0FAKEOWNER> 질문", ownerId: OWNER, ownerName: "") == "@U0FAKEOWNER 질문", "no name to use: his id")
    #expect(CoreText.mentionedIds("<@U0FAKEPAT1|pat> 그리고 <@U0FAKEOWNER>") == ["U0FAKEPAT1", "U0FAKEOWNER"])
    let others = "<@U0FAKEPAT1|pat> 이 PR 리뷰 부탁드려요"
    for reason in [TriggerReason.question, .followup, .thread] {
      #expect(CoreText.forOthersOnly(reason: reason, requester: "U0FAKECOLL1", ownerId: OWNER, text: others), "\(reason)")
      #expect(!CoreText.forOthersOnly(reason: reason, requester: "U0FAKECOLL1", ownerId: OWNER, text: others + " <@U0FAKEOWNER>"), "him too")
      #expect(!CoreText.forOthersOnly(reason: reason, requester: "U0FAKECOLL1", ownerId: OWNER, text: "이 PR 리뷰 부탁드려요"), "nobody")
      #expect(!CoreText.forOthersOnly(reason: reason, requester: OWNER, ownerId: OWNER, text: others), "his own")
    }
    for reason in [TriggerReason.mention, .botMention, .dm] {
      #expect(!CoreText.forOthersOnly(reason: reason, requester: "U0FAKECOLL1", ownerId: OWNER, text: others), "\(reason)")
    }
    // named in plain text as well: the router decides (a label that only looks like his name does not count)
    let named = "<@U0FAKEPAT1|pat> 랑 얘기해봤는데 alex님 이거 괜찮을까요?"
    #expect(!CoreText.forOthersOnly(reason: .thread, requester: "U0FAKECOLL1", ownerId: OWNER, ownerName: "Alex", text: named))
    #expect(CoreText.forOthersOnly(reason: .thread, requester: "U0FAKECOLL1", ownerId: OWNER, ownerName: "Alex", text: "<@U0FAKEPAT1|alex2> 리뷰 부탁드려요"))
    #expect(CoreText.forOthersOnly(reason: .thread, requester: "U0FAKECOLL1", ownerId: OWNER, ownerName: "Alex", text: others))
  }

  @Test("the owner's own messages, bot mentions and 1:1 DMs are never held back")
  func neverHeld() {
    for to in [Route.Addressee.owner, .other, .anyone, .unknown] {
      #expect(!held(.botMention, to) && !held(.dm, to), "\(to)")
      for reason in TriggerReason.allCases { #expect(!held(reason, to, requester: OWNER), "\(reason) \(to)") }
    }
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
  @Test("system prompts: no bold / '근거:' / closing-offer instructions; no later-reply promise; the router asks whom it is for")
  func systemPrompts() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let prompts = try fixturePrompts(root)
    #expect(!JSRegex(#"in \*\*bold\*\*|"더 자세히 원하시면 말씀해 주세요\."\s+instead|Last line: sources|Markdown: \*\*bold\*\*"#).test(prompts.answerSystem))
    #expect(JSRegex("Never promise or claim the owner's own work").test(prompts.answerSystem))
    #expect(JSRegex("Never promise a later reply").test(prompts.answerSystem))
    #expect(!JSRegex(#"제가 보고 말씀드릴게요|제가 직접 보고 답드릴게요|follow up \{\{himself\}\}"#).test(prompts.answerSystem))
    #expect(!JSRegex(#"1~2분|만요!|드릴게요\.|"ack""#).test(prompts.routeSystem))
    #expect(JSRegex(#"\{"route":"quick"\|"deep","to":"owner"\|"other"\|"anyone"\}"#).test(prompts.routeSystem))
    // Requests and updates for him get a one-line acknowledgement in his words, never when or how he'll do it; a
    // deadline or his time stays his; channel-wide posts and app notifications are nobody's ask.
    #expect(JSRegex(#"reply\s+with a short acknowledgement the way \w+ would \("앗 넵넵", "넵 확인했습니다"\), one line"#).test(prompts.answerSystem))
    #expect(JSRegex(#"never when or how \w+'ll do it or whether it is done, and never what this reply can or cannot do"#).test(prompts.answerSystem))
    // Personal is only someone's own life (personal info, résumé, personal projects) and credentials: a work request
    // that names wallets, test accounts or coins, or asks for someone's time for a work meeting, is work.
    #expect(JSRegex(#"personal: only a person's own life, not their work"#).test(prompts.scopeSystem))
    #expect(JSRegex(#"their résumé or career history, their personal/side/hobby projects"#).test(prompts.scopeSystem))
    #expect(JSRegex(#"the team's test and company accounts and\s+sending test coins to them are work"#).test(prompts.scopeSystem))
    #expect(!JSRegex(#"personal wallets/bank accounts|choose the non in_scope class|schedule/whereabouts"#).test(prompts.scopeSystem))
    #expect(!JSRegex(#"schedule, location, private life,\s+finances, accounts, opinions"#).test(prompts.answerSystem))
    #expect(JSRegex(#"commit to a deadline or \w+ time[\s\S]*?neither accept nor refuse[\s\S]*?output only <skip/>"#).test(prompts.answerSystem))
    #expect(JSRegex(#"is an update, notification or request for the whole channel \(an app's or a bot's\s+post too\)"#).test(prompts.answerSystem))
    #expect(JSRegex(#""to" "other":[\s\S]*?an update, announcement, request or notification for the whole channel"#).test(prompts.routeSystem))
    #expect(JSRegex(#""to" "anyone": a question to the whole channel, for no one in particular\."#).test(prompts.routeSystem))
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

  @Test("router: parse route + to, fall back to deep with no addressee")
  func router() {
    #expect(Router.parse(#"{"route":"quick","to":"owner"}"#) == Route(route: .quick, to: .owner))
    #expect(Router.parse(#"sure: {"route":"deep","to":" Other "}"#) == Route(route: .deep, to: .other))
    #expect(Router.parse(#"{"route":"quick","to":"the owner"}"#) == Route(route: .quick, to: .unknown))
    #expect(Router.parse("nonsense") == Route(route: .deep, to: .unknown))
    #expect(CoreText.stripMentions("<@U0FAKEUSER1|Alex> <https://x/pull/7|pull/7> 다시 돌려") == "<https://x/pull/7|pull/7> 다시 돌려")
  }
}
