// Wave 2: seams that needed two modules at once (the wave-1 targets could not link each other).
import Foundation
@testable import SlackMeCore
import SlackMeGuards
import SlackMeKit
import SlackMePack
import SlackMeKnowledge
import SlackMeReview
import SlackMeSlack
import SlackMeTesting
import Testing

/// A poster whose version gate always holds the post back (B's ConnectorPoster throws exactly this).
private struct WithholdingPoster: SlackPoster {
  func post(_ p: SealedPost, verifyOnly: Bool) async throws -> String? { throw PostWithheld(reason: "claude 9.9.9: 가드 canary 실패") }
}

@Suite("wave-2 seams")
@BotActor
struct SeamTests {
  // TS: test/app-save-init.test.ts "a new install renders its own persona and its guards pass the self-check"
  // (the guard half; SlackMePackTests holds the persona half: that target does not link SlackMeGuards)
  @Test("a new install renders its own persona and its guards pass the self-check")
  func newInstallGuards() async throws {
    let guardBin = try #require(E2EStage.guardBinary, "slackme-guard is not built (swift build first)")
    let base = try TempDataRoot.makeTempDir("acs init ")
    defer { FS.rm(base, recursive: true) }
    let data = JSPath.join(base, "Application Support", "SlackMe")
    let home = JSPath.join(base, "home")
    try FS.mkdirp(home)
    let paths = Paths(codeRoot: TestRepo.root, dataRoot: data)
    let env = BotEnv.load(paths: paths, base: ["PATH": "/usr/bin:/bin", "HOME": home, "SLACKME_DATA_ROOT": data])
    let initOp: JSONValue = [
      "kind": "init", "principal": ["name": "민준", "role": "백엔드 엔지니어", "pronoun": "they"], "slackUserId": "U0FAKEUSER1",
      "channels": [["id": "C0FAKECHAN1", "name": "#dev"]], "repos": ["https://github.com/example-org/example-repo"], "postMode": "shadow",
      "workspaceUrl": "https://example.slack.com/",
    ]
    let reply = await Save.handle(Array(JSONWriter.stringify(initOp).utf8), Save.Context(paths: paths, env: env, home: home, guardBinary: guardBin))
    #expect((try JSONParser.parse(reply))["ok"] == true, "\(reply)")
    // The installed bot's env (its .env now exists), and the claude version TS's test pins.
    let installed = BotEnv.load(paths: Paths(codeRoot: TestRepo.root, dataRoot: data), base: ["PATH": "/usr/bin:/bin", "HOME": home, "SLACKME_DATA_ROOT": data])
    let check = GuardSelfChecker(
      paths: Paths(codeRoot: TestRepo.root, dataRoot: data), env: installed, guardBinary: guardBin, versionText: { "2.1.346 (Claude Code)" }, gate: nil)
    #expect(await check.problems() == [])
  }

