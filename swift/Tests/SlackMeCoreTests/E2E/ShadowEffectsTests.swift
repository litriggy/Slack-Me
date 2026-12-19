// Wave 2, P0 item 3: shadow is ENUMERATED, not assumed. One scenario through the real composition root reaches every
// external effect the bot has —
//   pack execute (LocalPack's tools/call: a ✅ on an approval the TS bot left pending, and the owner's own request
//   that runs at once — DESIGN A1),
//   the connector poster / the Web API poster (every reply), the Docs writer or the site publisher (the review
//   write-up), the gh poster (the owner's own review request posts at once: ownerAutoPost) —
// and under shadow NONE of them is called, while the same scenario live calls each one. Default-deny: in shadow every
// recorded CLI call and HTTP request must be a known read (or the one boot canary), anything else fails the test. The
// boot line must show shadow for the right reason only (no guard or pack problem), so the shadow half cannot pass by
// failing its self-check.
import Foundation
@testable import SlackMeCore
import SlackMeGuards
import SlackMeKit
import SlackMePack
import SlackMeReview
import SlackMeTesting
import Testing

/// Reads the Web API reader may make; anything else in shadow is a failure.
private let readMethods: Set<String> = ["auth.test", "search.messages", "conversations.replies", "conversations.history", "reactions.get", "users.info"]

/// Review jobs the live bot left behind (seeded before boot): #8 waits for the ✅ the owner has given, #9 is queued.
@BotActor
private func seedLiveReviews(_ w: E2EWorld) throws {
  let result = E2EWorld.cleanReview(headSha: w.world.headSha, at: Double(w.t0))
  let jobs: [ReviewJob] = [
    ReviewJob(
      id: "live0008", repo: "example-org/example-repo", number: 8, requester: E2E_COLLEAGUE, channel: "C0FAKECHAN1", threadTs: w.ts(-300),
      createdAt: Double(w.t0 - 60_000), status: .awaitingApproval, attempts: 1, result: result, approvalMsgTs: w.ts(-290), approvalAt: Double(w.t0 - 50_000)),
    ReviewJob(
      id: "live0009", repo: "example-org/example-repo", number: 9, requester: E2E_COLLEAGUE, channel: "C0FAKECHAN1", threadTs: w.ts(-200),
      createdAt: Double(w.t0 - 30_000), status: .queued),
  ]
  try ReviewStore(stateDir: w.root.paths.stateDir).mutate { $0.append(contentsOf: jobs.map(\.json)) }
  try w.react(w.ts(-290), "white_check_mark", by: E2E_OWNER)
}

/// Review S3: the boot hook check passed through S's HookCanary and the real `slackme-guard verify` — one canary run for
/// this version, shared with the review's stage B — and says so in the log and on the dashboard.
@BotActor
private func expectBootHookCheck(_ w: E2EWorld, _ loop: PollLoop) async throws {
  try await w.wait("the boot hook check") { loop.hookCheckLine != nil }
  #expect(loop.hookCheckLine == StatusLine(label: "가드 확인(훅)", value: "통과 · 2.1.346"))
  #expect(w.logs.lines.contains("[guard] 가드 확인(훅) 통과 · claude 2.1.346"))
  #expect(w.claudeCalls.filter { $0.kind == .hookCanary }.count == 1, "one hook canary per claude version per process")
}

@BotActor
private func runScenario(_ w: E2EWorld) async throws -> PollLoop {
  w.world.answers = [
    "A1": "<reply>보낼게요</reply>" + E2EWorld.ping(5),
    "A2": "<reply>바로 할게요</reply>" + E2EWorld.ping(6),
    "A3": #"<reply>리뷰 시작할게요</reply><action>{"type":"pr_review","repo":"example-org/example-repo","number":7}</action>"#,
  ]
  try w.message("C0FAKECHAN2", ts: w.ts(100), user: E2E_COLLEAGUE, text: "<@\(E2E_OWNER)> 핑 5번 보내 주세요 [[A1]]")
  try w.message("C0FAKECHAN1", ts: w.ts(200), user: E2E_OWNER, text: "<@\(E2E_OWNER)> 핑 6번 [[A2]]")
  try w.message("C0FAKECHAN1", ts: w.ts(300), user: E2E_OWNER, text: "<@\(E2E_OWNER)> example-org/example-repo#7 리뷰해 줘 [[A3]]")
  try w.seedPendingApproval(
    id: "seed1", n: 9, channel: "C0FAKECHAN2", threadTs: w.ts(-120), approvalMsgTs: w.ts(-110), requester: E2E_COLLEAGUE, createdAt: w.t0 - 60_000)
  try w.react(w.ts(-110), "white_check_mark", by: E2E_OWNER)
  let loop = try await w.boot()
  try await loop.start()
  _ = try await loop.tick()
  // The review runs in the background: wait for its end (live: on GitHub; shadow: the summary went to shadow.log).
  let reviewThread = w.ts(300)
  try await w.wait("the review to finish") {
    let mine = w.reviewJobs.first { $0.number == 7 }
    if !w.shadow { return mine?.status == .posted || mine?.status == .failed }
    let posts = w.activity.filter { $0["kind"] == "post" && $0["threadTs"] == .string(reviewThread) }
    return mine?.result != nil && posts.count >= 2 && mine?.status == .notPosted
  }
  await (w.parts?.review as? ReviewWorker)?.settle()
  return loop
}

