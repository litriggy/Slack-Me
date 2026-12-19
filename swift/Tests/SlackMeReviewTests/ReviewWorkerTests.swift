// Ported from test/review-worker.test.ts: queue → analysis → doc → Slack summary → owner's ✅/❌/expiry → GitHub, with
// fakes for the analysis, the doc/site writers and the GitHub poster (WorkerDeps.impl). Each test has its own scratch
// data root and state dir (TS shares one per file; every test there uses its own PR numbers, so nothing depends on it).
import Foundation
import os
import SlackMeReview
import SlackMeTesting
import Testing

let OWNER = "U0FAKEOWNER"

/// Distinct reviewedAt per fake result (TS: Date.now() + Math.random()): the "reused write-up" check keys on equality.
private let reviewedAtSeq = OSAllocatedUnfairLock(initialState: 0)

func fakeResult(_ findings: Int) -> ReviewResult {
  let n = reviewedAtSeq.withLock { s in
    s += 1
    return s
  }
  return ReviewResult(
    pr: PrInfo(title: "t", url: "u", author: "fake-author", headSha: "abc1234", base: "main", additions: 1, deletions: 1, isDraft: false, files: ["src/app/service.ts"]),
    summaryKo: "요약이에요.", summaryEn: "Summary.",
    findings: (0..<findings).map { i in
      ReviewFinding(path: "src/app/service.ts", line: 10 + i, severity: .major, titleKo: "이슈 \(i)", bodyEn: "need to check", whyKo: "이유", inline: true)
    },
    dropped: [], approveBlockers: [],
    stats: .init(agyOk: true, agyCandidates: 1, codeReviewOk: true, truncated: false, minutes: 1),
    reviewedAt: Double(jsDateNow()) + Double(n) / 1000)
}

/// What one `deps()` records (TS: the posts / gh arrays of that call).
final class Recorded: Sendable {
  private let state = OSAllocatedUnfairLock(initialState: (posts: [String](), gh: [String]()))
  var posts: [String] { state.withLock { $0.posts } }
  var gh: [String] { state.withLock { $0.gh } }
  func post(_ text: String) -> Int {
    state.withLock { s in
      s.posts.append(text)
      return s.posts.count
    }
  }
  func posted() { state.withLock { $0.gh.append("posted") } }
}

/// The module-level `sitePublishes` counter.
final class Counter: Sendable {
  private let n = OSAllocatedUnfairLock(initialState: 0)
  var value: Int { n.withLock { $0 } }
  func bump() { n.withLock { $0 += 1 } }
}

@BotActor
final class Harness {
  let root: TempDataRoot
  let ctx: ReviewContext
  let worker: ReviewWorker
  /// The test data root's config with the doc set, no site, autoApprove and ownerAutoPost off.
  var cfg: Config
  let sitePublishes = Counter()

  init() throws {
    root = try TempDataRoot()
    var c = try root.config()
    c.review.doc = .init(id: "doc", bodyId: "node", anchorId: "a.1", url: "https://claude.ai/artifact/DOC")
    c.review.site = nil  // these tests run the legacy doc path; the site path has its own test with a fake publisher
    c.review.autoApprove = false  // the ✅ flow; autoApprove has its own tests
    c.review.ownerAutoPost = false
    cfg = c
    let env = root.env(["PRIVATE_TERMS": "zzfakesidezz"])
    ctx = ReviewContext(paths: root.paths, env: env, persona: PersonaContext(cfg: c, env: env), guardBinary: "/nonexistent/slackme-guard", home: root.base)
    worker = ReviewWorker(ctx: ctx, cfg: c, engine: nil, pages: nil, text: nil)
  }

  deinit { root.remove() }

  var siteCfg: Config {
    var c = cfg
    c.review.site = .init(slug: "slug", url: "https://claude.ai/artifact/SITE")
    return c
  }

  func req(_ n: Int, _ requester: String = "U0FAKECOLL1", force: Bool? = nil) -> ReviewRequest {
    ReviewRequest(repo: "example-org/example-repo", number: n, requester: requester, channel: "C0FAKECHAN1", threadTs: "1.1", force: force)
  }