  @Test("a post the version gate holds back is a shadow outcome: nil back, no failed activity, no second line")
  func withheldIsShadow() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let slack = FakeSlack()
    let llm = FakeLLM()
    let parts = BotParts(
      reader: slack, poster: WithholdingPoster(), quick: llm, answer: llm, pack: NoPack(), guardCheck: FakeGuardSelfCheck([]),
      knowledge: FakeKnowledgeService(), review: FakeReviewService(), repos: nil, clock: FakeClock(1_700_000_000_000))
    let env = root.env(["POST_MODE": "live", "APPROVER_USER_ID": "U0FAKEOWNER", "APPROVER_NAME": "Alex"])
    let loop = try await PollLoop.boot(cfg: try root.config(), paths: root.paths, env: env, parts: parts, log: CoreLog { _, _ in })
    #expect(!loop.shadow)
    let ts = try await loop.post("C0FAKECHAN1", "1700000100.000100", "넵 확인했어요")
    #expect(ts == nil)
    let lines = ((try? FS.readText(root.paths.state("activity.jsonl"))) ?? "").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
    #expect(!lines.contains { $0["kind"] == "post" }, "the poster records its own shadow line; the loop adds none (no failed, no sent)")
    // M1: the dashboard says so — since the first one, with the latest reason — in health.json.
    let health = try JSONParser.parse(try FS.readText(root.paths.state("health.json")))
    #expect(health["mode"] == "live" && health["withheld"] == ["since": 1_700_000_000_000, "reason": "claude 9.9.9: 가드 canary 실패"])
  }

  @Test("M1: a post that goes out again clears the withheld note")
  func withheldClears() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let poster = FlakyWithholdingPoster()
    let llm = FakeLLM()
    let parts = BotParts(
      reader: FakeSlack(), poster: poster, quick: llm, answer: llm, pack: NoPack(), guardCheck: FakeGuardSelfCheck([]),
      knowledge: FakeKnowledgeService(), review: FakeReviewService(), repos: nil, clock: FakeClock(1_700_000_000_000))
    let env = root.env(["POST_MODE": "live", "APPROVER_USER_ID": "U0FAKEOWNER", "APPROVER_NAME": "Alex"])
    let loop = try await PollLoop.boot(cfg: try root.config(), paths: root.paths, env: env, parts: parts, log: CoreLog { _, _ in })
    #expect(try await loop.post("C0FAKECHAN1", "1700000100.000100", "하나") == nil)
    #expect(loop.health.snapshot().withheld?.reason == "FAKE gate")
    #expect(try await loop.post("C0FAKECHAN1", "1700000100.000100", "둘") == "1700000200.000200")
    #expect(loop.health.snapshot().withheld == nil)
    #expect(try JSONParser.parse(try FS.readText(root.paths.state("health.json")))["withheld"] == nil)
  }

  @Test("M7: Web API posts are split below Slack's size, each part sealed, remembered and recorded; the last ts comes back")
  func webAPISplit() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let poster = CountingPoster()
    let llm = FakeLLM()
    let parts = BotParts(
      reader: FakeSlack(), poster: poster, quick: llm, answer: llm, pack: NoPack(), guardCheck: FakeGuardSelfCheck([]),
      knowledge: FakeKnowledgeService(), review: FakeReviewService(), repos: nil, clock: FakeClock(1_700_000_000_000))
    let env = root.env(["POST_MODE": "live", "APPROVER_USER_ID": "U0FAKEOWNER", "APPROVER_NAME": "Alex"])
    var cfg = try root.config()
    cfg.backends.slack = .webapi
    let loop = try await PollLoop.boot(cfg: cfg, paths: root.paths, env: env, parts: parts, log: CoreLog { _, _ in })
    let para = { (c: Character) in String(repeating: c, count: 1_500) }
    let text = [para("가"), para("나"), para("다"), para("라")].joined(separator: "\n\n")
    let ts = try await loop.post("C0FAKECHAN1", "1700000100.000100", text)
    let sent = poster.sent
    #expect(sent.count == 2 && ts == "1700000300.000002", "\(sent.map { $0.utf16.count })")
    #expect(sent.allSatisfy { $0.utf16.count <= PollLoop.webAPIPartLimit })
    #expect(sent.joined(separator: "\n\n") == text, "paragraph boundaries, nothing lost")
    let lines = ((try? FS.readText(root.paths.state("activity.jsonl"))) ?? "").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
    #expect(lines.filter { $0["kind"] == "post" && $0["status"] == "sent" }.count == 2)
    let posted = PostedLog(stateDir: root.paths.stateDir, clock: FakeClock(1_700_000_000_000))
    #expect(posted.isOwnPost(PostedMessage(text: sent[0], ts: "1700000300.000001", channel: "C0FAKECHAN1", user: "U0FAKEOWNER"), ownerId: "U0FAKEOWNER"))
    #expect(posted.isOwnPost(PostedMessage(text: sent[1], ts: "1700000300.000002", channel: "C0FAKECHAN1", user: "U0FAKEOWNER"), ownerId: "U0FAKEOWNER"))

    cfg.backends.slack = .connector
    let one = try await PollLoop.boot(cfg: cfg, paths: root.paths, env: env, parts: parts, log: CoreLog { _, _ in })
    _ = try await one.post("C0FAKECHAN1", "1700000100.000100", text)
    #expect(poster.sent.count == 3, "the connector keeps one post (TS behaviour)")
  }

  @Test("M7: splitLong — paragraphs, then lines, then characters (never inside one); a ``` block closed and reopened")
  func splitLong() {
    #expect(CoreText.splitLong("짧은 답", limit: 100) == ["짧은 답"])
    let lines = (1...30).map { "line \($0) " + String(repeating: "x", count: 20) }.joined(separator: "\n")
    let byLine = CoreText.splitLong(lines, limit: 200)
    #expect(byLine.count > 1 && byLine.allSatisfy { $0.utf16.count <= 200 } && byLine.joined(separator: "\n") == lines)
    let emoji = String(repeating: "😀", count: 300)  // 600 UTF-16 units, no breaks
    let cut = CoreText.splitLong(emoji, limit: 108)
    #expect(cut.allSatisfy { $0.utf16.count <= 108 && $0.unicodeScalars.allSatisfy { $0 == "😀" } } && cut.joined() == emoji)
    let code = "intro\n\n```\n" + (1...40).map { "let v\($0) = \($0)" }.joined(separator: "\n") + "\n```\n\noutro"
    let parts = CoreText.splitLong(code, limit: 160)
    #expect(parts.count > 1 && parts.allSatisfy { $0.utf16.count <= 160 })
    #expect(parts.allSatisfy { $0.components(separatedBy: "```").count % 2 == 1 }, "every part's fences balanced: \(parts)")
  }


  @Test("reviews.json: fields this build does not know survive in stats, dropped and resolved (rollback, newer writers)")
  func nestedExtraSurvives() throws {
    let text = #"{"pr":{"title":"t","url":"u","author":"a","headSha":"s","base":"main","additions":1,"deletions":0,"isDraft":false,"files":[]},"summaryKo":"k","summaryEn":"e","findings":[],"dropped":[{"titleKo":"d","reasonKo":"r","alreadyRaised":true,"futureD":{"x":1}}],"resolved":[{"titleKo":"o","howKo":"h","futureR":[1,2]}],"approveBlockers":[],"stats":{"agyOk":true,"agyCandidates":2,"codeReviewOk":true,"truncated":false,"minutes":3.5,"futureS":"keep"},"reviewedAt":1700000000000,"futureTop":null}"#
    let r = ReviewResult(json: try JSONParser.parse(text))
    #expect(r.stats.extra == ["futureS": "keep"] && r.dropped[0].extra == ["futureD": ["x": 1]] && r.resolved?[0].extra == ["futureR": [1, 2]])
    #expect(JSONWriter.stringify(r.json) == text, "byte-identical round trip")
  }

  @Test("Slack ids: one implementation (Kit) behind Trigger and Knowledge")
  func slackIds() {
    for id in ["D0FAKEDM01", "C0FAKECHAN1", "D123", "d0fakedm01", "G0FAKEGRP1"] {
      #expect(Trigger.isDmChannel(id) == SlackIds.isDmChannel(id) && Knowledge.isDmChannel(id) == SlackIds.isDmChannel(id), "\(id)")
    }
    #expect(SlackIds.isDmChannel("C0FAKECHAN1", type: "im") && SlackIds.isDmChannel("D0FAKEDM01") && !SlackIds.isDmChannel("D123"))
    #expect(SlackIds.mentions("hi <@UFAKE00001|Alex>", "UFAKE00001") && SlackIds.mentions("<@UFAKE00001>", "UFAKE00001"))
    #expect(!SlackIds.mentions("<@UFAKE000012>", "UFAKE00001") && !SlackIds.mentions("<@UFAKE00001>", ""))
  }

  @Test("shadow approvals (lead decision): ✅ and ❌ never reach the pack or change the record; logged once; expiry as usual")
  func shadowApprovals() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let slack = FakeSlack()
    let pack = FakePack()
    let clock = FakeClock(1_700_000_000_000)
    let rec = { (id: String, msg: String) -> JSONValue in
      [
        "id": .string(id), "intent": ["type": "fake_ping", "n": 1], "summary": "ping 1", "channel": "C0FAKECHAN1", "threadTs": "1700000000.000100",
        "requestMsgTs": "1700000000.000100", "approvalMsgTs": .string(msg), "requester": "U0FAKECOLL1", "createdAt": 1_700_000_000_000, "status": "pending",
      ]
    }
    try FS.mkdirp(root.paths.stateDir)
    try FS.writeFile(root.paths.state("approvals.json"), JSONWriter.stringify(["approvals": [rec("ok1", "1700000000.000201"), rec("no1", "1700000000.000202"), rec("old1", "1700000000.000203")], "spent": [:]]))
    slack.setReactions(channel: "C0FAKECHAN1", ts: "1700000000.000201", [Reaction(name: "white_check_mark", users: ["U0FAKEOWNER"])])
    slack.setReactions(channel: "C0FAKECHAN1", ts: "1700000000.000202", [Reaction(name: "x", users: ["U0FAKEOWNER"])])
    let llm = FakeLLM()
    let parts = BotParts(
      reader: slack, poster: slack, quick: llm, answer: llm, pack: pack, guardCheck: FakeGuardSelfCheck([]), knowledge: FakeKnowledgeService(),
      review: FakeReviewService(), repos: nil, clock: clock)
    let env = root.env(["POST_MODE": "shadow", "APPROVER_USER_ID": "U0FAKEOWNER", "APPROVER_NAME": "Alex"])
    let loop = try await PollLoop.boot(cfg: try root.config(), paths: root.paths, env: env, parts: parts, log: CoreLog { _, _ in })
    #expect(loop.shadow)
    func statuses() throws -> [String: String] {
      let list = try JSONParser.parse(try FS.readText(root.paths.state("approvals.json")))["approvals"]?.arrayValue ?? []
      return Dictionary(uniqueKeysWithValues: list.map { ($0["id"]?.stringValue ?? "", $0["status"]?.stringValue ?? "") })
    }
    func actionLines() -> [JSONValue] {
      ((try? FS.readText(root.paths.state("activity.jsonl"))) ?? "").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
        .filter { $0["kind"] == "action" }
    }
    await loop.checkApprovals()
    await loop.checkApprovals()
    #expect(!pack.calls.contains { $0.hasPrefix("execute") }, "FakePack.execute never called")
    #expect(try statuses() == ["ok1": "pending", "no1": "pending", "old1": "pending"], "no status changes")
    #expect(actionLines().map { $0["note"]?.stringValue ?? "" } == ["승인(✅)", "거절(❌)"], "each would-be decision once, status shadow")
    #expect(actionLines().allSatisfy { $0["status"] == "shadow" })
    let log = (try? FS.readText(root.paths.state("shadow.log"))) ?? ""
    #expect(log.contains("`#ok1` shadow 모드라 실행 안 했어요") && log.contains("`#no1` shadow 모드라 실행 안 했어요"))
    #expect(slack.posts.isEmpty, "shadow: nothing posted")
    clock.advance(31 * 60_000)
    await loop.checkApprovals()
    #expect(try statuses()["old1"] == "expired", "expiry runs as usual (its post is shadowed)")
    #expect(try statuses()["ok1"] == "pending" && statuses()["no1"] == "pending", "a decided one stays for the live bot")
  }

  @Test("review recovery by mode: live never runs a shadow-queued job; shadow leaves the live bot's jobs alone")
  func reviewRecoveryByMode() throws {
    func world(shadow: Bool) throws -> (TempDataRoot, ReviewWorker, ReviewStore) {
      let root = try TempDataRoot()
      let env = root.env(["APPROVER_USER_ID": "U0FAKEOWNER", "APPROVER_NAME": "Alex"])
      let cfg = try root.config()
      let ctx = ReviewContext(paths: root.paths, env: env, persona: PersonaContext(cfg: cfg, env: env), guardBinary: "/nonexistent/slackme-guard")
      let store = ReviewStore(stateDir: root.paths.stateDir)
      let job = { (id: String, status: ReviewStatus, shadow: Bool) -> JSONValue in
        var j = ReviewJob(id: id, repo: "example-org/example-repo", number: 1, requester: "U0FAKECOLL1", channel: "C0FAKECHAN1", threadTs: "1.1", createdAt: 1, status: status)
        if shadow { j.extra["shadow"] = true }
        return j.json
      }
      try store.mutate {
        $0 = [job("sq", .queued, true), job("sr", .running, true), job("lr", .running, false), job("lp", .posting, false), job("lq", .queued, false)]
      }
      let worker = ReviewWorker(ctx: ctx, cfg: cfg, engine: nil, pages: nil, text: nil)
      worker.start(ReviewHost(cfg: cfg, ownerId: "U0FAKEOWNER", shadow: shadow, post: { _, _, _ in nil }, reactions: { _, _ in [] }))
      return (root, worker, store)
    }
    let (liveRoot, live, liveStore) = try world(shadow: false)
    let l = Dictionary(uniqueKeysWithValues: liveStore.jobs().map { ($0.id, $0) })
    let nextLive = liveStore.nextQueued(shadow: false)?.id
    let nextShadowJob = liveStore.nextQueued(shadow: true)?.id
    live.stop()
    liveRoot.remove()
    #expect(l["sq"]?.status == .notPosted && l["sr"]?.status == .notPosted && l["sq"]?.note == "shadow 모드 중 요청이라 올리지 않음 — 다시 요청해 주세요")
    #expect(l["lr"]?.status == .queued && l["lp"]?.status == .failed && l["lq"]?.status == .queued, "live recovery as before")
    #expect(nextLive == "lr" && nextShadowJob == nil)

    let (shadowRoot, shadow, shadowStore) = try world(shadow: true)
    let sh = Dictionary(uniqueKeysWithValues: shadowStore.jobs().map { ($0.id, $0.status) })
    shadow.stop()
    shadowRoot.remove()
    #expect(sh == ["sq": .queued, "sr": .queued, "lr": .running, "lp": .posting, "lq": .queued], "shadow re-queues only its own")
  }

  /// A live loop over FakePack with one pending, bound approval (`ok1`) that the owner has ✅'d.
  private func approvedWorld(_ root: TempDataRoot, pack: FakePack, clock: FakeClock) async throws -> (PollLoop, FakeSlack) {
    let slack = FakeSlack()
    let rec: JSONValue = [
      "id": "ok1", "intent": ["type": "fake_ping", "n": 7], "summary": "ping 7", "channel": "C0FAKECHAN1", "threadTs": "1700000000.000100",
      "requestMsgTs": "1700000000.000100", "approvalMsgTs": "1700000000.000201", "requester": "U0FAKECOLL1", "createdAt": 1_700_000_000_000,
      "status": "pending",
    ]
    try FS.mkdirp(root.paths.stateDir)
    try FS.writeFile(root.paths.state("approvals.json"), JSONWriter.stringify(["approvals": [rec], "spent": [:]]))
    slack.setReactions(channel: "C0FAKECHAN1", ts: "1700000000.000201", [Reaction(name: "white_check_mark", users: ["U0FAKEOWNER"])])
    let llm = FakeLLM()
    let parts = BotParts(
      reader: slack, poster: slack, quick: llm, answer: llm, pack: pack, guardCheck: FakeGuardSelfCheck([]), knowledge: FakeKnowledgeService(),
      review: FakeReviewService(), repos: nil, clock: clock)
    let env = root.env(["POST_MODE": "live", "APPROVER_USER_ID": "U0FAKEOWNER", "APPROVER_NAME": "Alex"])
    let loop = try await PollLoop.boot(cfg: try root.config(), paths: root.paths, env: env, parts: parts, log: CoreLog { _, _ in })
    #expect(!loop.shadow)
    return (loop, slack)
  }

  @Test("M3: an execute cut off mid-run is finished failed, never re-run, and named on the dashboard until a late note (or a day)")
  func unknownOutcome() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let pack = FakePack()
    pack.setInterrupted("timed out after 300s")
    let clock = FakeClock(1_700_000_100_000)
    let (loop, slack) = try await approvedWorld(root, pack: pack, clock: clock)
    await loop.checkApprovals()
    await loop.checkApprovals()
    #expect(pack.calls.filter { $0.hasPrefix("execute") }.count == 1, "never re-run")
    let a = try #require(loop.core.approvals.get("ok1"))
    #expect(a.status == .failed && slack.posts.last?.text.contains("ok1") == true)
    #expect(loop.unknownExecuteLines() == [StatusLine(label: "결과 모름", value: "#ok1 ping 7 — 실행됐는지 확인해 주세요", warn: true)])
    loop.health.setBotStatus(loop.unknownExecuteLines())
    let rows = try JSONParser.parse(try FS.readText(root.paths.state("health.json")))["packStatus"]?.arrayValue ?? []
    #expect(rows.last == ["label": "결과 모름", "value": "#ok1 ping 7 — 실행됐는지 확인해 주세요", "warn": true], "a warn row under the pack")
    // A late note on the record (an older install's pack host left these; the store still reads them) settles it.
    _ = try JsonStore("approvals.json", dir: root.paths.stateDir) { ["approvals": []] }.update { d in
      guard case var .object(o) = d, var list = o["approvals"]?.arrayValue, let i = list.firstIndex(where: { $0["id"] == "ok1" }),
        case var .object(r) = list[i]
      else { return }
      r["late"] = ["at": .number(Double(clock.nowMs())), "ok": true, "spent": "7", "text": "pinged 7"]
      list[i] = .object(r)
      o["approvals"] = .array(list)
      d = .object(o)
    }
    #expect(loop.unknownExecuteLines().isEmpty, "settled by its late note")
    clock.advance(1)
    let other = try TempDataRoot()
    defer { other.remove() }
    let quiet = FakePack()
    // A pack that knows more (the server said the outcome is unknown, with the hash to check): its text is posted.
    quiet.setInterrupted("the server does not know", text: "`#ok1` 결과를 몰라요 해시 `0xFAKE` 확인해 주세요", url: "https://example.invalid/tx/0xFAKE")
    let (stale, staleSlack) = try await approvedWorld(other, pack: quiet, clock: clock)
    await stale.checkApprovals()
    #expect(staleSlack.posts.last?.text == "`#ok1` 결과를 몰라요 해시 `0xFAKE` 확인해 주세요")
    #expect(stale.core.approvals.get("ok1")?.status == .failed)
    let acts = try FS.readText(other.paths.state("activity.jsonl")).split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
    let act = acts.first { $0["kind"] == "action" }
    #expect(act?["status"] == "failed" && act?["url"] == "https://example.invalid/tx/0xFAKE")
    #expect(stale.unknownExecuteLines().count == 1)
    clock.advance(86_400_000 + 1)
    #expect(stale.unknownExecuteLines().isEmpty, "named for a day")
  }

  @Test("S3: the hook gate is checked once at boot in the background: never waited for, never changes shadow; logged + a row")
  func bootHookCheck() async throws {
    for (problem, version) in [("claude 2.1.346: 가드 canary 실패 (FAKE)", nil), (nil, "2.1.346") as (String?, String?)] {
      let root = try TempDataRoot()
      defer { root.remove() }
      let latch = Latch()
      let calls = Counter()
      let llm = FakeLLM()
      let parts = BotParts(
        reader: FakeSlack(), poster: FakeSlack(), quick: llm, answer: llm, pack: NoPack(), guardCheck: FakeGuardSelfCheck([]),
        knowledge: FakeKnowledgeService(), review: FakeReviewService(), repos: nil, clock: FakeClock(1_700_000_000_000),
        hookGateCheck: {
          calls.bump()
          await latch.wait()
          return GateCheck(gate: .hook, problem: problem, version: version)
        })
      let env = root.env(["POST_MODE": "live", "APPROVER_USER_ID": "U0FAKEOWNER", "APPROVER_NAME": "Alex"])
      let logs = LogLines()
      let loop = try await PollLoop.boot(cfg: try root.config(), paths: root.paths, env: env, parts: parts, log: logs.log)
      loop.startHookCheck()
      loop.startHookCheck()  // once per process
      #expect(loop.hookCheckLine == nil, "it runs in the background: nothing waited for it")
      await latch.open()
      for _ in 0..<100 where loop.hookCheckLine == nil { try await Task.sleep(for: .milliseconds(20)) }
      let row = problem.map { StatusLine(label: "가드 확인(훅)", value: "실패 · \($0)", warn: true) } ?? StatusLine(label: "가드 확인(훅)", value: "통과 · 2.1.346")
      #expect(loop.hookCheckLine == row && calls.count == 1)
      #expect(!loop.shadow, "a hook check never changes shadow")
      let packRows = try JSONParser.parse(try FS.readText(root.paths.state("health.json")))["packStatus"]?.arrayValue ?? []
      #expect(packRows.first == row.json, "on the dashboard")
      let line = problem.map { "[guard] 가드 확인(훅) 실패: \($0)" } ?? "[guard] 가드 확인(훅) 통과 · claude 2.1.346"
      #expect(logs.lines.contains(line), "\(logs.lines)")
      loop.stop()
    }
  }

  @Test("a pack that becomes unavailable after boot: the ✅ is a definite \"did not run\" (failed, no execute call)")
  func unavailableLater() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let pack = FakePack()
    let (loop, slack) = try await approvedWorld(root, pack: pack, clock: FakeClock(1_700_000_100_000))
    pack.setUnavailable("팩 설명이 바뀜 (FAKE)")
    await loop.checkApprovals()
    #expect(!pack.calls.contains { $0.hasPrefix("execute") })
    let a = try #require(loop.core.approvals.get("ok1"))
    #expect(a.status == .failed && a.result == "팩을 지금 쓸 수 없어서 실행하지 않았어요: 팩 설명이 바뀜 (FAKE)")
    #expect(slack.posts.last?.text.contains("팩을 지금 쓸 수 없어서 실행하지 않았어요") == true)
    #expect(loop.unknownExecuteLines().isEmpty, "a refusal is a known outcome")
  }
}


