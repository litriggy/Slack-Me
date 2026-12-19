import Darwin
import SlackMeKit

// review.ts, the analysis of one job: the PR view, the job dirs (sparse PR-head checkout on a worktree of a full clone),
// the three stages (their RUNS go through A's ReviewEngine, SEAMS L3; prompts, job files and output parsing are here),
// the verification and the cleanup.
//
// The PR is untrusted input, and nothing from it runs or steers the tools:
//   - The checkout is sparse without .claude/, CLAUDE.md, CLAUDE.local.md and .mcp.json, so no project settings,
//     hooks, skills or instructions from the PR are ever loaded; PR symlinks check out as plain files.
//   - B and C run under the sandbox env with reads path-scoped to the job dir, no MCP and no network tools; B's Bash
//     goes through the review-bash guard hook; C has no Bash at all. A runs in plan mode + sandbox on the input dir.
//   - Approving is fail-closed (finalize's blockers).

public enum ReviewPipeline {
  /// Never checked out from a PR: files coding agents load as settings, hooks, skills or instructions.
  public static let sparsePatterns = ["/*", "!.claude/", "!CLAUDE.md", "!CLAUDE.local.md", "!.mcp.json"]

  /// binAvailable: is `bin` runnable here, found the way spawn() finds it (a path as is, a bare name through PATH;
  /// empty PATH entries are skipped)?
  public static func binAvailable(_ bin: String, path: String?, home: String) -> Bool {
    let b = expandHome(jsTrim(bin), home: home)
    if b.isEmpty { return false }
    if jsIncludes(b, "/") { return runnable(b) }
    return jsSplit(path ?? "", ":").contains { d in !d.isEmpty && runnable(JSPath.join(d, b)) }
  }

  // MARK: enqueue

  /// enqueueReview: the allowlist, one run per PR at a time, the queue size and a per-PR daily cap; then the job is
  /// queued (the store keeps the last 200 jobs). Throws only when the store cannot be written (TS throws too).
  public static func enqueue(_ cfg: Config, _ req: ReviewRequest, ctx: ReviewContext) throws -> EnqueueResult {
    if !cfg.review.enabled { return .declined("PR 리뷰 기능이 지금 꺼져 있어요.") }
    if !ReviewGuard.repoAllowed(req.repo, cfg.review.repos) {
      let tokens = Persona.configTokens(cfg, packTexts: ctx.pack.textMap)
      let scope = ctx.pack.text("reviewRepoLabel", tokens.first { $0.key == "reviewScope" }?.value ?? "")
      return .declined("`\(req.repo)` 는 제가 리뷰하는 저장소가 아니에요\(scope.isEmpty ? "" : " (\(scope) 저장소만 봐요)").")
    }
    let store = ctx.store
    let jobs = store.jobs()
    let samePr = { (j: ReviewJob) in jsStrictEquals(jsToLowerCase(j.repo), jsToLowerCase(req.repo)) && j.number == req.number }
    let active = jobs.filter { $0.status == .queued || $0.status == .running }
    if active.contains(where: samePr) {
      return .declined("#\(req.number) 는 이미 리뷰 중이에요. 끝나면 처음 요청한 스레드에 올릴게요.")
    }
    if active.count >= cfg.review.maxQueue { return .declined("지금 리뷰가 밀려 있어요. 조금 뒤에 다시 불러 주세요.") }
    // A cap per PR per day, so repeated requests can't burn the review budget.
    let now = ctx.nowMs()
    let today = jobs.filter { samePr($0) && Double(now) - $0.createdAt < 24 * 3_600_000 }
    if today.count >= cfg.review.maxRunsPerPrPerDay {
      return .declined("#\(req.number) 는 오늘 이미 \(today.count)번 리뷰했어요. 더 돌리려면 \(ctx.token("name"))에게 말해 주세요.")
    }
    let job = ReviewJob(
      id: ctx.newId(), repo: req.repo, number: req.number, requester: req.requester, channel: req.channel, threadTs: req.threadTs,
      createdAt: Double(now), status: .queued, attempts: 0, request: req.request, force: req.force)
    try store.mutate { all in
      all.append(job.json)
      all = Array(all.suffix(200))
    }
    ctx.log("review", "#\(job.id) 접수: \(req.repo)#\(req.number) (요청 \(req.requester))")
    return .ok(job)
  }

  /// fs.accessSync(f, X_OK) and fs.statSync(f).isFile() (stat follows symlinks).
  private static func runnable(_ f: String) -> Bool {
    var st = Darwin.stat()
    return access(f, X_OK) == 0 && fstatat(AT_FDCWD, f, &st, 0) == 0 && (st.st_mode & S_IFMT) == S_IFREG
  }
}
