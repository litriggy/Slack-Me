import SlackMeKit

// review-worker.ts: runs queued PR reviews one at a time in the background (the poll loop never waits on one), then
//   1. posts a short Slack summary in the request thread (linking the review's section on the shared site), with a ✅
//      prompt when there is something to post on GitHub,
//   2. republishes the shared review website with this review on it (diagram per issue),
//   3. after the owner's ✅ — or right away for his own requests when review.ownerAutoPost is on — posts the GitHub
//      review from his account (line comments, or an approval) and refreshes the site.
// Without review.site configured, the legacy Claude Docs write-up (review.doc) is used instead.

/// review-worker.ts WorkerDeps.impl: stand-ins for the analysis, the doc/site writers and the GitHub poster (tests).
public struct WorkerImpl: Sendable {
  public var runReview: (@Sendable (ReviewJob, Config) async throws -> ReviewResult)?
  public var addToReviewDoc: (@Sendable (Config.ReviewDoc, String) async throws -> Bool)?
  /// (job, docUrl) → what happened on GitHub.
  public var postGithubReview: (@Sendable (ReviewJob, String?) async throws -> GitHubPostResult)?
  public var publishSite: (@Sendable (Config) async throws -> String?)?
  public var shareableLink: (@Sendable (Config, String, Int) -> String?)?
  public init(
    runReview: (@Sendable (ReviewJob, Config) async throws -> ReviewResult)? = nil,
    addToReviewDoc: (@Sendable (Config.ReviewDoc, String) async throws -> Bool)? = nil,
    postGithubReview: (@Sendable (ReviewJob, String?) async throws -> GitHubPostResult)? = nil,
    publishSite: (@Sendable (Config) async throws -> String?)? = nil, shareableLink: (@Sendable (Config, String, Int) -> String?)? = nil
  ) {
    self.runReview = runReview
    self.addToReviewDoc = addToReviewDoc
    self.postGithubReview = postGithubReview
    self.publishSite = publishSite
    self.shareableLink = shareableLink
  }
}

/// review-worker.ts WorkerDeps.
public struct WorkerDeps: Sendable {
  /// Shadow mode: never post to GitHub or republish the review site (Slack posts are already shadowed by post()).
  public var shadow: Bool
  public var cfg: Config
  public var ownerId: String
  public var post: @Sendable (_ channel: String, _ threadTs: String, _ text: String) async throws -> String?
  public var getReactions: @Sendable (_ channel: String, _ ts: String) async throws -> [Reaction]
  public var impl: WorkerImpl?
  public init(
    shadow: Bool = false, cfg: Config, ownerId: String, post: @escaping @Sendable (String, String, String) async throws -> String?,
    getReactions: @escaping @Sendable (String, String) async throws -> [Reaction], impl: WorkerImpl? = nil
  ) {
    self.shadow = shadow
    self.cfg = cfg
    self.ownerId = ownerId
    self.post = post
    self.getReactions = getReactions
    self.impl = impl
  }
}

@BotActor
public final class ReviewWorker: ReviewService {
  public let ctx: ReviewContext
  /// The config enqueue uses before start (then the host's).
  public private(set) var cfg: Config
  public let runner: ReviewRunner
  public let github: GitHubPoster
  public let docs: DocsWriter
  public let site: SitePublisher
  /// The local PR tour (A's renderer); nil: no tours.
  let pages: (any ReviewPages)?
  /// Tests: stand-ins (and, as in TS, no tours while set).
  public var impl: WorkerImpl?
  /// How long the idle loop sleeps when nothing is queued (wake() cuts it short).
  public var idleWait: Duration = .seconds(60)

  private var deps: WorkerDeps?
  /// Shadow: review jobs whose would-be ✅ / ❌ this process has already logged (never repeated every tick).
  private var shadowNoted = Set<String>()
  private var loop: Task<Void, Never>?
  private var waiter: CheckedContinuation<Void, Never>?
  private var waitGen = 0
  /// Fire-and-forget site refreshes still running (tests await them with settle()).
  private var pending: [Task<Bool, Never>] = []

