// Agent C: the poll loop (poll.ts) over fakes — boot shadow, a tick end to end (sealed post, cursors, threads, DMs,
// digest buffer), notification pointers, approvals, the digest, the cadence, and approvals cut off mid-run.
import Foundation
@testable import SlackMeCore
import SlackMeTesting
import Testing

private let OWNER = "U0FAKEOWNER"
private let T0 = 1_700_000_000_000  // cursor "1700000000"
private let liveEnv = ["POST_MODE": "live", "APPROVER_USER_ID": OWNER, "APPROVER_NAME": "Alex"]

/// One scratch bot: the fixture data root, fakes for every part.
@BotActor
private final class Bot {
  let root: TempDataRoot
  let slack = FakeSlack()
  let llm = FakeLLM()
  let knowledge = FakeKnowledgeService()
  let review = FakeReviewService()
  let clock = FakeClock(T0)
  let logs = LogLines()
  let repos = FakeRepos()
  var loop: PollLoop!

  init(env: [String: String] = liveEnv, pack: any Pack = NoPack(), guardProblems: [String] = [], cfg mutate: (inout Config) -> Void = { _ in }) async throws {
    root = try TempDataRoot()
    var cfg = try root.config()
    mutate(&cfg)
    let parts = BotParts(
      reader: slack, poster: slack, quick: llm, answer: llm, pack: pack, guardCheck: FakeGuardSelfCheck(guardProblems), knowledge: knowledge,
      review: review, repos: repos, clock: clock)
    loop = try await PollLoop.boot(cfg: cfg, paths: root.paths, env: root.env(env), parts: parts, log: logs.log)
    llm.gates()
    llm.onAnswer { _ in ModelOutput(text: "<reply>넵 staging은 여기예요</reply>") }
  }

  func message(_ channel: String = "C0FAKECHAN1", ts: String = "1700000100.000100", threadTs: String? = nil, user: String = "U0FAKECOLL1", text: String) -> SlackMessage {
    SlackMessage(
      channel: channel, ts: ts, threadTs: threadTs, user: user, userName: user == OWNER ? "Alex" : "colleague-FAKE", text: text,
      permalink: "https://example.slack.com/archives/\(channel)/p\(jsReplaceFirst(ts, ".", ""))")
  }

  func state() -> JSONValue { (try? JSONParser.parse(try FS.readText(root.paths.state("poll.json")))) ?? .null }
  func activity() -> [JSONValue] {
    ((try? FS.readText(root.paths.state("activity.jsonl"))) ?? "").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
  }
  func text(_ name: String) -> String { (try? FS.readText(root.paths.state(name))) ?? "" }
}

@Suite("poll loop", .serialized)
@BotActor
struct PollLoopTests {
  @Test("boot: shadow when postMode says so, when a guard check fails, or when the pack is unusable; dry runs then")
  func bootShadow() async throws {
    let live = try await Bot()
    defer { live.root.remove() }
    #expect(!live.loop.shadow && !live.loop.core.dryRun)
    #expect(live.review.started?.shadow == false && live.review.started?.ownerId == OWNER)

    let config = try await Bot(env: ["APPROVER_USER_ID": OWNER])  // the fixture config says postMode "shadow"
    defer { config.root.remove() }
    #expect(config.loop.shadow && config.loop.core.dryRun)

    let guarded = try await Bot(guardProblems: ["send 가드: 종료 코드 0 (기대 2)"])
    defer { guarded.root.remove() }
    #expect(guarded.loop.shadow)
    #expect(guarded.logs.contains("[boot] 가드 점검 실패: send 가드: 종료 코드 0 (기대 2)"))

    let badConfig = try await Bot(pack: FakePack(info: PackDescription(actionTypes: ["fake_ping"], configError: "fake: 설정이 이상해요")))
    defer { badConfig.root.remove() }
    #expect(badConfig.loop.shadow && badConfig.logs.contains("[boot] 팩 설정 오류: fake: 설정이 이상해요"))

    let down = try await Bot(pack: FakePack(unavailable: "pack host exited before describe"))
    defer { down.root.remove() }
    #expect(down.loop.shadow && down.logs.contains("[boot] 팩을 쓸 수 없음: pack host exited before describe"))

    let dry = try await Bot(env: liveEnv.merging(["DRY_RUN": "1"]) { $1 })
    defer { dry.root.remove() }
    #expect(!dry.loop.shadow && dry.loop.core.dryRun)
  }

