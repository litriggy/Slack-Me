// Agent C: Core.respond end to end over fakes (no TS test covers respond; core.ts is the reference).
import Foundation
import SlackMeCore
import SlackMeTesting
import Testing

private func line(_ user: String, _ text: String, _ ts: String, bot: Bool = false) -> ThreadLine { ThreadLine(user: user, text: text, ts: ts, isBot: bot) }

@BotActor
private func ask(
  _ core: Core, reason: TriggerReason = .mention, requester: String = "U0FAKECOLL1", text: String = "<@U0FAKEOWNER> staging 주소가 뭐예요?",
  ts: String = "1700000100.000100", thread: [ThreadLine]? = nil, react: (@BotActor @Sendable () async throws -> Void)? = nil,
  ownerAnswered: Bool = false, burst: Bool = false, together: Int = 0
) async throws -> RespondResult {
  try await core.respond(
    RespondInput(
      channel: "C0FAKECHAN1", threadTs: ts, messageTs: ts, requester: requester, reason: reason, thread: thread ?? [line("colleague-FAKE", text, ts)], react: react,
      ownerAnswered: ownerAnswered, burst: burst, together: together))
}

/// Records the reaction and the answer run in order.
private final class Order: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []
  func add(_ s: String) { lock.withLock { items.append(s) } }
  var all: [String] { lock.withLock { items } }
}