  /// - engine: A's ReviewEngine (the three stage runs; nil: reviews fail with an internal error). - pages: A's
  ///   ReviewPages (site HTML, tours). - text: A's TextEngine for the site's missing diagrams. The composition root
  ///   (SlackMeCore BotAssembly) passes A's RoleRouter and Render.Pages.
  public init(ctx: ReviewContext, cfg: Config, engine: (any ReviewEngine)?, pages: (any ReviewPages)?, text: (any TextEngine)?) {
    self.ctx = ctx
    self.cfg = cfg
    github = GitHubPoster(ctx: ctx)
    runner = ReviewRunner(ctx: ctx, engine: engine, github: github)
    docs = DocsWriter(ctx: ctx)
    site = SitePublisher(ctx: ctx, pages: pages, text: text)
    self.pages = pages
  }

  var store: ReviewStore { ctx.store }
  nonisolated private func log(_ scope: String, _ parts: String...) { Log.write(scope, parts) }

  // MARK: ReviewService

  public func start(_ host: ReviewHost) {
    cfg = host.cfg
    let d = WorkerDeps(shadow: host.shadow, cfg: host.cfg, ownerId: host.ownerId, post: host.post, getReactions: host.reactions, impl: impl)
    deps = d
    startWorker(d)
  }

  public func enqueue(_ req: ReviewRequest) -> EnqueueResult {
    do {
      let r = try ReviewPipeline.enqueue(deps?.cfg ?? cfg, req, ctx: ctx)
      // Shadow (wave 2): the job is marked, so the shadow worker leaves the live bot's jobs alone and the live worker
      // never runs or posts this one after the switch.
      if case let .ok(job) = r, deps?.shadow == true, let marked = try update(job.id, { $0.extra["shadow"] = true }) { return .ok(marked) }
      return r
    } catch {
      // TS throws into the core, which answers with its generic error.
      log("review", "접수 실패:", jsSlice(jsMessage(error), 0, 200))
      return .declined(AnswerText.error)
    }
  }

  public func wake() { resumeWaiter() }

  public func checkApprovals() async {
    guard let d = deps else { return }
    await checkReviewApprovals(d)
  }

  public func awaitingCount() -> Int { store.jobs().filter { $0.status == .awaitingApproval && !($0.approvalMsgTs ?? "").isEmpty }.count }

  /// Shutdown: stop the review's own children (gh, git, the Docs writer, the site publisher). The stage runs are A's
  /// engine's children: they run in ChildRegistry.shared, which the loop's shutdown stops.
  public func killChildren() { ctx.children.terminateAll() }

  /// Stops the background loop (tests, shutdown).
  public func stop() {
    loop?.cancel()
    loop = nil
    resumeWaiter()
  }

  /// Awaits every site refresh started so far (tests: TS awaits a short timeout instead).
  public func settle() async {
    while !pending.isEmpty {
      let p = pending
      pending.removeAll()
      for t in p { _ = await t.value }
    }
  }

  // MARK: startReviewWorker

