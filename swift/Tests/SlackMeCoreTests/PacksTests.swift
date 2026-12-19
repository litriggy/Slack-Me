// TS: test/packs.test.ts — agent C's 4 of its 5 tests (F: "packs: approval controls and the core's own config checks").
// The pack seam with the fake pack: an <action> type the core does not know is parsed by its pack, and the core runs
// the approval flow around the pack's handler (dedupe, policy, readiness, the owner's own request, ✅ / ❌, results).
import Foundation
import SlackMeCore
import SlackMeTesting
import Testing

private let OWNER = "U0FAKEOWNER"

private func input(_ requester: String, _ threadTs: String = "1.1") -> RespondInput {
  RespondInput(channel: "C0FAKECHAN1", threadTs: threadTs, messageTs: "1.2", requester: requester, reason: .mention, thread: [])
}

@BotActor
private func propose(_ core: Core, _ requester: String, _ n: Int, _ threadTs: String = "1.1") async -> OutPost {
  await core.proposal(input(requester, threadTs), ActionRecord(type: "fake_ping", fields: ["n": .number(Double(n))]))
}

private let idRe = JSRegex(#"^\w+$"#)

@Suite("packs.test.ts (agent C)")
@BotActor
struct PacksTests {
  @Test("actions run one at a time: a second approved action waits while the first runs (answers run side by side)")
  func actionsOneAtATime() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let fake = FakePack()
    let core = try makeCore(root, pack: fake)
    let first = try #require(await propose(core, "U0FAKECOLL1", 2, "2.1").approvalId)
    let second = try #require(await propose(core, "U0FAKECOLL1", 3, "3.1").approvalId)
    #expect(try core.bind(first, "2.5") && core.bind(second, "3.5"))
    let ok = [Reaction(name: "white_check_mark", users: [OWNER])]
    fake.holdNextExecute()
    let a = Task { @BotActor in try await core.decide(first, ok) }
    await fake.whenExecuteHeld()
    let b = Task { @BotActor in try await core.decide(second, ok) }
    for _ in 0..<500 { await Task.yield() }
    #expect(fake.mostExecuting == 1, "the second action waits for the first")
    fake.releaseExecute()
    #expect(try await a.value?.text == "pinged 2 (#\(first))")
    #expect(try await b.value?.text == "pinged 3 (#\(second))")
    #expect(fake.calls.filter { $0.hasPrefix("execute") } == ["execute 2 \(first) Alex", "execute 3 \(second) Alex"])
    #expect(fake.mostExecuting == 1)
  }

  // TS: packs: an unknown <action> type goes to the pack that declares it
  @Test("packs: an unknown <action> type goes to the pack that declares it")
  func parsedByPack() async throws {
    let fake = FakePack()
    let p = await Answer.parse(#"<reply>네</reply><action>{"type":"fake_ping","n":3}</action><action>{"type":"fake_ping","n":-1}</action>"#, pack: fake)
    #expect(p.intents == [ActionRecord(type: "fake_ping", fields: ["n": 3])])
    #expect(JSRegex("n: must be a positive number").test(p.intentError ?? ""))
    let ping3 = ActionRecord(type: "fake_ping", fields: ["n": 3])
    #expect(try await PackActions.describe(ping3, pack: fake) == "ping 3")
    #expect(try await PackActions.amount(ping3, pack: fake) == "3 FAKE")
    #expect(try await PackActions.key(ping3.json, pack: fake) == "ping:3")
    #expect(try await PackActions.key(["type": "nobody_FAKE", "b": 1, "a": 2], pack: fake) == #"{"a":2,"b":1,"type":"nobody_FAKE"}"#, "no pack: sorted JSON")
    #expect(try await PackActions.describe(ActionRecord(type: "nobody_FAKE"), pack: fake) == #"{"type":"nobody_FAKE"}"#)
    #expect(fake.info.text("fakeText", "default") == "from the fake pack")
    #expect(fake.info.text("noSuchText", "default") == "default")
  }

  // TS: packs: a colleague's request waits for the owner's ✅, then runs once
  @Test("packs: a colleague's request waits for the owner's ✅, then runs once")
  func colleagueWaitsForApproval() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let fake = FakePack()
    let core = try makeCore(root, pack: fake)
    let req = await propose(core, "U0FAKECOLL1", 2, "2.1")
    let id = try #require(req.approvalId)
    #expect(req.text == "please approve #\(id) (preflight ok for 2) from <@U0FAKECOLL1>")
    let rec = core.approvals.get(id)
    #expect(rec?.summary == "ping 2", "display-ready summary on the record")
    #expect(rec?.amount == "2 FAKE")
    #expect(try core.bind(id, "2.5"))
    #expect(try await core.decide(id, [Reaction(name: "white_check_mark", users: ["U0FAKECOLL1"])]) == nil, "only the owner's reaction counts")
    let done = try await core.decide(id, [Reaction(name: "white_check_mark", users: [OWNER])])
    #expect(done?.text == "pinged 2 (#\(id))")
    #expect(try await core.decide(id, [Reaction(name: "white_check_mark", users: [OWNER])]) == nil, "never twice")
    #expect(core.approvals.get(id)?.status == .done)
    #expect(core.approvals.get(id)?.result == "r2")
    #expect(fake.calls.contains("execute 2 \(id) Alex"))
  }

  // TS: packs: ❌ cancels; the owner's own request runs right away; the same request twice runs once
  @Test("packs: ❌ cancels; the owner's own request runs right away; the same request twice runs once")
  func rejectOwnAndDedupe() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let core = try makeCore(root, pack: FakePack())
    let req = await propose(core, "U0FAKECOLL1", 4, "3.1")
    let id = try #require(req.approvalId)
    try core.bind(id, "3.5")
    let no = try await core.decide(id, [Reaction(name: "x", users: [OWNER])])
    #expect(no?.text == ApprovalText.rejected(id))
    let own = await propose(core, OWNER, 5, "4.1")
    #expect(own.approvalId == nil)
    #expect(JSRegex(#"^pinged 5 \(#\w+\)$"#).test(own.text), "\(own.text)")
    let again = await propose(core, OWNER, 5, "4.1")
    #expect(JSRegex(#"^already #\w+ r5$"#).test(again.text), "same thread, same action: not run again — \(again.text)")
  }

  // TS: packs: policy problems and an unready pack are said, nothing runs
  @Test("packs: policy problems and an unready pack are said, nothing runs")
  func policyAndUnready() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let fake = FakePack()
    let core = try makeCore(root, pack: fake)
    let before = fake.calls.count
    #expect(await propose(core, OWNER, 500, "5.1").text == ApprovalText.policyBlocked(["too many pings"]))
    fake.setReady(false)
    #expect(await propose(core, OWNER, 6, "5.2").text == "fake pack is not set up here")
    fake.setReady(true)
    #expect(fake.calls.count == before)
  }
}