  func enqueue(_ r: ReviewRequest, cfg: Config? = nil) throws -> EnqueueResult { try ReviewPipeline.enqueue(cfg ?? self.cfg, r, ctx: ctx) }

  func enqueueOk(_ r: ReviewRequest) throws -> ReviewJob {
    guard case let .ok(job) = try enqueue(r) else { throw BotError("enqueue declined") }
    return job
  }

  func job(_ id: String) -> ReviewJob? { ctx.store.job(id) }

  /// deps(over): fakes for everything the worker calls.
  func deps(
    findings: Int = 2, reactions: [Reaction] = [], docOk: Bool = true,
    runReview: (@Sendable (ReviewJob, Config) async throws -> ReviewResult)? = nil
  ) -> (d: WorkerDeps, rec: Recorded) {
    let rec = Recorded()
    let counter = sitePublishes
    let impl = WorkerImpl(
      runReview: runReview ?? { _, _ in fakeResult(findings) },
      addToReviewDoc: { _, _ in docOk },
      postGithubReview: { job, _ in
        rec.posted()
        return GitHubPostResult(url: "https://github.com/x/pull/1#pullrequestreview-1", event: (job.result?.findings.isEmpty ?? true) ? "APPROVE" : "COMMENT")
      },
      publishSite: { _ in
        counter.bump()
        return "https://claude.ai/artifact/SITE"
      },
      // the page counts as shared and up to date in these tests
      shareableLink: { c, repo, n in c.review.site.map { "\($0.url)#\(jsSplit(repo, "/")[1])-\(n)" } })
    let d = WorkerDeps(
      cfg: cfg, ownerId: OWNER,
      post: { _, _, text in "1700000000.\(jsPadStart(String(rec.post(text)), 6, "0"))" },
      getReactions: { _, _ in reactions }, impl: impl)
    return (d, rec)
  }
}

func with(_ d: WorkerDeps, cfg: Config? = nil, reactions: [Reaction]? = nil) -> WorkerDeps {
  var x = d
  if let cfg { x.cfg = cfg }
  if let reactions { x.getReactions = { _, _ in reactions } }
  return x
}

func matches(_ s: String?, _ re: String) -> Bool { JSRegex(re).test(s ?? "") }

@Suite("review-worker (test/review-worker.test.ts)")
@BotActor
struct ReviewWorkerTests {
  // TS: test("site configured: summary links the review's section, site republished after summary and after posting")
  @Test("site configured: summary links the review's section, site republished after summary and after posting")
  func siteConfigured() async throws {
    let h = try Harness()
    let s = h.deps(findings: 1)
    let q = try h.enqueueOk(h.req(30))
    let before = h.sitePublishes.value
    try await h.worker.processJob(with(s.d, cfg: h.siteCfg), q.id)
    #expect(matches(s.rec.posts.first, #"리뷰 페이지 https:\/\/claude\.ai\/artifact\/SITE#example-repo-30"#))
    await h.worker.settle()
    #expect(h.sitePublishes.value == before + 1)
    await h.worker.checkReviewApprovals(with(s.d, cfg: h.siteCfg, reactions: [Reaction(name: "white_check_mark", users: [OWNER])]))
    await h.worker.settle()
    #expect(h.job(q.id)?.status == .posted)
    #expect(h.sitePublishes.value == before + 2)
    // ❌ takes the review off the shared page: the site is republished
    let r2 = h.deps(findings: 1)
    let q2 = try h.enqueueOk(h.req(31))
    try await h.worker.processJob(with(r2.d, cfg: h.siteCfg), q2.id)
    await h.worker.settle()
    let mid = h.sitePublishes.value
    await h.worker.checkReviewApprovals(with(r2.d, cfg: h.siteCfg, reactions: [Reaction(name: "x", users: [OWNER])]))
    await h.worker.settle()
    #expect(h.job(q2.id)?.status == .rejected)
    #expect(h.sitePublishes.value == mid + 1)
  }