  /// Boot recovery + the background loop: a job still `running` ran when the process died (run it again), one still
  /// `posting` may or may not be on GitHub (never posted twice: failed, check by hand).
  public func startWorker(_ d: WorkerDeps) {
    do {
      let at = now()
      try store.mutate { jobs in
        for i in jobs.indices {
          guard case var .object(o) = jobs[i] else { continue }
          let status = o["status"]?.stringValue
          let shadowJob = ReviewStore.isShadowJob(jobs[i])
          if d.shadow {
            // Shadow touches only its own jobs (wave 2): the live bot's are left exactly as they are.
            if shadowJob && status == "running" { o["status"] = "queued" }
          } else if shadowJob && (status == "queued" || status == "running" || status == "posting") {
            // Queued in shadow: never run or posted live (ask again after the switch).
            o["status"] = "not_posted"
            o["note"] = "shadow 모드 중 요청이라 올리지 않음 — 다시 요청해 주세요"
            o["finishedAt"] = .number(at)
          } else {
            if status == "running" { o["status"] = "queued" }
            if status == "posting" {
              o["status"] = "failed"
              o["note"] = "게시 중 재시작됨 — GitHub에서 확인 필요"
            }
          }
          jobs[i] = .object(o)
        }
      }
    } catch {
      log("review", "정리 실패:", jsMessage(error))
    }
    guard loop == nil else { return }
    loop = Task { @BotActor [weak self] in
      guard let self else { return }
      do { try await self.runner.cleanupStaleReviews() } catch { self.log("review", "정리 실패:", jsMessage(error)) }
      while !Task.isCancelled {
        guard let next = self.store.nextQueued(shadow: d.shadow) else {
          await self.waitForWake(self.idleWait)
          continue
        }
        do { try await self.processJob(d, next.id) } catch { self.log("review", "worker 오류:", jsMessage(error)) }
      }
    }
  }

