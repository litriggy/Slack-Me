// Wave 2, item 11 (PLAN §7 wave 2): end-to-end scenarios through the REAL composition root — the connector transport
// (stub claude running the real slackme-guard send hook), A's RoleRouter, LocalPack over stub MCP servers (config
// mcpServers), E's review worker with the gh stub — each checked by what actually reached the stubs: mention → 🤖 →
// answer; a thread reply that is not for the owner; the answering run's MCP and skills; a DM; passive skips; the owner answering first; mcp_call → approval
// request → ✅ / ❌ / expiry → the tool called once and its result posted; review → ✅ → GitHub.
import Foundation
@testable import SlackMeCore
import SlackMeGuards
import SlackMeKit
import SlackMeKnowledge
import SlackMeLLM
import SlackMeReview
@testable import SlackMeSlack
import SlackMeTesting
import Testing

@BotActor
private func scenario(_ configure: (inout JSObject) -> Void = { _ in }, _ body: (E2EWorld) async throws -> Void) async throws {
  let w = try E2EWorld(shadow: false, configure: configure)
  do { try await body(w) } catch {
    await w.teardown()
    throw error
  }
  await w.teardown()
}

@BotActor
private func answers(_ w: E2EWorld) -> [JSONValue] { w.activity.filter { $0["kind"] == "answer" } }

@Suite("e2e: scenarios", .serialized)
@BotActor
struct ScenarioTests {
  @Test("mention, deep → 🤖 on the message, then the answer, both through the real send guard; no 'on it' line")
  func mentionReactAnswer() async throws {
    try await scenario { w in
      w.world.routes["M1"] = #"{"route":"deep","to":"owner"}"#
      w.world.answers["M1"] = "<reply>staging은 example-staging-FAKE에 있어요</reply>"
      try w.message("C0FAKECHAN1", ts: w.ts(100), user: E2E_COLLEAGUE, text: "<@\(E2E_OWNER)> staging 어디 있어요? [[M1]]")
      let loop = try await w.boot()
      _ = try await loop.tick()
      #expect(w.reacted == [.init(channel: "C0FAKECHAN1", ts: w.ts(100), emoji: "robot_face", guardPassed: true)])
      #expect(w.sent == [.init(channel: "C0FAKECHAN1", threadTs: w.ts(100), text: "staging은 example-staging-FAKE에 있어요", guardPassed: true)])
      let effects = w.claudeCalls.map(\.kind).filter { $0 == .slackReact || $0 == .slackSend }
      #expect(effects == [.slackReact, .slackSend], "the 🤖 first")
      let a = answers(w)
      #expect(a.count == 1 && a[0]["status"] == "posted" && a[0]["reason"] == "mention" && a[0]["route"] == "deep")
    }
  }