  // TS: test("enqueue: repo allowlist, dedupe while running")
  @Test("enqueue: repo allowlist, dedupe while running")
  func enqueueRules() throws {
    let h = try Harness()
    var other = h.req(1)
    other.repo = "other-org/other-repo"
    guard case let .declined(reason) = try h.enqueue(other) else { Issue.record("expected a refusal"); return }
    #expect(matches(reason, #"^`other-org\/other-repo` 는 제가 리뷰하는 저장소가 아니에요 \(.+ 저장소만 봐요\)\.$"#))
    guard case .ok = try h.enqueue(h.req(2)) else { Issue.record("expected ok"); return }
    guard case .declined = try h.enqueue(h.req(2)) else { Issue.record("expected a refusal"); return }
  }

  // TS: test("issues found → summary with ✅ prompt; owner ✅ → GitHub post")
  @Test("issues found → summary with ✅ prompt; owner ✅ → GitHub post")
  func issuesFound() async throws {
    let h = try Harness()
    let (d, rec) = h.deps(findings: 2)
    let q = try h.enqueueOk(h.req(10))
    try await h.worker.processJob(d, q.id)
    var j = try #require(h.job(q.id))
    #expect(j.status == .awaitingApproval)
    #expect(j.docAdded == true)
    #expect(!(j.approvalMsgTs ?? "").isEmpty)
    #expect(matches(rec.posts.first, "실질적인 이슈 2개 있어요"))
    #expect(matches(rec.posts.first, "GitHub에 라인 코멘트로 올라가요"))
    #expect(matches(rec.posts.first, #"리뷰 페이지 https:\/\/claude\.ai\/artifact\/DOC"#))
    #expect(rec.gh.count == 0, "nothing goes to GitHub before the ✅")
    #expect(h.worker.awaitingCount() >= 1)

    // a colleague's ✅ does not count
    await h.worker.checkReviewApprovals(with(d, reactions: [Reaction(name: "white_check_mark", users: ["U0FAKECOLL1"])]))
    #expect(h.job(q.id)?.status == .awaitingApproval)
    // the owner's ✅ posts it, once
    let ok = with(d, reactions: [Reaction(name: "white_check_mark", users: [OWNER])])
    await h.worker.checkReviewApprovals(ok)
    await h.worker.checkReviewApprovals(ok)
    j = try #require(h.job(q.id))
    #expect(j.status == .posted)
    #expect(rec.gh.count == 1)
    #expect(matches(rec.posts.last, "코멘트 2개 올렸어요"))
  }

  // TS: test("same commit re-requested after posting → points to the posted review, no second post")
  @Test("same commit re-requested after posting → points to the posted review, no second post")
  func sameCommit() async throws {
    let h = try Harness()
    let first = h.deps(findings: 1)
    let q = try h.enqueueOk(h.req(20))
    try await h.worker.processJob(first.d, q.id)
    await h.worker.checkReviewApprovals(with(first.d, reactions: [Reaction(name: "white_check_mark", users: [OWNER])]))
    #expect(h.job(q.id)?.status == .posted)
    let again = h.deps(findings: 1)  // same headSha (abc1234)
    let q2 = try h.enqueueOk(h.req(20))
    try await h.worker.processJob(again.d, q2.id)
    #expect(h.job(q2.id)?.status == .notPosted)
    #expect(matches(again.rec.posts.first, "GitHub에도 올라가 있어요 https://github.com"))
    #expect(again.rec.gh.count == 0)
    #expect(h.worker.awaitingCount() == h.ctx.store.jobs().filter { $0.status == .awaitingApproval }.count)
  }

  // TS: test("owner ❌ → not posted")
  @Test("owner ❌ → not posted")
  func ownerRejects() async throws {
    let h = try Harness()
    let (d, rec) = h.deps(findings: 1)
    let q = try h.enqueueOk(h.req(11, OWNER))
    try await h.worker.processJob(d, q.id)
    await h.worker.checkReviewApprovals(with(d, reactions: [Reaction(name: "x", users: [OWNER]), Reaction(name: "white_check_mark", users: [OWNER])]))
    #expect(h.job(q.id)?.status == .rejected)
    #expect(rec.gh.count == 0)
    #expect(matches(rec.posts.last, "GitHub에 안 올릴게요"))
  }