  private func waitForWake(_ timeout: Duration) async {
    waitGen += 1
    let gen = waitGen
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      waiter = cont
      Task { @BotActor [weak self] in
        try? await Task.sleep(for: timeout)
        guard let self, self.waitGen == gen else { return }
        self.resumeWaiter()
      }
    }
  }

  private func resumeWaiter() {
    let w = waiter
    waiter = nil
    w?.resume()
  }

  // MARK: helpers

  /// A review milestone for the activity log (the menu bar app shows it).
  func act(_ job: ReviewJob, _ status: String, text: String? = nil, note: String? = nil, url: String? = nil) {
    ctx.activity.record(ActivityEvent(
      kind: .review, channel: job.channel, threadTs: job.threadTs.isEmpty ? nil : job.threadTs, status: status, text: text, note: note,
      repo: job.repo, number: job.number, url: url))
  }

  /// Where the write-up can be opened: the site section only while the page is up to date and shared (a link people
  /// can't open is worse than none), else the legacy doc.
  func writeupUrl(_ d: WorkerDeps, _ job: ReviewJob) -> String? {
    if d.cfg.review.site != nil {
      if let f = d.impl?.shareableLink { return f(d.cfg, job.repo, job.number) }
      return site.shareableLink(d.cfg, repo: job.repo, number: job.number)
    }
    return job.docAdded == true ? d.cfg.review.doc?.url : nil
  }

  /// Republishes the shared site; a failed publish never blocks the review flow. True when it went up.
  @discardableResult
  func refreshSite(_ d: WorkerDeps) -> Task<Bool, Never> {
    ReviewKnowledge.write(ctx)  // the answering model reads past results from knowledge/reviews.md
    if d.shadow || d.cfg.review.site == nil { return Task { false } }
    let custom = d.impl?.publishSite
    let t = Task { @BotActor [site] () -> Bool in
      do {
        let url: String?
        if let custom { url = try await custom(d.cfg) } else { url = try await site.publish(d.cfg) }
        if url == nil { self.log("site", "리뷰 사이트 갱신 실패 (다음 리뷰 때 다시 게시)") }
        return url != nil
      } catch {
        self.log("site", "리뷰 사이트 갱신 실패:", jsSlice(jsMessage(error), 0, 200))
        return false
      }
    }
    pending.append(t)
    return t
  }

  /// Posts in the request thread: egress-checked, token shapes redacted, recorded as ours before and after the send.
  @discardableResult
  func say(_ d: WorkerDeps, _ job: ReviewJob, _ text: String) async throws -> String? {
    let body = ctx.egressProblem(text) != nil ? ReviewText.leakBlocked(job.number) : text
    let out = Egress.redact(body, secrets: ctx.knownSecrets())
    ctx.posted.remember(channel: job.channel, ts: nil, text: out)  // before the send: it can land and still fail to return its ts
    let ts = try await d.post(job.channel, job.threadTs, out)
    if let ts, !ts.isEmpty { ctx.posted.remember(channel: job.channel, ts: ts, text: out) }
    return ts
  }

  /// A review of the same commit that is already on GitHub, or already waiting for the ✅.
  func sameCommitJob(_ id: String, _ repo: String, _ number: Int, _ headSha: String, _ statuses: [ReviewStatus]) -> ReviewJob? {
    store.jobs().first { j in
      !jsStrictEquals(j.id, id) && jsStrictEquals(jsToLowerCase(j.repo), jsToLowerCase(repo)) && j.number == number && statuses.contains(j.status)
        && j.result.map { jsStrictEquals($0.pr.headSha, headSha) } == true
    }
  }

  func approvalTail(_ d: WorkerDeps, _ event: ReviewEvent) -> String {
    let c = ctx.pack.approvalControls
    return ReviewText.control(event, approveEmoji: c.approveEmoji, rejectEmoji: c.rejectEmoji, ttlHours: d.cfg.review.approvalTtlHours)
  }

  @discardableResult
  private func update(_ id: String, _ fn: (inout ReviewJob) -> Void) throws -> ReviewJob? { try store.update(id, fn) }

  private func now() -> Double { Double(ctx.nowMs()) }

  /// TS `updateJob(…)!` on a job that is gone: the property read after it throws.
  private func gone(_ what: String) -> BotError { BotError("Cannot read properties of undefined (reading '\(what)')", name: "TypeError") }

  // MARK: publishGithub

  func publishGithub(_ d: WorkerDeps, _ id: String) async throws {
    if d.shadow {
      // A terminal status (wave 2): a shadow auto-review left "running" would be queued again, and posted, after the
      // switch to live.
      try update(id) {
        $0.status = .notPosted
        $0.note = "shadow 모드라 GitHub에 올리지 않음"
        $0.finishedAt = now()
      }
      log("review", "shadow 모드라 GitHub에 올리지 않음 (\(id))")
      return
    }
    guard let job = try update(id, { $0.status = .posting }) else { throw gone("result") }
    if let r = job.result, let done = sameCommitJob(id, job.repo, job.number, r.pr.headSha, [.posted]) {
      try update(id) {
        $0.status = .notPosted
        $0.note = "이미 올림: \(done.githubUrl ?? "undefined")"
        $0.finishedAt = now()
      }
      try await say(d, job, ReviewText.sameCommitPosted(job.number, done.githubUrl))
      return
    }
    do {
      let res: GitHubPostResult
      if let f = d.impl?.postGithubReview { res = try await f(job, writeupUrl(d, job)) } else { res = try await github.post(job, docUrl: writeupUrl(d, job)) }
      if let skipped = res.skipped, res.quiet == true {
        // Already approved at this commit (the owner did it himself): record it, say nothing, post nothing.
        try update(id) {
          $0.status = .posted
          $0.githubUrl = res.url
          $0.note = skipped
          $0.finishedAt = now()
        }
        log("review", "#\(id) \(skipped) \(res.url ?? "")")
        refreshSite(d)
        return
      }
      if let skipped = res.skipped, !skipped.isEmpty {
        try update(id) {
          $0.status = .notPosted
          $0.note = skipped
          $0.finishedAt = now()
        }
        act(job, "not_posted", note: skipped)
        try await say(d, job, ReviewText.skipped(skipped))
        refreshSite(d)
        return
      }
      try update(id) {
        $0.status = .posted
        $0.githubUrl = res.url
        $0.finishedAt = now()
      }
      let approve = res.event == "APPROVE"
      try await say(d, job, approve ? ReviewText.approved(res.url) : ReviewText.commented(job.result?.findings.count ?? 0, res.url, movedToBody: res.movedToBody))
      log("review", "#\(id) GitHub 게시: \(res.event ?? "undefined") \(res.url ?? "undefined")")
      act(job, "github", text: approve ? "승인(Approve)" : "라인 코멘트", url: res.url)
      refreshSite(d)  // the page shows each review's GitHub status
    } catch {
      let msg = jsMessage(error)
      try update(id) {
        $0.status = .failed
        $0.note = msg
        $0.finishedAt = now()
      }
      log("review", "#\(id) GitHub 게시 실패:", jsSlice(msg, 0, 300))
      try await say(d, job, ReviewText.postFailed)
    }
  }

  // MARK: processJob

  public func processJob(_ d: WorkerDeps, _ id: String) async throws {
    let startedAt = now()
    guard let job = try update(id, {
      $0.status = .running
      $0.startedAt = startedAt
      $0.attempts += 1
    }) else { throw gone("attempts") }
    if job.attempts > 2 {
      try update(id) {
        $0.status = .failed
        $0.note = "재시작 중 두 번 끊김"
        $0.finishedAt = now()
      }
      _ = try? await say(d, job, ReviewText.interruptedTwice(job.number))
      return
    }
    let result: ReviewResult
    do {
      if let f = d.impl?.runReview { result = try await f(job, d.cfg) } else { result = try await runner.run(job, cfg: d.cfg) }
    } catch {
      let msg = jsMessage(error)
      try update(id) {
        $0.status = .failed
        $0.note = msg
        $0.finishedAt = now()
      }
      log("review", "#\(id) 실패:", jsSlice(msg, 0, 300))
      act(job, "failed", note: jsSlice(msg, 0, 300))
      let shown = error is ReviewUserError ? msg : ReviewText.internalError
      _ = try? await say(d, job, ReviewText.failed(job.number, shown))
      return
    }
    try update(id) { $0.result = result }
    // The local step-by-step review page (shown in the app only; the repos may be private, nothing is published).
    if d.impl == nil, let pages {
      do {
        log("review", "#\(id) 리뷰 투어: \(try await pages.writeTour(job: job, result: result))")
      } catch {
        log("review", "#\(id) 리뷰 투어 실패:", jsSlice(jsMessage(error), 0, 200))
      }
    }
    let resolvedCount = result.resolved?.count ?? 0
    act(job, "reviewed", text: "이슈 \(result.findings.count)개 · 걸러냄 \(result.dropped.count)개\(resolvedCount > 0 ? " · 고쳐짐 \(resolvedCount)개" : "")", note: jsSlice(result.summaryKo, 0, 300))

    // 0) same commit already on GitHub, or already waiting for the ✅: point there, never post twice ("다시 돌려" runs
    //    the analysis anyway; it still never posts the same commit to GitHub twice)
    let prior = job.force == true ? nil : sameCommitJob(id, job.repo, job.number, result.pr.headSha, [.posted, .awaitingApproval, .posting])
    if let prior {
      try update(id) {
        $0.status = .notPosted
        $0.note = "같은 커밋 리뷰 있음 (#\(prior.id))"
        $0.docAdded = prior.docAdded
        $0.finishedAt = now()
      }
      let link = writeupUrl(d, prior)
      try await say(d, job, ReviewText.sameCommitReviewed(
        job.number, jsSlice(result.pr.headSha, 0, 7), posted: prior.status == .posted, url: prior.githubUrl, page: link))
      return
    }

    // 1) status first (the page shows it), then the write-up: the shared site is republished BEFORE the summary, so the
    //    link in the summary opens the new section — and is only included when people can open it
    let plan = ReviewAnalysis.githubReviewPlan(result)
    let onGithub = sameCommitJob(id, job.repo, job.number, result.pr.headSha, [.posted])
    // Posted without waiting for the ✅: a clean, fully checked review when autoApprove is on (any requester), or
    // anything for the owner's own requests when ownerAutoPost is on. Line comments otherwise wait.
    let auto = plan.skipReason == nil && onGithub == nil
      && ((d.cfg.review.autoApprove && plan.event == .APPROVE) || (d.cfg.review.ownerAutoPost && jsStrictEquals(job.requester, d.ownerId)))
    if let skip = plan.skipReason {
      try update(id) {
        $0.status = .notPosted
        $0.note = skip
        $0.finishedAt = now()
      }
    } else if let onGithub {
      try update(id) {
        $0.status = .notPosted
        $0.note = "같은 커밋은 이미 GitHub에 있음 (#\(onGithub.id))"
        $0.finishedAt = now()
      }
    } else if !auto {
      try update(id) { $0.status = .awaitingApproval }
    }
    var docUrl: String?
    let doc = d.cfg.review.doc
    let reused = store.jobs().contains { !jsStrictEquals($0.id, id) && $0.docAdded == true && $0.result?.reviewedAt == result.reviewedAt }
    if d.cfg.review.site != nil {
      let up = await refreshSite(d).value
      if up { try update(id) { $0.docAdded = true } }
      docUrl = up ? writeupUrl(d, job) : nil
    } else if let doc, reused {
      docUrl = doc.url  // same commit reviewed earlier: its write-up is already in the doc
      try update(id) { $0.docAdded = true }
    } else if let doc {
      let md = ReviewWriteups.renderDocSection(repo: job.repo, number: job.number, result)
      if d.shadow {
        // Wave 2 (TS bug fixed): the legacy write-up is a real `claude -p` editing the shared doc; shadow never runs it.
        log("review", "shadow 모드라 문서에 추가하지 않음 (\(id))")
      } else if let leak = ctx.egressProblem(md) {
        log("review", "#\(id) 문서 내용 차단 (\(leak))")
      } else {
        let added: Bool
        do {
          if let f = d.impl?.addToReviewDoc { added = try await f(doc, md) } else { added = try await docs.addToReviewDoc(doc, markdown: md, cfg: d.cfg) }
        } catch {
          log("review", "#\(id) 문서 추가 실패:", jsSlice(jsMessage(error), 0, 200))
          added = false
        }
        if added {
          try update(id) { $0.docAdded = true }
          docUrl = doc.url
        }
      }
    }

    // 2) the Slack summary, then GitHub per the plan (after the owner's ✅ unless ownerAutoPost for his own request)
    var current = job
    current.result = result
    current.docAdded = docUrl != nil
    if let skip = plan.skipReason {
      try await say(d, current, ReviewWriteups.slackSummary(number: job.number, result, docUrl: docUrl, tail: ReviewText.notPosting(ReviewWriteups.blockersLead.replace(skip, with: ""))))
      return
    }
    if let onGithub {
      try await say(d, current, ReviewWriteups.slackSummary(number: job.number, result, docUrl: docUrl, tail: ReviewText.alreadyOnGithub(onGithub.githubUrl)))
      return
    }
    if auto {
      try await say(d, current, ReviewWriteups.slackSummary(number: job.number, result, docUrl: docUrl, tail: ""))
      try await publishGithub(d, id)
      return
    }
    var ts: String?
    do {
      ts = try await say(d, current, ReviewWriteups.slackSummary(number: job.number, result, docUrl: docUrl, tail: approvalTail(d, plan.event ?? .COMMENT)))
    } catch {
      log("review", "#\(id) 요약 게시 실패:", jsSlice(jsMessage(error), 0, 200))
    }
    if let ts, !ts.isEmpty {
      let at = now()
      try update(id) {
        $0.approvalMsgTs = ts
        $0.approvalAt = at
      }
    } else {
      try update(id) {
        $0.status = .notPosted
        $0.note = d.shadow ? "shadow 모드라 승인 요청을 보내지 않음" : "Slack 요약을 올리지 못함"
        $0.finishedAt = now()
      }
    }
    ReviewKnowledge.write(ctx)
  }

  // MARK: checkReviewApprovals

  /// The owner's ✅ / ❌ on a review summary decides the GitHub post; only his reactions count. With autoApprove on, a
  /// waiting approval (clean review) is posted without a reaction — publishGithub still re-checks the head commit.
  public func checkReviewApprovals(_ d: WorkerDeps) async {
    if d.shadow { return await noteShadowApprovals(d) }
    let ttl = d.cfg.review.approvalTtlHours * 3_600_000
    for job in store.jobs() where job.status == .awaitingApproval && !(job.approvalMsgTs ?? "").isEmpty {
      do {
        // autoApprove also covers approvals that were already waiting when it was switched on.
        let plan = job.result.map { ReviewAnalysis.githubReviewPlan($0) }
        if d.cfg.review.autoApprove, plan?.event == .APPROVE {
          if try getAwaiting(job.id) { try await publishGithub(d, job.id) }
          continue
        }
        if now() - (job.approvalAt ?? job.createdAt) > ttl {
          try update(job.id) {
            $0.status = .expired
            $0.finishedAt = now()
          }
          try await say(d, job, ReviewText.expired(job.number))
          continue
        }
        let reactions = try await d.getReactions(job.channel, job.approvalMsgTs ?? "")
        let by = { (emoji: String) in
          reactions.contains { r in jsStrictEquals(jsSplit(r.name, "::")[0], emoji) && r.users.contains { jsStrictEquals($0, d.ownerId) } }
        }
        let c = ctx.pack.approvalControls
        if by(c.rejectEmoji) {
          try update(job.id) {
            $0.status = .rejected
            $0.finishedAt = now()
          }
          try await say(d, job, ReviewText.rejected(job.number))
          act(job, "rejected")
          refreshSite(d)  // a rejected review comes off the shared page
        } else if by(c.approveEmoji) {
          // Claim first so a second tick can't post the same review twice.
          if try getAwaiting(job.id) { try await publishGithub(d, job.id) }
        }
      } catch {
        log("review", "#\(job.id) 승인 확인 실패:", jsSlice(jsMessage(error), 0, 200))
      }
    }
  }

  /// Shadow (wave 2): a ✅ / ❌ on a waiting review is never acted on — no claim, no status change, no GitHub — so the
  /// live bot (or the live run after the switch) still sees it. The would-be decision is logged once per job.
  func noteShadowApprovals(_ d: WorkerDeps) async {
    let c = ctx.pack.approvalControls
    for job in store.jobs() where job.status == .awaitingApproval && !(job.approvalMsgTs ?? "").isEmpty && !shadowNoted.contains(job.id) {
      guard let reactions = try? await d.getReactions(job.channel, job.approvalMsgTs ?? "") else { continue }
      let by = { (emoji: String) in
        reactions.contains { r in jsStrictEquals(jsSplit(r.name, "::")[0], emoji) && r.users.contains { jsStrictEquals($0, d.ownerId) } }
      }
      guard let what = by(c.rejectEmoji) ? "거절(❌)" : by(c.approveEmoji) ? "승인(✅) — GitHub 게시" : nil else { continue }
      shadowNoted.insert(job.id)
      log("review", "#\(job.id) shadow 모드라 \(what) 처리 안 함 (기록 그대로)")
      act(job, "shadow", note: what)
    }
  }

  private func getAwaiting(_ id: String) throws -> Bool {
    var ok = false
    try store.mutate { jobs in
      guard let i = jobs.firstIndex(where: { jsStrictEquals(RecordReader($0).string("id"), id) }),
        case var .object(o) = jobs[i], o["status"]?.stringValue == "awaiting_approval"
      else { return }
      o["status"] = "posting"
      jobs[i] = .object(o)
      ok = true
    }
    return ok
  }
}