  @Test("live tick: a mention is answered — remembered, sealed in the outbox, posted — and the state moves on")
  func liveTick() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.slack.add(bot.message(text: "<@U0FAKEOWNER> staging 주소가 뭐예요?"))
    let r = try await bot.loop.tick()
    #expect(r.found == 1 && r.fresh == 1)
    let post = try #require(bot.slack.posts.first)
    #expect(bot.slack.posts.count == 1)
    #expect(post.channel == "C0FAKECHAN1" && post.threadTs == "1700000100.000100" && post.text == "넵 staging은 여기예요")
    #expect(post.sha == Outbox.digest("넵 staging은 여기예요"))
    // sealed right before the post: one outbox entry for exactly this text and thread (the quick answer's 🤖 is its own)
    let outbox = try JSONParser.parse(bot.text("outbox.json"))
    let postEntries = outbox.arrayValue?.filter { $0["kind"] != "reaction" } ?? []
    #expect(postEntries.count == 1 && postEntries.first?["sha"] == .string(post.sha) && postEntries.first?["threadTs"] == "1700000100.000100")
    #expect(bot.slack.reacted.map(\.ts) == ["1700000100.000100"] && bot.slack.reacted.allSatisfy { $0.emoji == "robot_face" }, "a quick answer gets the 🤖 too")
    // posted.jsonl: before the send (no ts), then with the ts the poster returned
    let posted = bot.text("posted.jsonl").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
    #expect(posted.count == 2 && posted[0]["ts"] == nil && posted[1]["ts"] == "1700000000.000001")
    let s = bot.state()
    #expect(s["cursor"]?["C0FAKECHAN1"] == "1700000100.000100")
    #expect(s["cursor"]?["C0FAKECHAN2"] == "1700000000" && s["cursor"]?["@dm"] == "1700000000", "first run: from now")
    #expect(s["idleStreak"] == 0)
    #expect(s["activeThreads"]?["C0FAKECHAN1:1700000100.000100"] != nil)
    #expect(s["digestBuffer"]?["C0FAKECHAN1"]?.arrayValue?.first?["author"] == "colleague-FAKE", "a knowledge channel's messages are buffered")
    let kinds = bot.activity().map { "\($0["kind"]?.stringValue ?? "")/\($0["status"]?.stringValue ?? "")" }
    #expect(kinds.contains("post/sent") && kinds.contains("answer/posted"))
    let answer = try #require(bot.activity().first { $0["kind"] == "answer" })
    #expect(answer["reason"] == "mention" && answer["text"] == "<@U0FAKEOWNER> staging 주소가 뭐예요?" && answer["requester"] == "colleague-FAKE")
    #expect(bot.logs.contains("[answer] mention C0FAKECHAN1 1700000100.000100 → posted"))
    // nothing new next time: the idle streak grows
    let again = try await bot.loop.tick()
    #expect(again.fresh == 0 && bot.state()["idleStreak"] == 1)
    #expect(bot.knowledge.calls.contains("distill"), "learnVoice: distill every tick")
  }

  @Test("shadow tick: the would-be post goes to state/shadow.log, nothing reaches the poster or the outbox")
  func shadowTick() async throws {
    let bot = try await Bot(env: ["APPROVER_USER_ID": OWNER])
    defer { bot.root.remove() }
    bot.slack.add(bot.message(text: "<@U0FAKEOWNER> staging 주소가 뭐예요?"))
    _ = try await bot.loop.tick()
    #expect(bot.slack.posts.isEmpty)
    #expect(!FS.exists(bot.root.paths.state("outbox.json")))
    let log = bot.text("shadow.log")
    #expect(log == "\n===== \(jsISOString(T0)) C0FAKECHAN1 thread=1700000100.000100\n넵 staging은 여기예요\n", "\(log)")
    #expect(bot.activity().contains { $0["kind"] == "post" && $0["status"] == "shadow" && $0["shadow"] == true })
  }

  @Test("DMs: answered in place (top level), with the DM so far as the context")
  func dm() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.slack.add(bot.message("D0FAKEDM001", ts: "1700000050.000100", text: "어제 얘기한 거요"))
    bot.slack.add(bot.message("D0FAKEDM001", text: "staging 주소 알려줘"))
    _ = try await bot.loop.tick()
    let post = try #require(bot.slack.posts.first)
    #expect(post.channel == "D0FAKEDM001" && post.threadTs == "", "a top-level reply")
    let prompt = try #require(bot.llm.answerRequests.last?.prompt)
    #expect(jsIncludes(prompt, "어제 얘기한 거요") && jsIncludes(prompt, "Trigger: dm"))
    #expect(bot.state()["cursor"]?["@dm"] == "1700000100.000100", "DMs share one cursor")
    #expect(bot.state()["digestBuffer"]?["D0FAKEDM001"] == nil, "DMs never become team knowledge")
    #expect(bot.state()["activeThreads"]?.objectValue?.isEmpty ?? true, "no thread to remember for a top-level DM")
  }

  @Test("an untagged reply in the owner's thread is a 'thread' trigger; threads without him are checked once")
  func ownerThreads() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.slack.add(bot.message(ts: "1700000050.000100", user: OWNER, text: "배포 일정 정리 중이에요"))
    bot.slack.add(bot.message(ts: "1700000100.000100", threadTs: "1700000050.000100", text: "이거 어느 브랜치예요?"))
    bot.slack.add(bot.message(ts: "1700000200.000100", threadTs: "1700000150.000100", text: "다른 스레드 얘기"))
    bot.slack.add(bot.message(ts: "1700000150.000100", user: "U0FAKECOLL2", text: "저희끼리 얘기"))
    _ = try await bot.loop.tick()
    #expect(bot.slack.posts.map(\.threadTs) == ["1700000050.000100"], "only the owner's thread is answered")
    #expect(jsIncludes(bot.llm.answerRequests.first?.prompt ?? "", "Trigger: thread"))
    let s = bot.state()
    #expect(s["ownerThreads"]?["C0FAKECHAN1:1700000050.000100"] != nil, "marked from the search itself")
    #expect(s["threadChecked"]?["C0FAKECHAN1:1700000150.000100"] != nil, "a thread without him: negative cache")
    #expect(bot.knowledge.captured.map(\.text) == ["배포 일정 정리 중이에요"], "his own channel message feeds owner memory")
  }

  @Test("a notification pointer is read directly and answered; the next search does not answer it again")
  func exactSignal() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    let m = bot.message(text: "<@U0FAKEOWNER> 지금 봐줄 수 있어요?")
    bot.slack.add(m)
    bot.loop.onSignal(SignalRef(channel: "C0FAKEOTHR1", ts: m.ts))
    #expect(bot.loop.exactQueue.isEmpty, "not an allowlisted target")
    bot.loop.onSignal(SignalRef(channel: m.channel, ts: m.ts, user: "U0FAKECOLL1"))
    bot.loop.onSignal(SignalRef(channel: m.channel, ts: m.ts))
    #expect(bot.loop.exactQueue.count == 1, "queued once")
    await bot.loop.drained()
    #expect(bot.slack.posts.count == 1 && bot.loop.exactHandled.contains("C0FAKECHAN1:\(m.ts)"))
    _ = try await bot.loop.tick()
    #expect(bot.slack.posts.count == 1 && bot.llm.answerRequests.count == 1, "handled once")
    bot.loop.onSignal(SignalRef(channel: m.channel, ts: "1700000090.000100"))
    #expect(bot.logs.contains("[signal] 알림 수신 (C0FAKECHAN1 1700000090.000100) — 이미 처리한 메시지라 건너뜀"))
    // a pointer to nothing: back to searching, with a recheck
    bot.loop.onSignal(SignalRef(channel: m.channel, ts: "1700000300.000100"))
    await bot.loop.drained()
    #expect(bot.logs.contains("[signal] C0FAKECHAN1:1700000300.000100 를 바로 읽지 못함 — 검색으로 확인"))
    #expect(bot.loop.nextTickAt == 0 && bot.loop.recheckAt == T0 + 45_000)
    // a bare poke: search now, at most every 20 s
    bot.loop.onSignal(SignalRef(channel: m.channel))
    #expect(bot.logs.contains("[signal] 알림 수신 (C0FAKECHAN1) — 바로 검색"))
    let pokes = bot.logs.lines.filter { $0.contains("바로 검색") }.count
    bot.loop.onSignal(SignalRef(channel: m.channel))
    #expect(bot.logs.lines.filter { $0.contains("바로 검색") }.count == pokes, "collapsed")
  }

  @Test("a notification that arrives while a search runs is answered before the search returns, and only once")
  func signalDuringSearch() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    let m = bot.message(text: "<@U0FAKEOWNER> 지금 봐줄 수 있어요?")
    bot.slack.add(m)
    bot.slack.holdNext("search")
    let loop = bot.loop!
    let tick = Task { @BotActor in try await loop.tick() }
    await bot.slack.whenHeld("search")
    bot.loop.onSignal(SignalRef(channel: m.channel, ts: m.ts))
    await bot.loop.drained()
    #expect(bot.slack.posts.count == 1, "answered while the search is still running")
    bot.slack.release("search")
    _ = try await tick.value
    #expect(bot.slack.posts.count == 1 && bot.llm.answerRequests.count == 1, "the search found it too: answered once")
    #expect(bot.logs.lines.filter { $0.contains("→ posted") }.count == 1)
    #expect(bot.state()["cursor"]?["C0FAKECHAN1"] == .string(m.ts), "the search still moves the cursor past it")
  }

  @Test("answer.maxConcurrent 1: a notified message waits while the tick answers another, then is answered once")
  func oneAnswerAtATime() async throws {
    let bot = try await Bot(cfg: { $0.answer.maxConcurrent = 1 })
    defer { bot.root.remove() }
    let a = bot.message(text: "<@U0FAKEOWNER> 첫 번째 질문이요")
    let b = bot.message(ts: "1700000200.000100", text: "<@U0FAKEOWNER> 두 번째 질문이요")
    bot.slack.add(a)
    bot.slack.add(b)
    bot.slack.holdNext("post")  // the tick's answer to a stays in flight
    let loop = bot.loop!
    let tick = Task { @BotActor in try await loop.tick() }
    await bot.slack.whenHeld("post")
    bot.loop.onSignal(SignalRef(channel: b.channel, ts: b.ts))
    for _ in 0..<200 where bot.loop.answersWaiting == 0 { await Task.yield() }
    #expect(bot.loop.answersWaiting == 1, "b's answer waits for its turn")
    #expect(bot.llm.answerRequests.count == 1, "only a's answer has started")
    bot.slack.release("post")
    await bot.loop.drained()
    _ = try await tick.value
    #expect(bot.slack.posts.map(\.threadTs) == [a.ts, b.ts], "a, then b")
    #expect(bot.llm.answerRequests.count == 2, "b is not answered again by the tick")
  }

  @Test("answer.maxConcurrent 2: another thread is answered while an answer is in flight; the same thread waits for it; busy until the last is over")
  func answersSideBySide() async throws {
    let bot = try await Bot(cfg: { $0.answer.maxConcurrent = 2 })
    defer { bot.root.remove() }
    let a = bot.message(text: "<@U0FAKEOWNER> 첫 번째 질문이요")
    bot.slack.add(a)
    bot.slack.holdNext("post")  // the tick's answer to a stays in flight
    let loop = bot.loop!
    let tick = Task { @BotActor in try await loop.tick() }
    await bot.slack.whenHeld("post")
    let b = bot.message(ts: "1700000200.000100", text: "<@U0FAKEOWNER> 두 번째 질문이요")
    bot.slack.add(b)
    bot.loop.onSignal(SignalRef(channel: b.channel, ts: b.ts))
    for _ in 0..<2000 where bot.slack.posts.isEmpty || bot.loop.answersRunning > 1 { await Task.yield() }
    #expect(bot.slack.posts.map(\.threadTs) == [b.ts], "b is answered while a's answer is in flight")
    #expect(bot.loop.answersRunning == 1, "b's answer is over, a's is not")
    let busy = try JSONParser.parse(try FS.readText(bot.root.paths.state("health.json")))["busy"]
    #expect(busy?["kind"] == "answer", "a still runs: busy stays until the last answer is over")
    let c = bot.message(ts: "1700000300.000100", threadTs: a.ts, text: "<@U0FAKEOWNER> 하나 더 물어보면요")
    bot.slack.add(c)
    bot.loop.onSignal(SignalRef(channel: c.channel, ts: c.ts, threadTs: a.ts))
    for _ in 0..<2000 where bot.loop.answersWaiting == 0 { await Task.yield() }
    #expect(bot.loop.answersWaiting == 1, "c waits: one answer per conversation")
    #expect(bot.llm.answerRequests.count == 2, "a's and b's answers only")
    bot.slack.release("post")
    await bot.loop.drained()
    _ = try await tick.value
    #expect(bot.slack.posts.map(\.threadTs) == [b.ts, a.ts, a.ts], "b, then a, then c in a's thread")
    #expect(bot.llm.answerRequests.count == 3)
  }

  @Test("answer.maxConcurrent 2: the cursor never moves past a message whose answer is still in flight")
  func cursorWaitsForEarlier() async throws {
    let bot = try await Bot(cfg: { $0.answer.maxConcurrent = 2 })
    defer { bot.root.remove() }
    let a = bot.message(text: "<@U0FAKEOWNER> 첫 번째 질문이요")
    let b = bot.message(ts: "1700000200.000100", text: "<@U0FAKEOWNER> 두 번째 질문이요")
    bot.slack.add(a)
    bot.slack.add(b)
    bot.slack.holdNext("post")  // a's answer, started first, stays in flight
    let loop = bot.loop!
    let tick = Task { @BotActor in try await loop.tick() }
    await bot.slack.whenHeld("post")
    for _ in 0..<2000 where bot.slack.posts.isEmpty || bot.loop.answersRunning > 1 { await Task.yield() }
    #expect(bot.slack.posts.map(\.threadTs) == [b.ts], "b is answered beside a")
    #expect(bot.loop.answersRunning == 1, "b's answer is over, a's is not")
    let cursor = bot.state()["cursor"]?["C0FAKECHAN1"]?.stringValue ?? ""
    #expect(jsCompare(cursor, a.ts) < 0, "not past a while a is in flight (cursor \(cursor))")
    bot.slack.release("post")
    _ = try await tick.value
    #expect(bot.state()["cursor"]?["C0FAKECHAN1"] == .string(b.ts), "past both once a is over")
  }

  @Test("answer.maxConcurrent 2: a message a notification is answering holds the cursor until that answer is over")
  func cursorWaitsForNotified() async throws {
    let bot = try await Bot(cfg: { $0.answer.maxConcurrent = 2 })
    defer { bot.root.remove() }
    let a = bot.message(text: "<@U0FAKEOWNER> 첫 번째 질문이요")
    bot.slack.add(a)
    bot.slack.holdNext("post")  // a's answer, from its notification, stays in flight
    bot.loop.onSignal(SignalRef(channel: a.channel, ts: a.ts))
    await bot.slack.whenHeld("post")
    let b = bot.message(ts: "1700000200.000100", text: "<@U0FAKEOWNER> 두 번째 질문이요")
    bot.slack.add(b)
    let loop = bot.loop!
    let tick = Task { @BotActor in try await loop.tick() }
    for _ in 0..<2000 where bot.slack.posts.isEmpty || bot.loop.answersRunning > 1 { await Task.yield() }
    #expect(bot.slack.posts.map(\.threadTs) == [b.ts], "the tick answers b; a is the notification's")
    let cursor = bot.state()["cursor"]?["C0FAKECHAN1"]?.stringValue ?? ""
    #expect(jsCompare(cursor, a.ts) < 0, "not past a while its answer is in flight (cursor \(cursor))")
    bot.slack.release("post")
    await bot.loop.drained()
    _ = try await tick.value
    #expect(bot.state()["cursor"]?["C0FAKECHAN1"] == .string(b.ts), "past both once a is over")
    #expect(bot.llm.answerRequests.count == 2, "each answered once")
  }

  @Test("a notified message that cannot be read while a tick runs: another search right after that tick")
  func unreadableDuringTick() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.slack.holdNext("search")
    let loop = bot.loop!
    let tick = Task { @BotActor in await loop.runTick() }
    await bot.slack.whenHeld("search")
    bot.loop.onSignal(SignalRef(channel: "C0FAKECHAN1", ts: "1700000300.000100"))
    await bot.loop.drained()
    #expect(bot.logs.contains("[signal] C0FAKECHAN1:1700000300.000100 를 바로 읽지 못함 — 검색으로 확인"))
    bot.slack.release("search")
    await tick.value
    #expect(bot.loop.nextTickAt == bot.clock.nowMs(), "not the usual wait")
    await bot.loop.runTick()
    #expect(bot.loop.nextTickAt > bot.clock.nowMs(), "served: the usual wait again")
  }

  @Test("approvals: the request is posted and bound; the owner's ✅ runs it once and the result is posted")
  func approvalFlow() async throws {
    let bot = try await Bot(pack: FakePack())
    defer { bot.root.remove() }
    bot.llm.onAnswer { _ in ModelOutput(text: #"<reply>넵 보낼게요</reply><action>{"type":"fake_ping","n":2}</action>"#) }
    bot.slack.add(bot.message(text: "<@U0FAKEOWNER> ping 2개 보내주세요"))
    _ = try await bot.loop.tick()
    #expect(bot.slack.posts.count == 2)
    let pending = try #require(bot.loop.core.approvals.pending().first)
    #expect(pending.approvalMsgTs == "1700000000.000002", "bound to the posted request")
    bot.slack.setReactions(channel: "C0FAKECHAN1", ts: pending.approvalMsgTs, [Reaction(name: "white_check_mark::skin-tone-2", users: [OWNER])])
    await bot.loop.checkApprovals()
    #expect(bot.slack.posts.last?.text == "pinged 2 (#\(pending.id))")
    #expect(bot.loop.core.approvals.get(pending.id)?.status == .done)
    await bot.loop.checkApprovals()
    #expect(bot.slack.posts.count == 3, "never twice")
    #expect(bot.review.approvalChecks == 3, "review approvals are checked every time too (tick + 2)")
  }

  @Test("approvals still executing at boot: finished as failed, reported in their thread, never re-run")
  func interruptedAtBoot() async throws {
    let bot = try await Bot(pack: FakePack())
    defer { bot.root.remove() }
    let rec = Approval(
      id: "dead0001", intent: ["type": "fake_ping", "n": 9], summary: "ping 9", channel: "C0FAKECHAN1", threadTs: "1700000000.000500",
      requestMsgTs: "1700000000.000600", approvalMsgTs: "1700000000.000700", requester: "U0FAKECOLL1", createdAt: Double(T0), status: .executing)
    try FS.writeFile(bot.root.paths.state("approvals.json"), JSONWriter.stringify(["approvals": [rec.json], "spent": [:]], indent: 2))
    await bot.loop.reportInterrupted()
    let after = try #require(bot.loop.core.approvals.get("dead0001"))
    #expect(after.status == .failed && jsIncludes(after.result ?? "", "직접 확인해 주세요"))
    #expect(bot.slack.posts.map(\.text) == ["`#dead0001` 실행 중에 끊겨서 결과를 몰라요 직접 확인해 주세요"])
    #expect(bot.slack.posts.first?.threadTs == "1700000000.000500")
    #expect((bot.loop.parts.pack as? FakePack)?.calls.isEmpty == true, "never re-run")
  }

  @Test("an execute cut off mid-run: failed, ApprovalText.interrupted, not retried")
  func interruptedExecute() async throws {
    let bot = try await Bot(pack: InterruptingPack())
    defer { bot.root.remove() }
    let p = await bot.loop.core.proposal(
      RespondInput(channel: "C0FAKECHAN1", threadTs: "1.1", messageTs: "1.2", requester: OWNER, reason: .mention, thread: []),
      ActionRecord(type: "fake_ping", fields: ["n": 1]))
    #expect(JSRegex(#"^`#\w+` 실행 중에 끊겨서 결과를 몰라요 직접 확인해 주세요$"#).test(p.text), "\(p.text)")
    let id = try #require(JSRegex(#"^`#(\w+)`"#).exec(p.text)?[1])
    #expect(bot.loop.core.approvals.get(id)?.status == .failed)
    #expect(bot.loop.core.approvals.executing().isEmpty)
    #expect(bot.activity().contains { $0["kind"] == "action" && $0["status"] == "failed" })
  }

  @Test("the digest buffer goes to the knowledge digest once the interval passed, then empties")
  func digest() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.slack.add(bot.message(text: "회의는 목요일로 정했어요"))
    _ = try await bot.loop.tick()
    #expect(bot.knowledge.digested.isEmpty)
    bot.clock.advance(((try bot.root.config()).knowledge.intervalSec + 1) * 1000)
    try await bot.loop.maybeDigest()
    let d = try #require(bot.knowledge.digested.first)
    #expect(d.channelName == "<#C0FAKECHAN1>")
    #expect(
      d.items == [
        DigestItem(ts: "1700000100.000100", author: "colleague-FAKE", text: "회의는 목요일로 정했어요", link: "https://example.slack.com/archives/C0FAKECHAN1/p1700000100000100")
      ])
    #expect(bot.state()["digestBuffer"] == .object([:]) && bot.state()["lastDigestAt"] == .number(Double(bot.clock.nowMs())))
  }

  @Test("cadence: fast after news, geometric backoff to the day ceiling, nights slow; fast while an approval waits")
  func cadence() async throws {
    let bot = try await Bot(pack: FakePack())
    defer { bot.root.remove() }
    let utc = TimeZone(identifier: "UTC")!
    bot.clock.set(1_768_471_200_000)  // 2026-01-15 10:00 UTC
    #expect(bot.loop.intervalSec(idleStreak: 0, timeZone: utc) == 180)
    #expect(bot.loop.intervalSec(idleStreak: 1, timeZone: utc) == 300)
    #expect(bot.loop.intervalSec(idleStreak: 5000, timeZone: utc) == 300, "no overflow after long quiet")
    bot.review.awaiting = 1
    #expect(bot.loop.intervalSec(idleStreak: 3, timeZone: utc) == 180, "a review waiting on his ✅")
    bot.clock.set(1_768_442_400_000)  // 02:00 UTC
    #expect(bot.loop.intervalSec(idleStreak: 0, timeZone: utc) == 900, "nights stay slow, reviews or not")
    _ = try await bot.loop.core.approvals.create(
      ApprovalDraft(intent: ["type": "fake_ping", "n": 1], channel: "C0FAKECHAN1", threadTs: "1.1", requestMsgTs: "1.2", approvalMsgTs: "1.3", requester: "U0FAKECOLL1"))
    #expect(bot.loop.intervalSec(idleStreak: 0, timeZone: utc) == 180, "an approval waits")
    // the wait: at least 10 s, never past a pending recheck
    bot.loop.schedule(started: bot.clock.nowMs(), sec: 300)
    #expect(bot.loop.nextTickAt == bot.clock.nowMs() + 300_000)
    bot.loop.schedule(started: bot.clock.nowMs() - 400_000, sec: 300)
    #expect(bot.loop.nextTickAt == bot.clock.nowMs() + 10_000)
  }

  @Test("post(): only allowlisted targets; markPosts adds the old marker; a failed send is recorded and rethrown")
  func postRules() async throws {
    let bot = try await Bot(cfg: { $0.trigger.markPosts = true })
    defer { bot.root.remove() }
    await #expect(throws: BotError("허용되지 않은 채널: C0FAKEOTHR1")) { try await bot.loop.post("C0FAKEOTHR1", "1.1", "x") }
    _ = try await bot.loop.post("C0FAKECHAN1", "1.1", "안녕하세요")
    #expect(bot.slack.posts.last?.text == ":robot_face: 안녕하세요")
    bot.slack.failNext("post", BotError("MCP 호출 실패: timeout"))
    await #expect(throws: BotError("MCP 호출 실패: timeout")) { try await bot.loop.post("C0FAKECHAN1", "1.1", "다시") }
    #expect(bot.activity().contains { $0["status"] == "failed" && $0["note"] == "MCP 호출 실패: timeout" })
  }

  @Test("post(): the last redaction — a secret shape or the bot's own secret in any text is replaced before the send, logged without it")
  func postRedacts() async throws {
    let secret = "FAKEloopSecretValue0123"
    let bot = try await Bot(env: liveEnv.merging(["FAKE_TOKEN": secret]) { $1 })
    defer { bot.root.remove() }
    _ = try await bot.loop.post("C0FAKECHAN1", "1.1", "리뷰 결과 \(FakeSecrets.aws) 그리고 \(secret)")
    #expect(bot.slack.posts.last?.text == "리뷰 결과 [redacted] 그리고 [redacted]")
    #expect(bot.logs.contains("[egress] 게시 직전에 비밀값으로 보이는 부분을 가림 (known-secret, token-pattern) C0FAKECHAN1 1.1"), "\(bot.logs.lines)")
    #expect(!bot.logs.lines.contains { jsIncludes($0, secret) }, "the log never holds the value")
    #expect(!bot.activity().contains { jsIncludes($0["text"]?.stringValue ?? "", secret) }, "nor does the activity record")
  }

  @Test("review requests are queued (activity line) and wake the worker; a declined one is said")
  func reviewRequests() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    let req = ReviewRequest(repo: "example-org/example-repo", number: 7, requester: "U0FAKECOLL1", channel: "C0FAKECHAN1", threadTs: "1.1", force: true)
    #expect(bot.loop.core.onReviewRequest?(req) == .ok)
    #expect(bot.review.requests == [req] && bot.review.wakes == 1)
    bot.review.decide = { _ in .declined("대기열이 꽉 찼어요") }
    #expect(bot.loop.core.onReviewRequest?(req) == .declined("대기열이 꽉 찼어요"))
    #expect(bot.review.wakes == 1)
    let lines = bot.activity().filter { $0["kind"] == "review" }
    #expect(lines.map { $0["status"]?.stringValue } == ["queued", "declined"])
    #expect(lines.map { $0["note"]?.stringValue } == ["다시 돌리기", "대기열이 꽉 찼어요"])
  }

  @Test("background passes after a tick: chat decisions always, session memory only when enabled")
  func backgroundPasses() async throws {
    let off = try await Bot()
    defer { off.root.remove() }
    _ = try await off.loop.tick()
    for _ in 0..<20 { await Task.yield() }
    #expect(off.knowledge.calls.contains("chatDecisions") && !off.knowledge.calls.contains("sessions"))
    let on = try await Bot(cfg: { $0.sessionMemory.enabled = true })
    defer { on.root.remove() }
    _ = try await on.loop.tick()
    for _ in 0..<20 { await Task.yield() }
    #expect(on.knowledge.calls.contains("sessions"))
  }

  @Test("deep: the 🤖 goes on the message through the poster (its sealed entry used); it marks no thread, and the owner answering meanwhile still holds the answer back")
  func deepReaction() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    let outbox = Outbox(stateDir: bot.root.paths.stateDir, clock: bot.clock)  // the bot's clock: its entries are fresh
    bot.slack.useOutbox(outbox)
    bot.llm.gates(route: #"{"route":"deep","to":"owner"}"#)
    // An answer that skips: the 🤖 stays (the connector cannot take it back), no thread is marked active.
    bot.llm.onAnswer { _ in ModelOutput(text: "<skip/>") }
    let first = bot.message(text: "<@U0FAKEOWNER> 이 설계에서 락은 왜 두 번 잡아요?")
    bot.slack.add(first)
    _ = try await bot.loop.tick()
    #expect(bot.slack.reacted.map(\.ts) == [first.ts] && bot.slack.reacted.allSatisfy { $0.channel == first.channel && $0.emoji == "robot_face" })
    #expect(!outbox.hasUnusedReaction(channel: first.channel, ts: first.ts, emoji: "robot_face"), "the poster used its entry")
    #expect(bot.slack.posts.isEmpty)
    #expect(bot.state()["activeThreads"]?["C0FAKECHAN1:\(first.ts)"] == nil, "a reaction marks no thread")
    // A slow deep answer the owner answered meanwhile: the 🤖 did not commit it.
    let q = bot.message(ts: "1700000200.000100", text: "<@U0FAKEOWNER> 캐시 무효화는 언제 일어나요?")
    bot.slack.add(q)
    let slack = bot.slack
    let clock = bot.clock
    bot.llm.onAnswer { _ in
      clock.advance(31_000)
      slack.add(SlackMessage(channel: q.channel, ts: "1700000250.000100", threadTs: q.ts, user: OWNER, userName: "Alex", text: "그건 제가 설명할게요"))
      return ModelOutput(text: "<reply>배포할 때 무효화돼요</reply>")
    }
    _ = try await bot.loop.tick()
    #expect(bot.slack.reacted.map(\.ts) == [first.ts, q.ts])
    #expect(bot.slack.posts.isEmpty, "his reply stands")
    #expect(bot.activity().contains { $0["kind"] == "answer" && $0["status"] == "skipped" && $0["note"] == "owner-answered-late" })
  }

  @Test("quick: the 🤖 goes on only once the answer is sure to be posted; a quick answer that skips gets none")
  func quickReaction() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.llm.onAnswer { _ in ModelOutput(text: "<skip/>") }
    bot.slack.add(bot.message(text: "<@U0FAKEOWNER> 넵 감사합니다"))
    _ = try await bot.loop.tick()
    #expect(bot.slack.reacted.isEmpty && bot.slack.posts.isEmpty)
    bot.llm.onAnswer { _ in ModelOutput(text: "<reply>넵 staging은 여기예요</reply>") }
    let q = bot.message(ts: "1700000200.000100", text: "<@U0FAKEOWNER> staging 주소가 뭐예요?")
    bot.slack.add(q)
    _ = try await bot.loop.tick()
    #expect(bot.slack.reacted.map(\.ts) == [q.ts] && bot.slack.reacted.allSatisfy { $0.emoji == "robot_face" })
    #expect(bot.slack.posts.count == 1)
  }

  @Test("the same person's messages in a row: one answer, to the last, with the others in its context; the router takes them as one")
  func burst() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.slack.add(bot.message("D0FAKEDM001", ts: "1700000100.000100", text: "Alex 캐시 설정 한번 봐주세요"))
    bot.slack.add(bot.message("D0FAKEDM001", ts: "1700000104.000100", text: "로그도 같이 붙였어요"))
    _ = try await bot.loop.tick()
    #expect(bot.slack.posts.count == 1 && bot.llm.answerRequests.count == 1)
    let prompt = try #require(bot.llm.answerRequests.last?.prompt)
    #expect(jsIncludes(prompt, "캐시 설정 한번 봐주세요") && jsIncludes(prompt, "로그도 같이 붙였어요"))
    #expect(
      jsIncludes(
        prompt,
        "The latest message goes on from the same person's message right before it: answer them together as one message. A closing thanks or a filler line does not cancel a request or question in the earlier ones.\n\nAnswer the latest message in the thread."),
      "the earlier message is answered with the last")
    #expect(bot.logs.contains("[answer] 같은 사람이 이어서 보냄 · 마지막 메시지에서 함께 답함 D0FAKEDM001 1700000100.000100"))
    let route = try #require(bot.llm.quickRequests.last { jsIncludes($0.prompt, "Route the latest message") }?.prompt)
    #expect(
      route.hasSuffix(
        "</slack_thread>\nThe latest message goes on from the same person's message right before it: route them together as one message, addressed to Alex if any of them is.\nRoute the latest message."),
      "\(route)")
  }

  @Test("a closing thanks right after a request does not hold the request back: the request is answered on its own")
  func closingThanks() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.slack.add(bot.message("D0FAKEDM001", ts: "1700000100.000100", text: "Alex 캐시 설정 한번 봐주세요"))
    bot.slack.add(bot.message("D0FAKEDM001", ts: "1700000104.000100", text: "감사합니다!"))
    _ = try await bot.loop.tick()
    #expect(!bot.logs.contains("같은 사람이 이어서 보냄"))
    let request = try #require(bot.llm.answerRequests.first { jsIncludes($0.prompt, "캐시 설정 한번 봐주세요") }?.prompt)
    #expect(!jsIncludes(request, "감사합니다!") && !jsIncludes(request, "The latest message goes on from"), "its context ends at the request")
  }

  @Test("a notified message that waited behind an answer in its thread reads the thread again: its answer is told what was already posted")
  func staleThreadReadAgain() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    bot.slack.postTsFrom(1_700_000_500_000_000)  // the bot's posts land after the follow-up
    let a = bot.message(text: "<@U0FAKEOWNER> 첫 번째 질문이요")
    bot.slack.add(a)
    bot.slack.holdNext("post")  // the answer to a stays in flight
    let loop = bot.loop!
    let tick = Task { @BotActor in try await loop.tick() }
    await bot.slack.whenHeld("post")
    let c = bot.message(ts: "1700000300.000100", threadTs: a.ts, text: "<@U0FAKEOWNER> 하나 더 물어보면요")
    bot.slack.add(c)
    bot.loop.onSignal(SignalRef(channel: c.channel, ts: c.ts, threadTs: a.ts))
    for _ in 0..<2000 where bot.loop.answersWaiting == 0 { await Task.yield() }
    #expect(bot.loop.answersWaiting == 1, "c waits for a's answer; its thread was read without a's reply")
    bot.slack.release("post")
    await bot.loop.drained()
    _ = try await tick.value
    #expect(bot.llm.answerRequests.count == 2)
    let prompt = try #require(bot.llm.answerRequests.last?.prompt)
    #expect(
      jsIncludes(
        prompt,
        "<already_posted>\nAfter the latest message, before you saw it, you already posted this in the same conversation:\n- 넵 staging은 여기예요\n</already_posted>"),
      "\(prompt)")
    let first = try #require(bot.llm.answerRequests.first?.prompt)
    #expect(!jsIncludes(first, "<already_posted>"), "nothing was posted after a")
  }

  @Test("an answer that took over 30 s is dropped when the owner answered meanwhile")
  func lateOwnerAnswer() async throws {
    let bot = try await Bot()
    defer { bot.root.remove() }
    let q = bot.message(text: "<@U0FAKEOWNER> 이번 주 배포 일정이 어떻게 돼요?")
    bot.slack.add(q)
    let slack = bot.slack
    let clock = bot.clock
    bot.llm.onAnswer { _ in
      clock.advance(31_000)
      slack.add(SlackMessage(channel: q.channel, ts: "1700000150.000100", threadTs: q.ts, user: OWNER, userName: "Alex", text: "목요일이에요"))
      return ModelOutput(text: "<reply>목요일 예정이에요</reply>")
    }
    _ = try await bot.loop.tick()
    #expect(bot.slack.posts.isEmpty)
    #expect(bot.logs.contains("[answer] 답을 만드는 동안 주인이 먼저 답함 · 게시 안 함 C0FAKECHAN1 \(q.ts)"))
    #expect(bot.activity().contains { $0["kind"] == "answer" && $0["status"] == "skipped" && $0["note"] == "owner-answered-late" })
  }

  @Test("passive triggers are capped per thread per 24 h; mentions are not")
  func threadCap() async throws {
    let bot = try await Bot(cfg: { $0.trigger.maxRepliesPerThread = 1 })
    defer { bot.root.remove() }
    #expect(!bot.loop.overThreadCap("C0FAKECHAN2:1.1"))
    bot.loop.repliesByThread[JSKey("C0FAKECHAN2:1.1")] = [bot.clock.nowMs()]
    #expect(bot.loop.overThreadCap("C0FAKECHAN2:1.1"))
    bot.clock.advance(86_400_001)
    #expect(!bot.loop.overThreadCap("C0FAKECHAN2:1.1"), "older than a day")
  }
}

/// A pack whose host dies in the middle of execute.
private final class InterruptingPack: Pack, Sendable {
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
  func approvalRequest(_ r: ApprovalRequestInput) async throws -> String { "approve #\(r.id)" }
  func alreadyDone(id: String, result: String?) async throws -> String { "already" }
  func execute(_ a: ActionRecord, id: String, dryRun: Bool) async throws -> ActionRun {
    throw PackExecuteInterrupted(reason: "host exited")
  }
}
