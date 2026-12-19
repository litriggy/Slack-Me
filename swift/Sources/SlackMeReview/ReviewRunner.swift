import SlackMeKit

// review.ts runReview and everything it does to the disk: the PR view, the job dirs, the sparse PR-head checkout,
// the three stage requests (A's ReviewEngine runs them, SEAMS L3) and their output parsing, verification, cleanup.

/// review.ts JobDirs: the bot-owned wrapper (in/ + pr/), the clone and the review branch.
public struct JobDirs: Sendable, Equatable {
  public var root: String
  public var inDir: String
  public var wt: String
  public var clone: String
  public var branch: String
}

@BotActor
public final class ReviewRunner {
  public let ctx: ReviewContext
  let engine: (any ReviewEngine)?
  let github: GitHubPoster
  let exec: ReviewExec

  public init(ctx: ReviewContext, engine: (any ReviewEngine)?, github: GitHubPoster) {
    self.ctx = ctx
    self.engine = engine
    self.github = github
    exec = ReviewExec(ctx: ctx)
  }

  private var store: ReviewStore { ctx.store }
  nonisolated private func log(_ scope: String, _ parts: String...) { Log.write(scope, parts) }
  private static let notWired = BotError("review engine not wired (A's ReviewEngine: BotAssembly passes it)")

  public static func dirs(_ paths: Paths, job: ReviewJob) -> JobDirs {
    let root = JSPath.join(paths.reviewDir, "jobs", job.id)
    return JobDirs(
      root: root, inDir: JSPath.join(root, "in"), wt: JSPath.join(root, "pr"), clone: paths.reviewClone(repo: job.repo),
      branch: "review/pr-\(job.number)-\(job.id)")
  }