@Suite("Core.respond")
@BotActor
struct RespondTests {
  @Test("in scope, quick: the quick model answers with the pack's tools, the reply is styled and posted")
  func quickAnswer() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    llm.onAnswer { _ in ModelOutput(text: "<reply>**넵** staging은 `https://staging.example.com` 이에요\n근거: docs\n기준: repo@abc</reply>", costUsd: 0.0125) }
    let knowledge = FakeKnowledgeService()
    knowledge.samples = ["넵넵", "오후에 볼게요"]
    let logs = LogLines()
    let core = try makeCore(root, llm: llm, knowledge: knowledge, log: logs.log)
    let cfg = try root.config()
    let r = try await ask(core)
    #expect(r.status == .posted)
    #expect(r.posts == [OutPost(text: "넵 staging은 `https://staging.example.com` 이에요")])
    #expect(r.route == "quick")
    #expect(r.model == cfg.answer.quickModel)
    #expect(r.costUsd == 0.0125)
    let req = try #require(llm.answerRequests.first)
    #expect(req.model == cfg.answer.quickModel && req.effort == cfg.answer.quickEffort && req.timeoutSec == cfg.answer.timeoutSec && req.packTools)
    #expect(req.system == (try fixturePrompts(root)).answerSystem)
    #expect(jsIncludes(req.prompt, "Trigger: mention") && jsIncludes(req.prompt, "You are Alex (\"the owner\")"))
    #expect(jsIncludes(req.prompt, "- repos/example-repo: example-org/example-repo@main 1a2b3c4 (2026-01-14)"))
    #expect(jsIncludes(req.prompt, "<owner_voice_samples>") && jsIncludes(req.prompt, "- 오후에 볼게요"))
    #expect(logs.contains("[answer] 1700000100.000100 quick(\(cfg.answer.quickModel)) cost=$0.013"), "\(logs.lines)")
    // the two gates ran tool-less with their own prompts, 60 s; the scope gate on haiku, the router on routerModel
    let quick = llm.quickRequests
    #expect(quick.count == 2)
    let scope = try #require(quick.first { jsIncludes($0.prompt, "Classify the latest message.") })
    #expect(scope.model == "haiku" && scope.timeoutSec == 60)
    #expect(scope.prompt == "<slack_thread>\ncolleague-FAKE: <@U0FAKEOWNER> staging 주소가 뭐예요?\n</slack_thread>\nClassify the latest message.")
    #expect(!jsIncludes(scope.system, "{APPROVER}") && jsIncludes(scope.system, "\"Alex\""))
    let route = try #require(quick.first { jsIncludes($0.prompt, "Route the latest message.") })
    #expect(route.model == cfg.answer.routerModel)
    #expect(!jsIncludes(route.system, "{OWNER}") && jsIncludes(route.system, "Alex's bot"))
  }

  @Test("an answer goes out without the bot's own secrets or any secret shape, in both formats; the log names what and where, never the value")
  func answerRedacted() async throws {
    // A key value the style guard and the conversions would rewrite (** and !! and *x*), so only redacting the reply as
    // the model wrote it catches it; and a GitHub token shape.
    let secret = "FAKE**q**w*e*r!!t<y&u_i_"
    let token = FakeSecrets.githubPat
    for format in [TextFormat.markdown, .mrkdwn] {
      let root = try TempDataRoot()
      defer { root.remove() }
      let llm = FakeLLM()
      llm.gates()
      llm.onAnswer { _ in ModelOutput(text: "<reply>**키**는 \(secret) 이고 토큰은 \(token) 이에요</reply>") }
      let logs = LogLines()
      let core = try makeCore(root, llm: llm, env: ["FAKE_API_KEY": secret], format: format, log: logs.log)
      let r = try await ask(core)
      let text = r.posts.map(\.text).joined(separator: "\n")
      #expect(r.status == .posted)
      #expect(!jsIncludes(text, "FAKE") && !jsIncludes(text, "_pat_") && jsIncludes(text, "[redacted]"), "\(format): \(text)")
      #expect(logs.contains("[egress] 비밀값으로 보이는 부분을 가리고 보냄 (known-secret, token-pattern) 1700000100.000100"), "\(logs.lines)")
      #expect(!logs.lines.contains { jsIncludes($0, "FAKE**") || jsIncludes($0, "_pat_") }, "the log never holds the value")
    }
  }

  @Test("out of scope: only a personal question asked straight at the owner is refused; off topic and passive triggers stay silent")
  func scopeGate() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let prompts = try fixturePrompts(root)
    let llm = FakeLLM()
    llm.gates(scope: "off_topic")
    let core = try makeCore(root, llm: llm)
    let offTopic = try await ask(core)
    #expect(offTopic == RespondResult(status: .skipped, note: "off_topic"), "no canned refusal under the owner's name")
    let silent = try await ask(core, reason: .question, ts: "1700000200.000100")
    #expect(silent == RespondResult(status: .skipped, note: "off_topic"))
    llm.gates(scope: "personal")
    let personal = try await ask(core, ts: "1700000300.000100")
    #expect(personal == RespondResult(status: .refused, posts: [OutPost(text: prompts.refusalPersonal)], note: "personal"))
    let passivePersonal = try await ask(core, reason: .question, ts: "1700000400.000100")
    #expect(passivePersonal == RespondResult(status: .skipped, note: "personal"))
    #expect(llm.answerRequests.isEmpty, "the answer model never ran")
  }

  @Test("a scope failure fails closed (off_topic, nothing posted), a router failure means deep with no line")
  func gateFailures() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let logs = LogLines()
    let llm = FakeLLM()
    llm.onQuick { _ in throw BotError("claude 실행 실패: spawn claude ENOENT") }
    let core = try makeCore(root, llm: llm, log: logs.log)
    let r = try await ask(core)
    #expect(r == RespondResult(status: .skipped, note: "off_topic"))
    #expect(logs.contains("[scope] 분류 실패 → off_topic 처리: claude 실행 실패: spawn claude ENOENT"))
    #expect(logs.contains("[route] 분류 실패 → deep: claude 실행 실패: spawn claude ENOENT"))
  }

  @Test("duplicate deliveries and messages the owner already answered are not answered")
  func duplicateAndOwnerAnswered() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    llm.onAnswer { _ in ModelOutput(text: "<reply>넵</reply>") }
    let core = try makeCore(root, llm: llm)
    #expect(try await ask(core).status == .posted)
    #expect(try await ask(core).status == .duplicate)
    let owner = try await ask(core, ts: "1700000500.000100", ownerAnswered: true)
    #expect(owner == RespondResult(status: .skipped, note: "owner-answered"))
    #expect(llm.answerRequests.count == 1)
  }

  @Test("deep: the strongest model with deep effort; the 🤖 reaction is done before the answer returns, no text line")
  func deepWithReaction() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let cfg = try root.config()
    let order = Order()
    let llm = FakeLLM()
    llm.gates(route: #"{"route":"deep","to":"owner"}"#)
    llm.onAnswer { _ in
      order.add("answer")
      return ModelOutput(text: "<reply>정리했어요</reply>")
    }
    let core = try makeCore(root, llm: llm)
    let r = try await ask(core, react: {
      try await Task.sleep(for: .milliseconds(20))
      order.add("react")
    })
    #expect(r.status == .posted && r.route == "deep" && r.model == cfg.answer.model)
    #expect(llm.answerRequests.first?.effort == cfg.answer.deepEffort)
    #expect(order.all.contains("react"), "the reaction finished before respond returned: \(order.all)")
    #expect(r.posts.map(\.text) == ["정리했어요"], "the answer only, no 'on it' line")
    // a teammate's reply for the owner on the deep route gets it too; a quick answer never does
    let passive = Order()
    _ = try await ask(core, reason: .thread, ts: "1700000600.000100", react: { passive.add("react") })
    #expect(passive.all == ["react"])
    llm.gates(route: #"{"route":"quick","to":"owner"}"#)
    let none = Order()
    _ = try await ask(core, ts: "1700000700.000100", react: { none.add("react") })
    #expect(none.all.isEmpty)
    // a reaction that fails is logged; the answer still goes out
    llm.gates(route: #"{"route":"deep","to":"owner"}"#)
    let failed = try await ask(core, ts: "1700000800.000100", react: { throw BotError("FAKE refused") })
    #expect(failed.status == .posted)
  }

  @Test("the router sees his lines and the bot's under his name and every mention as @name; the scope gate sees the thread as read")
  func routerView() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    llm.onAnswer { _ in ModelOutput(text: "<reply>네 맞아요</reply>") }
    let core = try makeCore(root, llm: llm)
    let ts = "1700000300.000100"
    let thread = [
      ThreadLine(user: "alex-handle-FAKE", text: "스테이징 배포했어요", ts: "1700000200.000100", fromOwner: true),
      ThreadLine(user: "alex-handle-FAKE", text: "주소는 example-staging-FAKE예요", ts: "1700000250.000100", isBot: true, fromOwner: true),
      ThreadLine(user: "colleague-FAKE", text: "<@U0FAKEOWNER|alex-handle-FAKE> <@U0FAKEPAT1|pat> 둘 중 누가 키 갖고 있어요? <@U0FAKEOTHR>", ts: ts),
    ]
    _ = try await ask(core, reason: .thread, ts: ts, thread: thread)
    let route = try #require(llm.quickRequests.first { $0.prompt.hasSuffix("Route the latest message.") })
    #expect(
      route.prompt == """
        <slack_thread>
        Alex: 스테이징 배포했어요
        (bot) Alex: 주소는 example-staging-FAKE예요
        colleague-FAKE: @Alex @pat 둘 중 누가 키 갖고 있어요? @U0FAKEOTHR
        </slack_thread>
        Route the latest message.
        """)
    let scope = try #require(llm.quickRequests.first { $0.prompt.hasSuffix("Classify the latest message.") })
    #expect(scope.prompt.contains("alex-handle-FAKE: 스테이징 배포했어요") && scope.prompt.contains("<@U0FAKEOWNER|alex-handle-FAKE>"), "the scope gate's view is unchanged")
  }

  @Test("a teammate's message that @-mentions only other people is theirs: skipped before any model run; a DM never is")
  func othersOnly() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    let core = try makeCore(root, llm: llm)
    for (reason, ts) in [(TriggerReason.followup, "1700000410.000100"), (.thread, "1700000420.000100"), (.question, "1700000430.000100")] {
      let r = try await ask(core, reason: reason, text: "<@U0FAKEPAT1|pat> 이 PR 리뷰 부탁드려요", ts: ts)
      #expect(r.status == .skipped && r.note == "not-for-owner", "\(reason)")
    }
    #expect(llm.quickRequests.isEmpty && llm.answerRequests.isEmpty, "no model run at all")
    llm.onAnswer { _ in ModelOutput(text: "<reply>네 그분께 물어보셔도 돼요</reply>") }
    let dm = try await ask(core, reason: .dm, text: "<@U0FAKEPAT1|pat> 한테 물어봐도 돼요?", ts: "1700000500.000100")
    #expect(dm.status == .posted)
  }

  @Test("not for the owner: skipped silently before any reaction or answer; no addressee holds back passive triggers only")
  func notForOwner() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates(route: #"{"route":"deep","to":"other"}"#)
    llm.onAnswer { _ in ModelOutput(text: "<reply>staging은 example-staging-FAKE에 있어요</reply>") }
    let core = try makeCore(root, llm: llm)
    let reacted = Order()
    let r = try await ask(core, reason: .followup, text: "업데이트 공유드려요 Pat 확인하셨지요?", react: { reacted.add("react") })
    #expect(r.status == .skipped && r.note == "not-for-owner" && r.posts.isEmpty)
    #expect(llm.answerRequests.isEmpty && reacted.all.isEmpty)
    // a cc mention for someone else stays out too
    let cc = try await ask(core, ts: "1700000900.000100")
    #expect(cc.status == .skipped && cc.note == "not-for-owner")
    // the router gave no addressee: a passive trigger stays out, an explicit mention is answered
    llm.gates(route: #"{"route":"quick"}"#)
    let unknown = try await ask(core, reason: .thread, ts: "1700001000.000100")
    #expect(unknown.status == .skipped && unknown.note == "no-addressee")
    let mention = try await ask(core, ts: "1700001100.000100")
    #expect(mention.status == .posted)
    #expect(llm.answerRequests.count == 1)
  }

  @Test("they went on right away: the earlier message is claimed and skipped before any model run or reaction")
  func burstSkip() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    let core = try makeCore(root, llm: llm)
    let reacted = Order()
    let r = try await ask(core, reason: .thread, text: "Alex 캐시 설정 한번 봐주세요", react: { reacted.add("react") }, burst: true)
    #expect(r == RespondResult(status: .skipped, note: "burst"))
    #expect(llm.quickRequests.isEmpty && llm.answerRequests.isEmpty && reacted.all.isEmpty)
    #expect(try await ask(core, reason: .thread, burst: true).status == .duplicate, "claimed: the next tick does not try it again")
  }

  @Test("burst and goesOnFrom: the same person's lines next to each other, within 90 s, for passive replies and DMs only, never his own")
  func burstRules() {
    let me = "U0FAKECOLL1", owner = "U0FAKEOWNER", ts = "1700000100.000100"
    func burst(_ later: [(user: String, ts: String, text: String)], reason: TriggerReason = .thread, requester: String = "U0FAKECOLL1") -> Bool {
      CoreText.burst(reason: reason, requester: requester, ownerId: owner, messageTs: ts, later: later)
    }
    #expect(burst([(user: me, ts: "1700000104.000100", text: "로그도 붙였어요")]))
    #expect(burst([(user: me, ts: "1700000189.000100", text: "<@U0FAKEOWNER> 이것도요")], reason: .dm), "within 90 s, mentioning only the owner")
    #expect(burst([(user: me, ts: "1700000104.000100", text: "그리고요")], reason: .followup))
    #expect(!burst([(user: me, ts: "1700000191.000100", text: "늦게")]), "past 90 s")
    #expect(!burst([(user: "U0FAKEPAT1", ts: "1700000104.000100", text: "저도요"), (user: me, ts: "1700000105.000100", text: "네")]), "someone came between")
    #expect(!burst([(user: me, ts: "1700000104.000100", text: "<@U0FAKEPAT1> 이것도 봐줘")]), "the next one is for someone else")
    #expect(!burst([(user: me, ts: "1700000104.000100", text: "네")], reason: .mention) && !burst([(user: me, ts: "1700000104.000100", text: "네")], reason: .question))
    #expect(!burst([(user: owner, ts: "1700000104.000100", text: "그리고")], requester: owner), "never his own")
    #expect(!burst([]))
    for closing in ["감사합니다!", "넵넵 감사합니다~", "부탁드려요 :pray:", "🙏", "ㅎㅎ", "", "<@U0FAKEOWNER> 감사합니다!"] {
      #expect(!burst([(user: me, ts: "1700000104.000100", text: closing)]), "a closing line does not hold the message back: \(closing)")
    }
    func on(_ earlier: [(user: String, ts: String, text: String)], text: String = "로그도 붙였어요", reason: TriggerReason = .thread, requester: String = "U0FAKECOLL1") -> Int {
      CoreText.goesOnFrom(reason: reason, requester: requester, ownerId: owner, messageTs: ts, text: text, earlier: earlier)
    }
    let a = (user: me, ts: "1700000040.000100", text: "캐시 설정 봐주세요"), b = (user: me, ts: "1700000099.000100", text: "그리고 이것도요")
    #expect(on([a, b]) == 2, "a chain, each within 90 s of the next")
    #expect(on([(user: me, ts: "1700000001.000100", text: "캐시 설정 봐주세요"), b]) == 1, "the chain breaks past 90 s")
    #expect(on([a, (user: me, ts: "1700000099.000100", text: "감사합니다!")]) == 1, "the line before a closing one was answered on its own")
    #expect(on([a, b], text: "감사합니다!") == 0, "a closing line goes on from nothing: it is read alone")
    #expect(on([a, (user: me, ts: "1700000099.000100", text: "<@U0FAKEPAT1> 이건 봐주세요")]) == 1, "a line for someone else ends the run")
    #expect(on([(user: me, ts: "1700000090.000100", text: "a"), (user: "U0FAKEPAT1", ts: "1700000095.000100", text: "b")]) == 0, "someone else's line is last")
    #expect(on([b], reason: .mention) == 0 && on([(user: owner, ts: "1700000099.000100", text: "그리고")], requester: owner) == 0)
  }

  @Test("isFiller: thanks, acknowledgements, a closing please, laughter and emoji only; anything with content is not")
  func fillerLines() {
    for s in [
      "감사합니다!", "감사해요~", "넵넵 감사합니다", "고마워요 ㅎㅎ", "thanks!", "Thank you", ":pray:", "🙏🙏", "ㅋㅋㅋ", "부탁드립니다", "넵!", " ",
      "<@U0FAKEOWNER> 감사합니다!", "잘 부탁드립니다~", "수고하셨습니다!",
    ] {
      #expect(CoreText.isFiller(s), "\(s)")
    }
    for s in ["로그도 붙였어요", "감사합니다! 근데 하나만 더요", "1", "https://example.com/pr/7", "ok 7번 PR도요", "네 그 브랜치요"] {
      #expect(!CoreText.isFiller(s), "\(s)")
    }
  }

  @Test("a run of the same person's messages reaches the scope gate as one message, their lines joined")
  func scopeReadsTheRun() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    let core = try makeCore(root, llm: llm)
    let thread = [
      line("Pat", "배포 끝났어요", "1700000090.000100"), line("colleague-FAKE", "캐시 설정 한번 봐주세요", "1700000099.000100"),
      line("colleague-FAKE", "로그도 붙였어요", "1700000100.000100"),
    ]
    _ = try await ask(core, reason: .thread, thread: thread, together: 1)
    let scope = try #require(llm.quickRequests.first { $0.prompt.hasSuffix("Classify the latest message.") }?.prompt)
    #expect(
      scope == "<slack_thread>\nPat: 배포 끝났어요\ncolleague-FAKE: 캐시 설정 한번 봐주세요\n로그도 붙였어요\n</slack_thread>\nClassify the latest message.",
      "\(scope)")
    let alone = try await { () -> String in
      let llm2 = FakeLLM()
      llm2.gates()
      let root2 = try TempDataRoot()
      defer { root2.remove() }
      _ = try await ask(try makeCore(root2, llm: llm2), reason: .thread, thread: thread)
      return try #require(llm2.quickRequests.first { $0.prompt.hasSuffix("Classify the latest message.") }?.prompt)
    }()
    #expect(jsIncludes(alone, "colleague-FAKE: 캐시 설정 한번 봐주세요\ncolleague-FAKE: 로그도 붙였어요\n"), "without a run, lines stay apart")
  }

  @Test("an answer run that fails: the error text for explicit calls, silence for passive ones")
  func answerFailure() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    llm.onAnswer { _ in throw BotError("claude 실패 (1)") }
    let core = try makeCore(root, llm: llm)
    #expect(try await ask(core) == RespondResult(status: .error, posts: [OutPost(text: AnswerText.error)]))
    #expect(try await ask(core, reason: .dm, ts: "1700000800.000100") == RespondResult(status: .error))
  }

  @Test("skip, private terms, and the reply body (old footers dropped; mrkdwn for the mrkdwn format)")
  func gatesAfterAnswer() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let prompts = try fixturePrompts(root)
    let llm = FakeLLM()
    llm.gates()
    llm.onAnswer { _ in ModelOutput(text: "<skip/>", costUsd: 0.5) }
    let core = try makeCore(root, llm: llm, env: ["PRIVATE_TERMS": "zzsecretprojectzz, ab"])
    #expect(try await ask(core) == RespondResult(status: .skipped, costUsd: 0.5))
    llm.onAnswer { _ in ModelOutput(text: "<reply>그건 ZZSecretProjectZZ 얘기네요</reply>") }
    let blocked = try await ask(core, ts: "1700000900.000100")
    #expect(blocked == RespondResult(status: .refused, posts: [OutPost(text: prompts.refusalPersonal)], note: "private-term"))
    // the mrkdwn format (not used by either Swift transport) converts markdown for Slack
    let mrkdwn = try makeCore(root, llm: llm, format: .mrkdwn)
    llm.onAnswer { _ in ModelOutput(text: "<reply>## 제목\n**굵게** [링크](https://example.com)\n_기준: repo@abc_</reply>") }
    let r = try await ask(mrkdwn, ts: "1700001000.000100")
    #expect(r.posts == [OutPost(text: "*제목*\n굵게 <https://example.com|링크>")])
  }

  @Test("a PR review request is handed off; declined (or no handler) says why instead of the reply")
  func reviewHandOff() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    llm.onAnswer { _ in
      ModelOutput(text: #"<reply>넵 리뷰 시작할게요</reply><action>{"type":"pr_review","repo":"example-org/example-repo","number":7,"rerun":true}</action>"#)
    }
    let core = try makeCore(root, llm: llm)
    let text = "<@U0FAKEOWNER|Alex> <https://github.com/example-org/example-repo/pull/7|pull/7> 다시 돌려"
    let none = try await ask(core, text: text)
    #expect(none.posts == [OutPost(text: "PR 리뷰는 지금 이 경로로는 못 해요")] && none.note == "review-declined" && none.route == nil)
    var seen: [ReviewRequest] = []
    core.onReviewRequest = { req in
      seen.append(req)
      return .ok
    }
    let ok = try await ask(core, text: text, ts: "1700001100.000100")
    #expect(ok.status == .posted && ok.posts == [OutPost(text: "넵 리뷰 시작할게요")])
    #expect(
      seen == [
        ReviewRequest(
          repo: "example-org/example-repo", number: 7, requester: "U0FAKECOLL1", channel: "C0FAKECHAN1", threadTs: "1700001100.000100",
          request: "<https://github.com/example-org/example-repo/pull/7|pull/7> 다시 돌려", force: true)
      ])
    core.onReviewRequest = { _ in .declined("이 레포는 리뷰 대상이 아니에요.") }
    let declined = try await ask(core, text: text, ts: "1700001200.000100")
    #expect(declined.posts == [OutPost(text: "이 레포는 리뷰 대상이 아니에요")])
  }

  @Test("pack actions after the reply: one post each, in order; types no pack handles are never proposed")
  func actionsAfterReply() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let llm = FakeLLM()
    llm.gates()
    llm.onAnswer { _ in
      ModelOutput(text: #"<reply>넵 보낼게요</reply><action>{"type":"fake_ping","n":1}</action><action>{"type":"fake_ping","n":2}</action>"#)
    }
    let core = try makeCore(root, llm: llm, pack: FakePack(), ids: IdSequence())
    let r = try await ask(core)
    #expect(r.posts.map(\.text) == ["넵 보낼게요", "please approve #a0000001 (preflight ok for 1) from <@U0FAKECOLL1>", "please approve #a0000002 (preflight ok for 2) from <@U0FAKECOLL1>"])
    #expect(r.posts.map(\.approvalId) == [nil, "a0000001", "a0000002"])
    // a pack that is down: logged, "`#-` 실행 못 했어요", and no half-made approval stays pending
    let down = try makeCore(root, llm: llm, pack: ThrowingPack(), ids: IdSequence(prefix: "d"))
    let r2 = try await ask(down, ts: "1700001300.000100")
    #expect(r2.posts.map(\.text) == ["넵 보낼게요", "`#-` 실행 못 했어요", "`#-` 실행 못 했어요"])
    #expect(down.approvals.get("d0000001")?.status == .failed)
  }
}