  // TS: test("clean review → approve prompt; blockers → no prompt; expiry")
  @Test("clean review → approve prompt; blockers → no prompt; expiry")
  func cleanBlockersExpiry() async throws {
    let h = try Harness()
    let clean = h.deps(findings: 0)
    let q = try h.enqueueOk(h.req(12))
    try await h.worker.processJob(clean.d, q.id)
    #expect(matches(clean.rec.posts.first, "문제없어 보여요"))
    #expect(matches(clean.rec.posts.first, "GitHub에서 승인돼요"))

    let blocked = h.deps(findings: 0, runReview: { _, _ in
      var r = fakeResult(0)
      r.approveBlockers = ["diff가 커서 일부만 봄"]
      return r
    })
    let q2 = try h.enqueueOk(h.req(13))
    try await h.worker.processJob(blocked.d, q2.id)
    #expect(h.job(q2.id)?.status == .notPosted)
    #expect(matches(blocked.rec.posts.first, #"GitHub엔 안 올려요 \(diff가 커서 일부만 봄\)"#))

    // expiry: approval older than the TTL
    let ttl = h.cfg.review.approvalTtlHours * 3_600_000
    try h.ctx.store.update(q.id) { $0.approvalAt = Double(jsDateNow()) - (ttl + 1000) }
    await h.worker.checkReviewApprovals(clean.d)
    #expect(h.job(q.id)?.status == .expired)
  }

  // TS: test("ownerAutoPost: the owner's own request posts right away; colleagues still wait")
  @Test("ownerAutoPost: the owner's own request posts right away; colleagues still wait")
  func ownerAutoPost() async throws {
    let h = try Harness()
    var auto = h.cfg
    auto.review.ownerAutoPost = true
    let own = h.deps(findings: 1)
    let q = try h.enqueueOk(h.req(14, OWNER))
    try await h.worker.processJob(with(own.d, cfg: auto), q.id)
    #expect(h.job(q.id)?.status == .posted)
    #expect(own.rec.gh.count == 1)
    let col = h.deps(findings: 1)
    let q2 = try h.enqueueOk(h.req(15))
    try await h.worker.processJob(with(col.d, cfg: auto), q2.id)
    #expect(h.job(q2.id)?.status == .awaitingApproval)
    #expect(col.rec.gh.count == 0)
  }

  // TS: test("analysis failure → short message, job failed; private term never posted")
  @Test("analysis failure → short message, job failed; private term never posted")
  func analysisFailure() async throws {
    let h = try Harness()
    let f = h.deps(runReview: { _, _ in throw ReviewUserError("#16 은 열려 있는 PR이 아니에요 (MERGED).") })
    let q = try h.enqueueOk(h.req(16))
    try await h.worker.processJob(f.d, q.id)
    #expect(h.job(q.id)?.status == .failed)
    #expect(matches(f.rec.posts.first, "열려 있는 PR이 아니에요"))

    let leak = h.deps(runReview: { _, _ in
      var r = fakeResult(1)
      r.summaryKo = "zzfakesidezz 관련"
      r.findings[0].titleKo = "zzfakesidezz 프로젝트"
      return r
    })
    let q2 = try h.enqueueOk(h.req(17))
    try await h.worker.processJob(leak.d, q2.id)
    #expect(leak.rec.posts.allSatisfy { !JSRegex("zzfakesidezz", "i").test($0) })
  }