  private static let safeRefChars = JSRegex(#"^[A-Za-z0-9._/-]+$"#)
  static func safeRef(_ s: String) -> Bool { safeRefChars.test(s) && !jsIncludes(s, "..") && !jsStartsWith(s, "-") }

  // MARK: GitHub reads

  func prView(_ job: ReviewJob) async throws -> JSONValue {
    try JSONParser.parse(try await exec.must(
      "gh",
      ["pr", "view", String(job.number), "--repo", job.repo, "--json", "number,title,body,author,baseRefName,baseRefOid,headRefOid,url,state,isDraft,additions,deletions,files"],
      timeoutMs: 120_000))
  }

  /// Review comments already on the PR (inline, review bodies, conversation), for de-duplication.
  func existingComments(_ job: ReviewJob) async throws -> JSONValue {
    func grab(_ api: String, _ jq: String) async throws -> JSONValue {
      let r = try await exec.exec("gh", ["api", "--paginate", api, "--jq", jq], timeoutMs: 120_000)
      if r.code != 0 { return [] }
      let items = jsSplit(r.stdout, "\n").filter { !$0.isEmpty }.compactMap { try? JSONParser.parse($0) }.filter { jsTruthy($0) }
      return .array(Array(items.suffix(300)))
    }
    let cut = #".body = (.body // "" | .[0:1500])"#
    let inline = try await grab("repos/\(job.repo)/pulls/\(job.number)/comments", ".[] | {by: .user.login, path, line, body} | \(cut)")
    let reviews = try await grab("repos/\(job.repo)/pulls/\(job.number)/reviews", #".[] | select(.body != "") | {by: .user.login, state, body} | "# + cut)
    let conversation = try await grab("repos/\(job.repo)/issues/\(job.number)/comments", ".[] | {by: .user.login, body} | \(cut)")
    return ["inline": inline, "reviews": reviews, "conversation": conversation]
  }

  /// The latest earlier rounds of this PR (other commits), newest first: kept issues, dropped ones and why.
  func previousRounds(_ job: ReviewJob, headSha: String) -> JSONValue {
    var seen = Set<JSKey>()
    let rounds = store.jobs()
      .filter { !jsStrictEquals($0.id, job.id) && jsStrictEquals(jsToLowerCase($0.repo), jsToLowerCase(job.repo)) && $0.number == job.number && $0.result != nil }
      .jsSorted { $1.result!.reviewedAt - $0.result!.reviewedAt }
      .filter { seen.insert(JSKey($0.result!.pr.headSha)).inserted }
      .prefix(3)
    return .array(rounds.map { j in
      let r = j.result!
      var o = JSObject()
      o["commit"] = .string(r.pr.headSha)
      o["same_commit_as_now"] = .bool(jsStrictEquals(r.pr.headSha, headSha))
      o["posted_to_github"] = .bool(j.status == .posted)
      o["issues"] = .array(r.findings.map { f in
        var i = JSObject()
        i["path"] = .string(f.path)
        if let l = f.line { i["line"] = .number(Double(l)) }
        i["title"] = .string(f.titleKo)
        i["why"] = .string(f.whyKo)
        i["comment"] = .string(f.bodyEn)
        return .object(i)
      })
      o["dropped"] = .array(r.dropped.map { ["title": .string($0.titleKo), "reason": .string($0.reasonKo)] })
      return .object(o)
    })
  }

  // MARK: preparing a job

  /// The PR as the models see it in in/pr.json: {repo, number, baseSha?, title, url, author, headSha, base, additions,
  /// deletions, isDraft, files, description} at indent 1 (TS key order; Kit's PrInfo.json orders baseSha later).
  static func prJson(_ job: ReviewJob, view: JSONValue, pr: PrInfo) -> String {
    var o = JSObject()
    o["repo"] = .string(job.repo)
    o["number"] = .number(Double(job.number))
    if let b = pr.baseSha { o["baseSha"] = .string(b) }
    o["title"] = .string(pr.title)
    o["url"] = .string(pr.url)
    o["author"] = .string(pr.author)
    o["headSha"] = .string(pr.headSha)
    o["base"] = .string(pr.base)
    let num = { (k: String) -> JSONValue in
      let n = jsToNumber(view[k])
      return n.isFinite ? .number(n) : .null  // JSON.stringify(NaN) → null
    }
    o["additions"] = num("additions")
    o["deletions"] = num("deletions")
    o["isDraft"] = .bool(pr.isDraft)
    o["files"] = .array((view["files"]?.arrayValue ?? []).map { $0["path"] ?? .null })
    let body = view["body"].present.map(jsToString) ?? ""
    o["description"] = .string(jsSlice(body, 0, 20_000))
    return JSONWriter.stringify(.object(o), indent: 1)
  }

  /// review.ts prepare: job dirs, the clone, the PR fetch, the diff, the input files, the sparse PR-head worktree.
  func prepare(_ job: ReviewJob, cfg: Config, view: JSONValue) async throws -> (dirs: JobDirs, pr: PrInfo, diff: String, truncated: Bool) {
    let d = ReviewRunner.dirs(ctx.paths, job: job)
    let base = jsToString(view["baseRefName"])
    if !ReviewRunner.safeRef(base) { throw ReviewUserError("base 브랜치 이름이 이상해요: \(base)") }
    FS.rm(d.root, recursive: true)
    try FS.mkdirp(d.inDir)

    // Full clones (tens of MB): a blobless one makes `git blame` / `log -p` fetch blob by blob and stall stage B.
    if FS.exists(JSPath.join(d.clone, ".git")) {
      let partial = try await exec.exec("git", ["-C", d.clone, "config", "--get", "remote.origin.partialclonefilter"])
      if partial.code == 0 && !jsTrim(partial.stdout).isEmpty { FS.rm(d.clone, recursive: true) }  // reviews run one at a time
    }
    if !FS.exists(JSPath.join(d.clone, ".git")) {
      try FS.mkdirp(JSPath.dirname(d.clone))
      _ = try await exec.must("gh", ["repo", "clone", job.repo, d.clone, "--", "--no-checkout", "--quiet"], timeoutMs: 900_000)
    }
    // PR symlinks check out as small text files, so nothing in the checkout can point outside it.
    _ = try await exec.must("git", ["-C", d.clone, "config", "core.symlinks", "false"])
    let prRef = "refs/review/pr-\(job.number)"
    _ = try await exec.must(
      "git", ["-C", d.clone, "fetch", "--quiet", "--force", "origin", "+pull/\(job.number)/head:\(prRef)", "+refs/heads/\(base):refs/remotes/origin/\(base)"],
      timeoutMs: 900_000)
    let headSha = jsTrim(try await exec.must("git", ["-C", d.clone, "rev-parse", prRef]))

    // The diff exactly as GitHub shows it; locally computed if GitHub refuses (very large PRs).
    let diff: String
    let gd = try await exec.exec("gh", ["pr", "diff", String(job.number), "--repo", job.repo], timeoutMs: 300_000, maxBytes: 256 << 20)
    if gd.code == 0 && view["headRefOid"] == .string(headSha) {
      diff = gd.stdout
    } else {
      diff = try await exec.must(
        "git", ["-C", d.clone, "diff", "--no-color", "--no-ext-diff", "origin/\(base)...\(prRef)"], timeoutMs: 600_000, maxBytes: 256 << 20)
    }
    let maxBytes = cfg.review.maxDiffKb * 1024
    // The models get deleted files as one line each (name + line count): a PR that removes a folder is about what goes
    // away, and its full text would only crowd out the real changes. Anchors use the full diff.
    let forModels = ReviewAnalysis.compactDeletions(diff)
    let bytes = Array(forModels.utf8)
    let truncated = bytes.count > maxBytes
    let author = view["author"]?["login"].present.map(jsToString) ?? "?"
    let num = { (k: String) -> Int in
      let n = jsToNumber(view[k])
      return n.isFinite ? Int(n) : 0
    }
    let pr = PrInfo(
      title: jsToString(view["title"]), url: jsToString(view["url"]), author: author, headSha: headSha,
      baseSha: jsTruthy(view["baseRefOid"]) ? jsToString(view["baseRefOid"]) : nil, base: base, additions: num("additions"),
      deletions: num("deletions"), isDraft: jsTruthy(view["isDraft"]),
      files: (view["files"]?.arrayValue ?? []).compactMap { $0["path"]?.stringValue })
    try FS.writeFile(JSPath.join(d.inDir, "pr.json"), ReviewRunner.prJson(job, view: view, pr: pr))
    try FS.writeFile(
      JSPath.join(d.inDir, "pr.diff"),
      truncated ? "\(String(decoding: bytes.prefix(maxBytes), as: UTF8.self))\n\n[... diff truncated here — the rest is in the checkout ...]\n" : forModels)
    try FS.writeFile(JSPath.join(d.inDir, "existing-comments.json"), jsSlice(JSONWriter.stringify(try await existingComments(job), indent: 1), 0, 120_000))
    // Earlier rounds of this PR (what was raised, what was dropped and why) and what the requester asked for.
    try FS.writeFile(JSPath.join(d.inDir, "previous-reviews.json"), jsSlice(JSONWriter.stringify(previousRounds(job, headSha: headSha), indent: 1), 0, 80_000))
    try FS.writeFile(JSPath.join(d.inDir, "request.txt"), jsSlice(job.request ?? "", 0, 2000))

    // PR-head checkout without agent config files, on a local branch tracking the base.
    _ = try await exec.must("git", ["-C", d.clone, "worktree", "add", "--quiet", "--no-checkout", "-B", d.branch, d.wt, prRef])
    _ = try await exec.must("git", ["-C", d.wt, "sparse-checkout", "set", "--no-cone"] + ReviewPipeline.sparsePatterns)
    _ = try await exec.must("git", ["-C", d.wt, "checkout", "--quiet"], timeoutMs: 900_000)
    _ = try await exec.must("git", ["-C", d.wt, "branch", "--quiet", "--set-upstream-to=origin/\(base)"])
    // /code-review diffs against origin/HEAD: point it at this PR's base (reviews run one at a time).
    _ = try await exec.must("git", ["-C", d.clone, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/\(base)"])
    for f in [".claude", "CLAUDE.md", "CLAUDE.local.md", ".mcp.json"] where FS.exists(JSPath.join(d.wt, f)) {
      throw BotError("sparse checkout 실패: \(f) 가 체크아웃됨")
    }
    return (d, pr, diff, truncated)
  }

  func cleanup(_ d: JobDirs) async {
    _ = try? await exec.exec("git", ["-C", d.clone, "worktree", "remove", "--force", d.wt])
    _ = try? await exec.exec("git", ["-C", d.clone, "branch", "-D", d.branch])
    FS.rm(d.root, recursive: true)
  }

  /// Boot: no job of this process is running yet, so the job dirs of known jobs are stale. Dirs of unknown ids (a CLI
  /// dry run going on next to the service) are left alone; checked-out branches too.
  public func cleanupStaleReviews() async throws {
    let jobsDir = JSPath.join(ctx.paths.reviewDir, "jobs")
    let known = Set(store.jobs().map { JSKey($0.id) })
    for d in FS.exists(jobsDir) ? try FS.readdir(jobsDir) : [] where known.contains(JSKey(d)) {
      FS.rm(JSPath.join(jobsDir, d), recursive: true)
    }
    let reposDir = JSPath.join(ctx.paths.reviewDir, "repos")
    for r in FS.exists(reposDir) ? try FS.readdir(reposDir) : [] {
      let clone = JSPath.join(reposDir, r)
      _ = try? await exec.exec("git", ["-C", clone, "worktree", "prune"])
      let refs = try? await exec.exec("git", ["-C", clone, "for-each-ref", "--format=%(refname:short)", "refs/heads/review/"])
      for b in jsSplit(refs?.stdout ?? "", "\n") where !b.isEmpty {
        _ = try? await exec.exec("git", ["-C", clone, "branch", "-D", b])
      }
    }
  }

  // MARK: the stages (runs: A's ReviewEngine)

  /// Stage A's request: agy in plan mode + sandbox, cwd = the input dir (the diff, not the checkout). No schema:
  /// AGY_SCHEMA goes with agyArgs, which are A's (A's ReviewEngine contract).
  public static func adversarialRequest(_ cfg: Config, _ d: JobDirs) -> ReviewStageRequest {
    ReviewStageRequest(
      stage: .adversarial, prompt: ReviewPrompts.agy(fullCheckout: cfg.review.agyFullCheckout, wt: d.wt), model: cfg.review.agyModel,
      timeout: .seconds(cfg.review.timeoutMin * 60), jobDir: d.root, extraDirs: cfg.review.agyFullCheckout ? [d.wt] : [], cwd: d.inDir)
  }

  /// Stage B's request: /code-review on the PR-head checkout; its Bash only through the review-bash guard.
  public static func codeReviewRequest(_ cfg: Config, _ d: JobDirs, ctx: ReviewContext) -> ReviewStageRequest {
    ReviewStageRequest(
      stage: .codeReview, prompt: ReviewPrompts.codeReview(level: cfg.review.codeReviewLevel, branch: d.branch), model: cfg.review.claudeModel,
      timeout: .seconds(cfg.review.timeoutMin * 60), jobDir: d.root,
      hooks: [HookCommand.guardHook(.reviewBash, matcher: "Bash", binary: ctx.guardBinary, dataRoot: ctx.paths.dataRoot)], cwd: d.wt)
  }

  /// Stage C's request: the choke point — reads scoped to the job dir, no Bash, no MCP, no network, no hooks.
  public static func verifyRequest(_ cfg: Config, _ d: JobDirs, prompt: String, system: String) -> ReviewStageRequest {
    ReviewStageRequest(
      stage: .verify, prompt: prompt, system: system, model: cfg.review.claudeModel, timeout: .seconds(cfg.review.timeoutMin * 60),
      jobDir: d.root, cwd: d.root)
  }

  /// review.ts lastJson: the last non-empty line of stdout as JSON; nil when none, or when it is falsy (TS `!j`).
  static func lastJson(_ stdout: String) -> JSONValue? {
    guard let v = ClaudeResultLine.last(in: stdout)?.value, jsTruthy(v) else { return nil }
    return v
  }

  /// Stage A's output → its findings. Zero findings must mean "read it, nothing found", not "couldn't read the diff".
  static func parseAgy(_ out: ModelOutput, prFiles: [String]) throws -> [JSONValue] {
    let parsed: JSONValue
    if let raw = out.raw {
      let j = lastJson(raw.stdoutText)
      if j?["status"] != .string("SUCCESS") {
        let status = j?["status"].present.map(jsToString) ?? String(raw.codeOrMinusOne)
        let response = j?["response"].present.map(jsToString) ?? raw.stderrText
        throw BotError("agy \(status): \(jsSlice(response, 0, 200))")
      }
      // With --json-schema agy returns the parsed object as structured_output (and the same JSON in response).
      if let s = j?["structured_output"], !s.isNull {
        parsed = s
      } else {
        parsed = try ReviewAnalysis.extractJson(j?["response"].present.map(jsToString) ?? "")
      }
    } else if let s = out.structured, !s.isNull {
      parsed = s
    } else {
      parsed = try ReviewAnalysis.extractJson(out.text)
    }
    guard let findings = parsed["findings"]?.arrayValue else { throw BotError("agy: findings 배열이 없음") }
    let files = Set(prFiles.map(JSKey.init))
    let read = (parsed["reviewed_files"]?.arrayValue ?? []).map { ReviewAnalysis.normalizePath(jsToString($0)) }
    if !read.contains(where: { files.contains(JSKey($0)) }) {
      throw BotError("agy: PR 파일을 읽었다는 근거가 없음 (reviewed_files=\(jsSlice(JSONWriter.stringify(.array(read.map { .string($0) })), 0, 120)))")
    }
    return findings
  }

  /// Keeps what agy actually returned, so a failure can be explained instead of just reported.
  func writeAgyFailure(_ out: ModelOutput, _ error: any Error) {
    var o = JSObject()
    o["at"] = .string(jsISOString(ctx.nowMs()))
    o["code"] = .number(Double(out.raw?.codeOrMinusOne ?? -1))
    o["error"] = .string(jsMessage(error))
    o["stdout"] = .string(jsSlice(out.raw?.stdoutText ?? out.text, -4000))
    o["stderr"] = .string(jsSlice(out.raw?.stderrText ?? "", -2000))
    try? FS.writeFile(ctx.paths.state("agy-last-failure.json"), JSONWriter.stringify(.object(o), indent: 1), mode: 0o600)
  }

  func stageAgy(_ cfg: Config, _ d: JobDirs, prFiles: [String]) async throws -> [JSONValue] {
    guard let engine else { throw ReviewRunner.notWired }
    let request = ReviewRunner.adversarialRequest(cfg, d)
    let once = { () async throws -> [JSONValue] in
      let out = try await engine.run(request)
      do {
        return try ReviewRunner.parseAgy(out, prFiles: prFiles)
      } catch {
        self.writeAgyFailure(out, error)
        throw error
      }
    }
    do {
      return try await once()
    } catch {
      log("review", "gemini 1차 실패, 한 번 더 시도:", jsSlice(jsMessage(error), 0, 160))
      return try await once()
    }
  }

  /// Stage B's output → its text (TS error texts on the raw output).
  static func parseCodeReview(_ out: ModelOutput) throws -> String {
    let text: String
    if let raw = out.raw {
      guard let j = lastJson(raw.stdoutText) else {
        throw BotError("code-review \(raw.codeOrMinusOne): \(jsSlice(raw.stderrText.isEmpty ? raw.stdoutText : raw.stderrText, 0, 300))")
      }
      let line = ClaudeResultLine(j)
      if line.isError { throw BotError("code-review: \(jsSlice(line.resultOrSubtype, 0, 200))") }
      text = jsTrim(line.result)
    } else {
      text = jsTrim(out.text)
    }
    if text.isEmpty { throw BotError("code-review: 결과가 비어 있음") }
    return text
  }

  func stageCodeReview(_ cfg: Config, _ d: JobDirs) async throws -> String {
    guard let engine else { throw ReviewRunner.notWired }
    return try ReviewRunner.parseCodeReview(try await engine.run(ReviewRunner.codeReviewRequest(cfg, d, ctx: ctx)))
  }

  /// Stage C's output → the checked verifier object.
  static func parseVerify(_ out: ModelOutput) throws -> VerifierOutput {
    if let raw = out.raw {
      guard let j = lastJson(raw.stdoutText) else {
        throw BotError("verify \(raw.codeOrMinusOne): \(jsSlice(raw.stderrText.isEmpty ? raw.stdoutText : raw.stderrText, 0, 300))")
      }
      let line = ClaudeResultLine(j)
      if line.isError { throw BotError("verify: \(jsSlice(line.resultOrSubtype, 0, 200))") }
      return try ReviewAnalysis.parseVerifierOutput(line.result)
    }
    return try ReviewAnalysis.parseVerifierOutput(out.text)
  }

  func stageVerify(_ cfg: Config, _ d: JobDirs, agy: [JSONValue]?, codeReview cr: String?, agySkipped: Bool) async throws -> VerifierOutput {
    guard let engine else { throw ReviewRunner.notWired }
    let prompt = ReviewPrompts.verify(agy: agy, codeReview: cr, agySkipped: agySkipped)
    return try ReviewRunner.parseVerify(try await engine.run(ReviewRunner.verifyRequest(cfg, d, prompt: prompt, system: try ctx.verifySystem())))
  }

  // MARK: runReview

  /// The whole analysis for one job. Reuses a finished review of the same head commit from the last day.
  public func run(_ job: ReviewJob, cfg: Config) async throws -> ReviewResult {
    // Without A's engine no stage can run: say so before touching GitHub or the clone (Swift only; TS always had one).
    guard engine != nil else { throw ReviewRunner.notWired }
    let t0 = ctx.nowMs()
    let view = try await prView(job)
    if view["state"] != .string("OPEN") { throw ReviewUserError("#\(job.number) 은 열려 있는 PR이 아니에요 (\(jsToString(view["state"]))).") }
    // Stage A needs agy; without it this install reviews with Claude alone (and may still approve).
    let agyOn = ReviewPipeline.binAvailable(cfg.review.agyBin, path: ctx.env["PATH"], home: ctx.home)
    // Reuse a review of the same commit only if it was complete; "다시 돌려" (force) always runs again.
    if job.force != true {
      let now = Double(ctx.nowMs())
      let cached = store.jobs()
        .filter { !jsStrictEquals($0.id, job.id) && jsStrictEquals(jsToLowerCase($0.repo), jsToLowerCase(job.repo)) && $0.number == job.number && $0.result != nil }
        .compactMap(\.result)
        .first { r in
          view["headRefOid"] == .string(r.pr.headSha) && now - r.reviewedAt < 24 * 3_600_000
            && (r.stats.agyOk || (r.stats.agySkipped == true && !agyOn)) && r.stats.codeReviewOk && !r.stats.truncated
        }
      if let cached {
        log("review", "#\(job.id) 같은 커밋(\(jsSlice(cached.pr.headSha, 0, 7)))을 이미 리뷰함 → 결과 재사용")
        return cached
      }
    }
    let login = (try? await github.login()) ?? ""
    let (dirs, pr, diff, truncated) = try await prepare(job, cfg: cfg, view: view)
    do {
      let result = try await analyse(job, cfg: cfg, dirs: dirs, pr: pr, diff: diff, truncated: truncated, agyOn: agyOn, login: login, t0: t0)
      await cleanup(dirs)
      return result
    } catch {
      await cleanup(dirs)
      throw error
    }
  }

  private func analyse(
    _ job: ReviewJob, cfg: Config, dirs: JobDirs, pr: PrInfo, diff: String, truncated: Bool, agyOn: Bool, login: String, t0: Int
  ) async throws -> ReviewResult {
    log("review", "#\(job.id) \(job.repo)#\(job.number)@\(jsSlice(pr.headSha, 0, 7)): 1차 리뷰 시작\(truncated ? " (diff 일부만)" : "")")
    if !agyOn { log("review", "#\(job.id) agy 없음 (\(cfg.review.agyBin)) → Claude 리뷰만") }
    async let a: [JSONValue]? = { () async -> [JSONValue]? in
      guard agyOn else { return nil }
      do {
        return try await self.stageAgy(cfg, dirs, prFiles: pr.files)
      } catch {
        self.log("review", "#\(job.id) gemini 실패:", jsSlice(jsMessage(error), 0, 200))
        return nil
      }
    }()
    async let b: String? = { () async -> String? in
      do {
        return try await self.stageCodeReview(cfg, dirs)
      } catch {
        self.log("review", "#\(job.id) /code-review 실패:", jsSlice(jsMessage(error), 0, 200))
        return nil
      }
    }()
    let (agy, cr) = await (a, b)
    if !agyOn && cr == nil { throw ReviewUserError("1차 리뷰가 실패했어요. 잠시 후 다시 요청해 주세요.") }
    if agy == nil && cr == nil { throw ReviewUserError("두 1차 리뷰가 모두 실패했어요. 잠시 후 다시 요청해 주세요.") }
    let agyWord = agy.map { "\($0.count)" } ?? (agyOn ? "실패" : "건너뜀")
    log("review", "#\(job.id) 후보: gemini \(agyWord) · code-review \(cr.map { "\(jsLength($0))자" } ?? "실패") → 재검증")
    let v = try await stageVerify(cfg, dirs, agy: agy, codeReview: cr, agySkipped: !agyOn)
    let stats = ReviewResult.Stats(
      agyOk: agy != nil, agySkipped: agyOn ? nil : true, agyCandidates: agy?.count ?? 0, codeReviewOk: cr != nil, truncated: truncated,
      minutes: (Double(ctx.nowMs() - t0) / 60_000 + 0.5).rounded(.down))
    let result = ReviewAnalysis.finalize(v, pr: pr, anchors: ReviewGuard.parseHunks(diff), stats: stats, login: login, nowMs: ctx.nowMs())
    log("review", "#\(job.id) 완료: 이슈 \(result.findings.count)개 · 걸러냄 \(result.dropped.count)개 · \(jsNumberToString(stats.minutes))분")
    return result
  }
}