/// A pack whose host dies after the approval is created (approvalRequest throws).
private final class ThrowingPack: Pack, Sendable {
  private let base = FakePack()
  var info: PackDescription { base.info }
  var actionTypes: [String] { base.actionTypes }
  func health() async throws -> PackHealth { PackHealth() }
  func parseAction(_ obj: JSObject) async throws -> ParseActionResult { try await base.parseAction(obj) }
  func describeAction(_ a: ActionRecord) async throws -> String? { try await base.describeAction(a) }
  func actionAmount(_ a: ActionRecord) async throws -> String? { try await base.actionAmount(a) }
  func actionKey(_ a: JSONValue) async throws -> String? { try await base.actionKey(a) }
  func policy(_ a: ActionRecord) async throws -> [String] { [] }
  func notReady(_ a: ActionRecord) async throws -> String? { nil }
  func preflight(_ a: ActionRecord) async throws -> String { "ok" }
  func autoExecute(_ a: ActionRecord) async throws -> Bool { false }
  func approvalRequest(_ r: ApprovalRequestInput) async throws -> String { throw BotError("pack host exited") }
  func alreadyDone(id: String, result: String?) async throws -> String { "already" }
  func execute(_ a: ActionRecord, id: String, dryRun: Bool) async throws -> ActionRun {
    throw PackExecuteInterrupted(reason: "host exited")
  }
}