  // TS: test("no link while the page can't be opened; forced rerun of a posted commit never asks to post again")
  @Test("no link while the page can't be opened; forced rerun of a posted commit never asks to post again")
  func noLinkForcedRerun() async throws {
    let h = try Harness()
    var noShare = h.deps(findings: 1)
    noShare.d.impl?.shareableLink = { _, _, _ in nil }
    let q = try h.enqueueOk(h.req(40))
    try await h.worker.processJob(with(noShare.d, cfg: h.siteCfg), q.id)
    #expect(!(noShare.rec.posts.first ?? "").contains("리뷰 페이지"), "\(noShare.rec.posts.first ?? "")")
    await h.worker.checkReviewApprovals(with(noShare.d, cfg: h.siteCfg, reactions: [Reaction(name: "white_check_mark", users: [OWNER])]))
    #expect(h.job(q.id)?.status == .posted)
    // "다시 돌려" on the same commit: analysis runs again, summary says it's already on GitHub, no ✅ prompt
    let again = h.deps(findings: 1)
    let q2 = try h.enqueueOk(h.req(40, force: true))
    try await h.worker.processJob(with(again.d, cfg: h.siteCfg), q2.id)
    #expect(h.job(q2.id)?.status == .notPosted)
    #expect(matches(again.rec.posts.first, "이미 GitHub에 올라가 있어요"))
    #expect(!(again.rec.posts.first ?? "").contains("누르면"))
    #expect(again.rec.gh.count == 0)
    await h.worker.settle()
  }

  // TS: test("autoApprove: a clean review is approved right away, issues still wait for the ✅, waiting approvals go out")
  @Test("autoApprove: a clean review is approved right away, issues still wait for the ✅, waiting approvals go out")
  func autoApprove() async throws {
    let h = try Harness()
    var autoCfg = h.cfg
    autoCfg.review.autoApprove = true
    let clean = h.deps(findings: 0)
    let q = try h.enqueueOk(h.req(50))
    try await h.worker.processJob(with(clean.d, cfg: autoCfg), q.id)
    #expect(h.job(q.id)?.status == .posted)
    #expect(clean.rec.gh.count == 1)
    #expect(!(clean.rec.posts.first ?? "").contains("누르면"), "\(clean.rec.posts.first ?? "")")
    #expect(matches(clean.rec.posts.last, "GitHub에서 승인 드렸습니다"))

    let issues = h.deps(findings: 1)
    let q2 = try h.enqueueOk(h.req(51))
    try await h.worker.processJob(with(issues.d, cfg: autoCfg), q2.id)
    #expect(h.job(q2.id)?.status == .awaitingApproval)
    #expect(issues.rec.gh.count == 0)

    // an approval that was waiting before autoApprove was switched on: posted on the next check, no reaction needed
    let waiting = h.deps(findings: 0)
    let q3 = try h.enqueueOk(h.req(52))
    try await h.worker.processJob(waiting.d, q3.id)  // autoApprove off: waits
    #expect(h.job(q3.id)?.status == .awaitingApproval)
    await h.worker.checkReviewApprovals(with(waiting.d, cfg: autoCfg, reactions: []))
    #expect(h.job(q3.id)?.status == .posted)
    #expect(h.job(q2.id)?.status == .awaitingApproval)  // the one with issues still waits
  }

  // TS: test("autoApprove: if the commit is already approved by the owner, record it quietly (no Slack post, no second approval)")
  @Test("autoApprove: if the commit is already approved by the owner, record it quietly (no Slack post, no second approval)")
  func alreadyApproved() async throws {
    let h = try Harness()
    var autoCfg = h.cfg
    autoCfg.review.autoApprove = true
    var already = h.deps(findings: 0)
    already.d.impl?.postGithubReview = { _, _ in
      GitHubPostResult(url: "https://github.com/x/pull/1#pullrequestreview-9", skipped: "이 커밋은 이미 승인돼 있어요.", quiet: true)
    }
    let q = try h.enqueueOk(h.req(60))
    try await h.worker.processJob(with(already.d, cfg: autoCfg), q.id)
    let j = try #require(h.job(q.id))
    #expect(j.status == .posted)
    #expect(j.githubUrl == "https://github.com/x/pull/1#pullrequestreview-9")
    #expect(already.rec.posts.count == 1)  // only the summary, no "already approved" chatter
  }
}