/// Withheld once, then sent.
private final class FlakyWithholdingPoster: SlackPoster, @unchecked Sendable {
  private let lock = NSLock()
  private var n = 0
  func post(_ sealed: SealedPost, verifyOnly: Bool) async throws -> String? {
    let k = lock.withLock { () -> Int in
      n += 1
      return n
    }
    if k == 1 { throw PostWithheld(reason: "FAKE gate") }
    return "1700000200.000200"
  }
}

/// Records each text it is handed; ts 1700000300.00000N.
private final class CountingPoster: SlackPoster, @unchecked Sendable {
  private let lock = NSLock()
  private var texts: [String] = []
  var sent: [String] { lock.withLock { texts } }
  func post(_ sealed: SealedPost, verifyOnly: Bool) async throws -> String? {
    let n = lock.withLock { () -> Int in
      texts.append(sealed.text)
      return texts.count
    }
    return "1700000300.\(String(format: "%06d", n))"
  }
}


/// Holds a call until opened.
private actor Latch {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func wait() async {
    if isOpen { return }
    await withCheckedContinuation { waiters.append($0) }
  }
  func open() {
    isOpen = true
    for w in waiters { w.resume() }
    waiters = []
  }
}

/// A Sendable counter.
private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var n = 0
  func bump() { lock.withLock { n += 1 } }
  var count: Int { lock.withLock { n } }
}