@Suite("e2e: shadow is enumerated", .serialized)
@BotActor
struct ShadowEffectsTests {
  static let cases: [(E2EWorld.Transport, E2EWorld.Writeup)] = [(.connector, .doc), (.connector, .site), (.webapi, .doc)]

  @Test("shadow: no pack execute, no Slack post, no Docs write-up, no site publish, no GitHub post — only known reads", arguments: [0, 1, 2])
  func shadowCallsNothing(_ i: Int) async throws {
    let (transport, writeup) = Self.cases[i]
    let w = try E2EWorld(shadow: true, transport: transport, writeup: writeup)
    let loop: PollLoop
    do {
      try seedLiveReviews(w)
      loop = try await runScenario(w)
    } catch {
      await w.teardown()
      throw error
    }
    defer { Task { await w.teardown() } }

    #expect(loop.shadow)
    try await expectBootHookCheck(w, loop)
    let bootLine = w.logs.lines.first { $0.hasPrefix("[boot] SlackMe 봇 시작") } ?? ""
    #expect(bootLine.contains("SHADOW 모드(게시 안 함)") && !bootLine.contains("가드 점검 실패") && !bootLine.contains("팩 문제"), "\(bootLine)")
    #expect(!w.logs.lines.contains { $0.hasPrefix("[boot] 가드 점검 실패") || $0.hasPrefix("[boot] 팩") }, "\(w.logs.lines)")

    #expect(w.packExecutes.isEmpty, "pack execute under shadow: \(w.packExecutes)")
    // Shadow still runs the read-only preflight for an approval request (as it did with the old pack); no other tool.
    let toolCalls = w.mcpReceived.compactMap { $0["msg"]?["method"] == "tools/call" ? $0["msg"]?["params"]?["name"]?.stringValue : nil }
    #expect(toolCalls.allSatisfy { $0 == "fake_check" } && !toolCalls.isEmpty, "\(toolCalls)")
    let claude = w.claudeCalls
    let effects = claude.filter { $0.kind.isEffect }.map { $0.call.arguments.prefix(12).joined(separator: " ") }
    #expect(effects.isEmpty, "claude effects under shadow: \(effects)")
    let unknown = claude.compactMap { if case let .unknown(a) = $0.kind { a } else { nil } }
    #expect(unknown.isEmpty, "unclassified claude calls: \(unknown)")
    #expect(claude.filter { $0.kind == .canary }.count == (transport == .connector ? 1 : 0), "exactly the boot canary")
    #expect(claude.contains { $0.kind == .model }, "the scenario did reach the models")
    #expect(w.ghCalls.isEmpty, "gh under shadow: \(w.ghCalls.map { $0.call.arguments })")
    #expect(w.gitCalls.isEmpty)
    let methods = w.http.map(\.method)
    #expect(methods.allSatisfy { readMethods.contains($0) }, "HTTP under shadow: \(methods)")
    if transport == .webapi { #expect(methods.contains("search.messages")) }

    // What shadow did instead: the replies are in shadow.log; no approval changed (the ✅'d one the TS bot left stays
    // pending for the live bot), each would-be decision recorded once.
    #expect(w.state("shadow.log").contains("<@\(E2E_COLLEAGUE)>님 요청으로 실행하려는 건이에요\nping 5 (e2e-tx.fake_ping)"), "the colleague's approval prompt")
    #expect(w.state("shadow.log").contains("`#seed1` shadow 모드라 실행 안 했어요"))
    let statuses = Dictionary(uniqueKeysWithValues: w.approvals.map { ($0["id"]?.stringValue ?? "", $0["status"]?.stringValue ?? "") })
    #expect(statuses["seed1"] == "pending")
    #expect(statuses.values.allSatisfy { $0 == "pending" }, "\(statuses)")
    let shadowActions = w.activity.filter { $0["kind"] == "action" }
    #expect(shadowActions.allSatisfy { $0["status"] == "shadow" } && shadowActions.count == 2, "seed1's ✅ and the owner's own request: \(shadowActions)")
    _ = try await loop.tick()  // the ✅ is still there: nothing more is recorded or run
    #expect(w.activity.filter { $0["kind"] == "action" }.count == 2 && w.packExecutes.isEmpty)
    // Reviews (M8): the live bot's records are never claimed or finished; the shadow request ends terminal and marked.
    let jobs = Dictionary(uniqueKeysWithValues: w.reviewJobs.map { ($0.number, $0) })
    #expect(jobs[7]?.result != nil, "the review itself ran")
    #expect(jobs[7]?.status == .notPosted && jobs[7]?.note == "shadow 모드라 GitHub에 올리지 않음" && jobs[7]?.extra["shadow"] == .bool(true))
    #expect(jobs[8]?.status == .awaitingApproval, "the live one the owner ✅'d stays waiting for the live bot")
    #expect(jobs[9]?.status == .queued && jobs[9]?.result == nil, "the live queued one is not run by shadow")
    #expect(w.activity.contains { $0["kind"] == "review" && $0["status"] == "shadow" && $0["number"] == 8 }, "the would-be ✅ logged")
    if transport == .connector { #expect(!w.state("guard-canary.json").isEmpty, "the canary passed at boot") }
  }

  @Test("live: the same scenario calls the pack, the poster, the write-up and GitHub", arguments: [0, 1, 2])
  func liveCallsEach(_ i: Int) async throws {
    let (transport, writeup) = Self.cases[i]
    let w = try E2EWorld(shadow: false, transport: transport, writeup: writeup)
    let loop: PollLoop
    do { loop = try await runScenario(w) } catch {
      await w.teardown()
      throw error
    }
    defer { Task { await w.teardown() } }

    #expect(!loop.shadow)
    #expect(loop.parts.pack is LocalPack, "the pack is the config's (mcpServers)")
    try await expectBootHookCheck(w, loop)
    let bootLine = w.logs.lines.first { $0.hasPrefix("[boot] SlackMe 봇 시작") } ?? ""
    #expect(bootLine.hasSuffix(" · LIVE"), "\(bootLine)")

    let executes = w.packExecutes.map { $0["n"]?.numberValue ?? 0 }.sorted()
    #expect(executes == [6, 9], "the owner's own request and the ✅ on the pending one: \(executes)")
    // A1: the owner's own request ran at once, without a request for approval; the colleague's (5) waits for the ✅.
    let own = w.approvals.first { $0["intent"]?["args"]?["n"] == 6 }
    #expect(own?["status"] == "done" && w.packExecutes.contains { $0["id"] == own?["id"] })
    #expect(!w.sent.contains { $0.text.contains("ping 6 (e2e-tx.fake_ping)") && $0.text.contains("요청 번호") }, "no approval request for the owner's own")
    #expect(w.approvals.first { $0["intent"]?["args"]?["n"] == 5 }?["status"] == "pending")
    #expect(w.packExecutes.first { $0["n"] == 9 }?["id"] == "seed1", "the TS bot's pending approval keeps its id as the requestId")
    let kinds = w.claudeCalls.map(\.kind)
    switch transport {
    case .connector: #expect(kinds.contains(.slackSend), "the connector poster")
    case .webapi: #expect(w.http.contains { $0.method == "chat.postMessage" }, "the Web API poster")
    }
    switch writeup {
    case .doc: #expect(kinds.contains(.docsWrite), "the Docs writer")
    case .site: #expect(kinds.contains(.sitePublish), "the site publisher")
    }
    #expect(w.ghCalls.contains { $0.kind == .ghWrite }, "the gh poster")
    #expect(w.reviewJobs.first?.status == .posted)
    // Review H2: stage B and the write-up ran behind the hook gate, whose canary (S's HookCanary, through the real
    // `slackme-guard verify` hook) ran once for this claude version and recorded the pass in its own state file.
    #expect(
      kinds.filter { $0 == .hookCanary }.count == 1,
      "one hook canary per claude version per process")
    #expect(GuardCanaryState(stateDir: w.root.paths.stateDir, name: HookCanary.stateName).passedVersion != nil)
  }
}