  @Test("a thread the bot answered in: a reply that asks someone else gets nothing (no 🤖, no answer run); one for the owner is answered, with the 🤖")
  func followupAddressee() async throws {
    try await scenario { w in
      w.world.answers["F0"] = "<reply>staging은 example-staging-FAKE에 있어요</reply>"
      w.world.routes["F1"] = #"{"route":"deep","to":"other"}"#
      w.world.answers["F1"] = "<reply>넵 확인해볼게요</reply>"
      w.world.routes["F2"] = #"{"route":"quick","to":"owner"}"#
      w.world.answers["F2"] = "<reply>네 그 주소 맞아요</reply>"
      try w.message("C0FAKECHAN1", ts: w.ts(100), user: E2E_COLLEAGUE, text: "<@\(E2E_OWNER)> staging 어디 있어요? [[F0]]")
      let loop = try await w.boot()
      _ = try await loop.tick()
      #expect(w.sent.map(\.text) == ["staging은 example-staging-FAKE에 있어요"])
      try w.message("C0FAKECHAN1", ts: w.ts(110), threadTs: w.ts(100), user: E2E_COLLEAGUE, text: "배포 끝났어요 공유드려요 Pat 키는 확인하셨지요? [[F1]]")
      try w.message("C0FAKECHAN1", ts: w.ts(115), threadTs: w.ts(100), user: E2E_COLLEAGUE, text: "<@U0FAKEPAT1> 이 PR 리뷰 부탁드려요 [[F3]]")
      _ = try await loop.tick()
      try w.message("C0FAKECHAN1", ts: w.ts(120), threadTs: w.ts(100), user: E2E_COLLEAGUE, text: "아까 그 주소 맞죠? [[F2]]")
      _ = try await loop.tick()
      #expect(w.sent.map(\.text) == ["staging은 example-staging-FAKE에 있어요", "네 그 주소 맞아요"])
      #expect(w.reacted.map(\.ts) == [w.ts(100), w.ts(120)] && w.reacted.allSatisfy(\.guardPassed), "a 🤖 on each posted quick answer, none on the skipped ones")
      let byTs = Dictionary(uniqueKeysWithValues: answers(w).map { ($0["ts"]?.stringValue ?? "", $0) })
      #expect(byTs[w.ts(110)]?["reason"] == "followup" && byTs[w.ts(110)]?["status"] == "skipped" && byTs[w.ts(110)]?["note"] == "not-for-owner")
      #expect(byTs[w.ts(120)]?["reason"] == "followup" && byTs[w.ts(120)]?["status"] == "posted")
      #expect(byTs[w.ts(115)]?["status"] == "skipped" && byTs[w.ts(115)]?["note"] == "not-for-owner")
      let lastMark = { (s: String) in JSRegex(#"\[\[([A-Z][0-9]+)\]\]"#, "g").allMatches(in: s).last?[1] }
      #expect(!w.claudeCalls.contains { $0.kind == .model && lastMark($0.call.stdinText) == "F3" }, "only others mentioned: no model run at all")
      let answerRuns = w.claudeCalls.filter { c in
        let s = jsTrimEnd(c.call.stdinText)
        return c.kind == .model && s.contains("[[F1]]") && !s.contains("[[F2]]") && !s.hasSuffix("Route the latest message.")
          && !s.hasSuffix("Classify the latest message.")
      }
      #expect(answerRuns.isEmpty, "no answer run for the reply that was not for the owner")
    }
  }

  @Test("answering runs get the pack's read-only MCP (its config env) and, with answerSkills on once the workspace has a skill, the Skill tool; the router never")
  func answerArgv() async throws {
    try await scenario({ $0["answerSkills"] = true }) { w in
      for k in ["K1", "K2"] {
        w.world.routes[k] = #"{"route":"deep","to":"owner"}"#
        w.world.answers[k] = "<reply>체인은 멀쩡해요 \(k)</reply>"
      }
      try w.message("C0FAKECHAN1", ts: w.ts(100), user: E2E_COLLEAGUE, text: "<@\(E2E_OWNER)> 체인 상태 어때요? [[K1]]")
      let loop = try await w.boot()
      _ = try await loop.tick()
      let skill = JSPath.join(w.paths.workspace, ".claude", "skills", "e2e-skill")
      try FS.mkdirp(skill)
      try FS.writeFile(JSPath.join(skill, "SKILL.md"), "---\nname: e2e-skill\ndescription: invented\n---\ninvented\n")
      try w.message("C0FAKECHAN1", ts: w.ts(200), user: E2E_COLLEAGUE, text: "<@\(E2E_OWNER)> 지금은요? [[K2]]")
      _ = try await loop.tick()
      #expect(w.sent.map(\.text) == ["체인은 멀쩡해요 K1", "체인은 멀쩡해요 K2"], "the answers only")
      #expect(w.reacted.map(\.ts) == [w.ts(100), w.ts(200)] && w.reacted.allSatisfy(\.guardPassed), "a 🤖 on each deep one")

      let models = w.claudeCalls.filter { $0.kind == .model }.map(\.call)
      func after(_ a: [String], _ flag: String) -> String? { a.firstIndex(of: flag).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } }
      func denied(_ a: [String]) -> [String] {
        guard let i = a.firstIndex(of: "--disallowedTools") else { return [] }
        return Array(a[(i + 1)...].prefix { !$0.hasPrefix("--") })
      }
      func runs(_ mark: String) -> (router: [String], answer: [String])? {
        let mine = models.filter { $0.stdinText.contains("[[\(mark)]]") }
        let ends = { (c: StubCall, s: String) in jsTrimEnd(c.stdinText).hasSuffix(s) }
        guard let r = mine.first(where: { ends($0, "Route the latest message.") }),
          let a = mine.first(where: { !ends($0, "Route the latest message.") && !ends($0, "Classify the latest message.") && !$0.arguments.contains("--json-schema") })
        else {
          Issue.record("\(mark): \(mine.map { jsSlice(jsTrimEnd($0.stdinText), -60) })")
          return nil
        }
        return (r.arguments, a.arguments)
      }
      let k1 = try #require(runs("K1"))
      let k2 = try #require(runs("K2"))
      let stub = try #require(E2EStage.testStub)
      let chain = JSONWriter.stringify(["mcpServers": ["e2e-chain": ["command": .string(stub), "args": ["mcp", .string(w.mcpScript)], "env": ["E2E_CHAIN_NET": "fakenet"]]]])
      #expect(after(k1.answer, "--mcp-config") == chain && after(k2.answer, "--mcp-config") == chain, "the read server, with its config env; never e2e-tx")
      #expect(after(k1.router, "--mcp-config") == #"{"mcpServers":{}}"# && after(k2.router, "--mcp-config") == #"{"mcpServers":{}}"#)
      let k1Allowed = StubKind.allowedTools(k1.answer)
      let k2Allowed = StubKind.allowedTools(k2.answer)
      #expect(k1Allowed.last == "mcp__e2e-chain__chain_status" && !k1Allowed.contains("Skill") && denied(k1.answer).contains("Skill"), "no skills yet: \(k1Allowed)")
      #expect(k2Allowed.suffix(2) == ["mcp__e2e-chain__chain_status", "Skill"] && !denied(k2.answer).contains("Skill"), "a skill appeared: \(k2Allowed)")
      #expect(Set(ClaudeArgs.skillRunDenied).isSubset(of: Set(denied(k2.answer))) && Set(ClaudeArgs.skillRunDenied).isDisjoint(with: Set(denied(k1.answer))))
      for r in [k1.router, k2.router] {
        #expect(denied(r).contains("Skill") && StubKind.allowedTools(r).isEmpty, "a tool-less run never gets Skill")
      }
      #expect(k2.answer.suffix(2) == ["--setting-sources", "project"], "project settings, so the workspace's skills load")
      // The secrets of the tx server reach no claude run: answering runs start clean, connector runs strip them.
      #expect(w.claudeCalls.allSatisfy { $0.call.environment["E2E_TX_KEY_FILE"] == nil })
      #expect(w.claudeCalls.contains { $0.kind == .slackSend }, "the connector did send")
    }
  }

  @Test("a 1:1 DM is answered in place (top level), the guard allowing DMs because trigger.dms is on")
  func dm() async throws {
    try await scenario { w in
      w.world.answers["D1"] = "<reply>오늘 오후에 배포해요</reply>"
      try w.message("D0FAKEDM01", ts: w.ts(100), user: E2E_COLLEAGUE, text: "배포 언제 해요? [[D1]]")
      let loop = try await w.boot()
      _ = try await loop.tick()
      #expect(w.sent == [.init(channel: "D0FAKEDM01", threadTs: nil, text: "오늘 오후에 배포해요", guardPassed: true)])
      #expect(answers(w).first?["reason"] == "dm")
    }
  }

  @Test("passive triggers stay silent: the model skips, or the scope gate says off topic (no refusal posted)")
  func passiveSkip() async throws {
    try await scenario({ $0["trigger"] = ["channels": ["C0FAKECHAN1", "C0FAKECHAN2"], "questionChannels": ["C0FAKECHAN2"], "dms": true, "postMode": "live", "markPosts": false] }) { w in
      w.world.answers["S1"] = "<skip/>"
      w.world.scopes["S2"] = "off_topic"
      w.world.answers["S2"] = "<reply>이건 답하면 안 돼요</reply>"
      try w.message("C0FAKECHAN2", ts: w.ts(100), user: E2E_COLLEAGUE, text: "이 설정은 어떻게 바꿔요? [[S1]]")
      try w.message("C0FAKECHAN2", ts: w.ts(200), user: E2E_COLLEAGUE, text: "점심 뭐 먹을까요? [[S2]]")
      let loop = try await w.boot()
      _ = try await loop.tick()
      #expect(w.sent.isEmpty)
      // Two threads, answered side by side (answer.maxConcurrent 2): the records come in the order the answers end.
      let a = answers(w)
      #expect(a.count == 2 && a.allSatisfy { $0["reason"] == "question" && $0["status"] == "skipped" })
      #expect(a.first { $0["ts"] == .string(w.ts(200)) }?["note"] == "off_topic", "S2: the scope gate")
    }
  }

  @Test("the owner answered in the thread first: his reply stands, nothing is posted, no answer is made")
  func ownerAnsweredFirst() async throws {
    try await scenario { w in
      w.world.answers["O1"] = "<reply>제가 볼게요 (봇)</reply>"
      try w.message("C0FAKECHAN1", ts: w.ts(100), user: E2E_COLLEAGUE, text: "<@\(E2E_OWNER)> 이거 봐줄 수 있어요? [[O1]]")
      try w.message("C0FAKECHAN1", ts: w.ts(110), threadTs: w.ts(100), user: E2E_OWNER, text: "네 제가 볼게요")
      let loop = try await w.boot()
      _ = try await loop.tick()
      #expect(w.sent.isEmpty)
      let a = answers(w)
      #expect(a.count == 1 && a[0]["status"] == "skipped" && a[0]["note"] == "owner-answered")
      #expect(!w.claudeCalls.contains { $0.kind == .model && $0.call.stdinText.contains("[[O1]]") }, "no model run at all for it")
    }
  }

  @Test("approvals through LocalPack: mcp_call → the request with its preflight → ✅ runs the tool once (its result posted), ❌ cancels, no reaction expires")
  func approvals() async throws {
    try await scenario { w in
      for n in 1...3 {
        w.world.answers["A\(n)"] = "<reply>요청 올릴게요</reply>" + E2EWorld.ping(n)
        try w.message("C0FAKECHAN2", ts: w.ts(100 * n), user: E2E_COLLEAGUE, text: "<@\(E2E_OWNER)> 핑 \(n)번 [[A\(n)]]")
      }
      let loop = try await w.boot()
      _ = try await loop.tick()
      // Each request got its prompt in its thread, bound to the posted message; nothing ran.
      let byN: [Int: JSONValue] = Dictionary(uniqueKeysWithValues: w.approvals.map { (Int($0["intent"]?["args"]?["n"]?.numberValue ?? 0), $0) })
      #expect(byN.count == 3 && byN.values.allSatisfy { $0["status"] == "pending" && !($0["approvalMsgTs"]?.stringValue ?? "").isEmpty })
      #expect(byN[1]?["intent"] == ["type": "mcp_call", "server": "e2e-tx", "tool": "fake_ping", "args": ["n": 1, "summary": "ping 1"]])
      let id = { (n: Int) in byN[n]?["id"]?.stringValue ?? "" }
      for n in 1...3 {
        let prompt = """
          <@\(E2E_COLLEAGUE)>님 요청으로 실행하려는 건이에요
          ping \(n) (e2e-tx.fake_ping)
          인자 `{"n":\(n),"summary":"ping \(n)"}`
          사전 확인: preflight ok for \(n)
          제가 보고 :white_check_mark: 누르면 실행돼요 :x:면 취소고 30분 지나면 만료돼요
          요청 번호 `#\(id(n))`
          """
        #expect(w.sent.contains { $0.text == prompt && $0.threadTs == w.ts(100 * n) }, "the request for \(n)")
      }
      #expect(w.packExecutes.isEmpty, "nothing runs before the ✅")
      try w.react(byN[1]?["approvalMsgTs"]?.stringValue ?? "", "white_check_mark", by: E2E_OWNER)
      try w.react(byN[2]?["approvalMsgTs"]?.stringValue ?? "", "x", by: E2E_OWNER)
      try w.react(byN[3]?["approvalMsgTs"]?.stringValue ?? "", "white_check_mark", by: E2E_COLLEAGUE)  // not the approver's: never counts
      _ = try await loop.tick()
      #expect(w.packExecutes.map { $0["n"]?.numberValue } == [1], "only the approver's ✅, once")
      #expect(w.packExecutes.first?["id"] == .string(id(1)), "the approval id is the requestId")
      #expect(w.sent.contains { $0.text == E2EWorld.pinged(1, id: id(1)) && $0.threadTs == w.ts(100) }, "the result in the thread")
      #expect(w.sent.contains { $0.text == ApprovalText.rejected(id(2)) && $0.threadTs == w.ts(200) })
      let done = w.approvals.first { $0["id"] == .string(id(1)) }
      #expect(done?["status"] == "done" && done?["result"] == "0xFAKE1")
      #expect(w.activity.contains { $0["kind"] == "action" && $0["status"] == "success" && $0["url"] == "https://example.com/tx/1" })
      w.clock.advance(31 * 60_000)
      _ = try await loop.tick()
      let status = Dictionary(uniqueKeysWithValues: w.approvals.map { ($0["id"]?.stringValue ?? "", $0["status"]?.stringValue ?? "") })
      #expect(status == [id(1): "done", id(2): "rejected", id(3): "expired"])
      #expect(w.sent.contains { $0.text == ApprovalText.expired(id(3)) && $0.threadTs == w.ts(300) })
      #expect(w.packExecutes.count == 1, "never twice")
      // The tx server ran with exactly HOME, PATH and its secretEnv (from .env); never the bot's other values.
      #expect(w.packExecutes.first?["env"] == ["E2E_TX_KEY_FILE": .string(w.keyFile), "HOME": .string(w.home), "PATH": .string(w.stub.path())])
      let lists = w.mcpReceived.filter { $0["msg"]?["method"] == "tools/list" }
      #expect(lists.count == 1 && lists.first?["env"] == ["HOME": .string(w.home), "PATH": .string(w.stub.path())], "tools/list once at boot, without the secret")
      let passed = w.sent.allSatisfy { $0.guardPassed }
      #expect(passed, "every send went through the real guard")
    }
  }

  @Test("review → the summary asks for ✅ → the owner's ✅ → the gh stub gets the review")
  func reviewApproval() async throws {
    try await scenario { w in
      w.world.answers["R1"] = #"<reply>리뷰 시작할게요</reply><action>{"type":"pr_review","repo":"example-org/example-repo","number":7}</action>"#
      try w.message("C0FAKECHAN1", ts: w.ts(100), user: E2E_COLLEAGUE, text: "<@\(E2E_OWNER)> example-org/example-repo#7 리뷰 부탁해요 [[R1]]")
      let finding = ReviewFinding(json: [
        "severity": "major", "path": "src/a.ts", "line": 3, "inline": true, "title_ko": "경계 조건", "title_en": "Boundary", "body_en": "Off by one.",
      ])
      var result = E2EWorld.cleanReview(headSha: w.world.headSha, at: Double(w.t0))
      result.findings = [finding]
      let loop = try await w.boot(review: result)
      _ = try await loop.tick()
      try await w.wait("the review summary with its ✅ prompt") { w.reviewJobs.first?.status == .awaitingApproval && w.reviewJobs.first?.approvalMsgTs != nil }
      #expect(w.ghCalls.allSatisfy { $0.kind != .ghWrite }, "nothing on GitHub before the ✅")
      let job = try #require(w.reviewJobs.first)
      try w.react(try #require(job.approvalMsgTs), "white_check_mark", by: E2E_OWNER)
      _ = try await loop.tick()
      try await w.wait("the GitHub post") { w.reviewJobs.first?.status == .posted }
      let writes = w.ghCalls.filter { $0.kind == .ghWrite }
      #expect(writes.count == 1 && writes[0].call.arguments.starts(with: ["api", "-X", "POST", "repos/example-org/example-repo/pulls/7/reviews"]))
      let body = try JSONParser.parse(writes[0].call.stdinText)
      #expect(body["event"] == "COMMENT" && body["comments"]?.arrayValue?.first?["path"] == "src/a.ts")
      let passed = w.sent.allSatisfy { $0.guardPassed }
      #expect(passed, "every send went through the real guard")
    }
  }
}

@Suite("composition root")
@BotActor
struct AssemblyTests {
  @Test("one slackme-guard path for the connector, the self-check, the review stages and the review context; one gate")
  func invariants() async throws {
    let w = try E2EWorld(shadow: true)
    defer { Task { await w.teardown() } }
    let guardBin = "/Applications/Some App.app/Contents/MacOS/slackme-guard"
    let assembly = BotAssembly(executablePath: "/Applications/Some App.app/Contents/MacOS/slackme-bot", home: w.home, processEnv: ["PATH": "/usr/bin:/bin"])
    #expect(assembly.guardBinary == guardBin)
    let cfg = try ConfigLoader.load(file: w.paths.configFile)
    let parts = try await assembly.makeParts(cfg: cfg, paths: w.paths, env: w.env, pack: NoPack())
    let poster = try #require(parts.poster as? ConnectorPoster)
    let check = try #require((parts.guardCheck as? RecordingGuardCheck)?.inner as? GuardSelfChecker)
    #expect(poster.gate != nil && poster.gate === check.gate, "the poster and the boot self-check share one gate (in-flight canary, backoff)")
    #expect(poster.setup.guardBinary == guardBin && check.guardBinary == guardBin)
    let router = try #require(parts.answer as? RoleRouter)
    #expect((router.stages as? ReviewStages)?.guardBinary == guardBin)
    #expect((parts.review as? ReviewWorker)?.ctx.guardBinary == guardBin)
    #expect(parts.quick is RoleRouter && (parts.knowledge as? BotKnowledge) != nil)
  }
}
