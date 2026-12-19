import SlackMeKit

// review.ts postGithubReview / deletePendingReview / ghLogin: the GitHub review from the gh account (the owner).
// `gh` runs under the connector env (ReviewExec). The review body sent on stdin is byte-identical to TS (vectors).

/// What a GitHub post did (review.ts postGithubReview's result).
public struct GitHubPostResult: Sendable, Equatable {
  public var url: String?
  public var id: Double?
  /// "APPROVE" | "COMMENT" | "PENDING"
  public var event: String?
  public var skipped: String?
  public var movedToBody: Bool?
  /// Already approved at this commit: record it, say nothing.
  public var quiet: Bool?
  public init(url: String? = nil, id: Double? = nil, event: String? = nil, skipped: String? = nil, movedToBody: Bool? = nil, quiet: Bool? = nil) {
    self.url = url
    self.id = id
    self.event = event
    self.skipped = skipped
    self.movedToBody = movedToBody
    self.quiet = quiet
  }

  /// As TS returns it: {skipped}, {skipped, url, quiet} or {url, id, event, movedToBody} (undefined fields left out).
  public var json: JSONValue {
    var o = JSObject()
    if let skipped {
      o["skipped"] = .string(skipped)
      if let url { o["url"] = .string(url) }
      if let quiet { o["quiet"] = .bool(quiet) }
      return .object(o)
    }
    if let url { o["url"] = .string(url) }
    if let id { o["id"] = .number(id) }
    if let event { o["event"] = .string(event) }
    if let movedToBody { o["movedToBody"] = .bool(movedToBody) }
    return .object(o)
  }
}

@BotActor
public final class GitHubPoster {
  public let ctx: ReviewContext
  let exec: ReviewExec
  private var loginCache: String?
  private static let anchorRefused = JSRegex("line|position|diff|path", "i")

  /// `cachedLogin`: the process cache already filled (TS ghLogin's module cache; the review-dry CLI and tests).
  public init(ctx: ReviewContext, cachedLogin: String? = nil) {
    self.ctx = ctx
    exec = ReviewExec(ctx: ctx)
    loginCache = cachedLogin
  }

  nonisolated private func log(_ scope: String, _ parts: String...) { Log.write(scope, parts) }

  /// ghLogin: the gh account's login, cached for the process once it succeeds.
  public func login() async throws -> String {
    if let l = loginCache { return l }
    let l = jsTrim(try await exec.must("gh", ["api", "user", "--jq", ".login"], timeoutMs: 60_000))
    loginCache = l
    return l
  }

  /// The review JSON on gh's stdin: {commit_id, body, comments, event?} (no event: a PENDING review).
  public static func reviewInput(commitId: String, body: String, comments: [ReviewComment], event: ReviewEvent?) -> String {
    var o = JSObject()
    o["commit_id"] = .string(commitId)
    o["body"] = .string(body)
    o["comments"] = .array(comments.map(\.json))
    if let event { o["event"] = .string(event.rawValue) }
    return JSONWriter.stringify(.object(o))
  }

  /// postGithubReview: re-checks the PR first (still open, same head commit — an approval must never cover commits
  /// nobody reviewed — not turned into a draft). `pending` creates a PENDING review only the owner can see (anchor
  /// tests), returning its id for deletion.
  public func post(_ job: ReviewJob, docUrl: String? = nil, pending: Bool = false) async throws -> GitHubPostResult {
    guard let r = job.result else { return GitHubPostResult(skipped: "리뷰 결과가 없어요.") }
    let cur = try JSONParser.parse(try await exec.must(
      "gh", ["pr", "view", String(job.number), "--repo", job.repo, "--json", "state,headRefOid,isDraft"], timeoutMs: 60_000))
    if cur["state"] != .string("OPEN") { return GitHubPostResult(skipped: "PR이 \(jsToString(cur["state"])) 상태라 GitHub엔 올리지 않았어요.") }
    if cur["headRefOid"] != .string(r.pr.headSha) {
      return GitHubPostResult(skipped: "리뷰한 뒤 새 커밋이 올라와서 GitHub엔 올리지 않았어요. 다시 리뷰 요청해 주세요.")
    }
    let plan = ReviewAnalysis.githubReviewPlan(r, docUrl: docUrl)
    guard case let .review(event, body, comments) = plan else { return GitHubPostResult(skipped: plan.skipReason) }
    if event == .APPROVE && jsTruthy(cur["isDraft"]) { return GitHubPostResult(skipped: "draft PR이라 승인하지 않았어요.") }
    if event == .APPROVE && !pending {
      // The owner may have approved this exact commit himself already: never add a duplicate approval.
      let me = (try? await login()) ?? ""
      let mine = try await exec.exec(
        "gh", ["api", "--paginate", "repos/\(job.repo)/pulls/\(job.number)/reviews", "--jq", ".[] | [.user.login, .state, .commit_id, .html_url] | @tsv"],
        timeoutMs: 60_000)
      let existing = jsSplit(mine.stdout, "\n").map { jsSplit($0, "\t") }
        .filter { row in
          row.count >= 3 && jsStrictEquals(row[0], me) && row[1] == "APPROVED" && jsStrictEquals(row[2], r.pr.headSha)
        }
        .last.flatMap { $0.count > 3 ? $0[3] : nil }
      if let existing, !existing.isEmpty { return GitHubPostResult(url: existing, skipped: "이 커밋은 이미 승인돼 있어요.", quiet: true) }
    }
    if let leak = ctx.egressProblem(([body] + comments.map(\.body)).joined(separator: "\n")) {
      return GitHubPostResult(skipped: "민감 정보로 보이는 문자열(\(leak))이 있어서 GitHub엔 올리지 않았어요.")
    }
    let send = { (comments: [ReviewComment], body: String) async throws -> ExecOut in
      try await self.exec.exec(
        "gh", ["api", "-X", "POST", "repos/\(job.repo)/pulls/\(job.number)/reviews", "--input", "-"],
        input: GitHubPoster.reviewInput(commitId: r.pr.headSha, body: body, comments: comments, event: pending ? nil : event), timeoutMs: 120_000)
    }
    var res = try await send(comments, body)
    var movedToBody = false
    if res.code != 0 && !comments.isEmpty && GitHubPoster.anchorRefused.test(res.stdout + res.stderr) {
      // GitHub refused an anchor and rejects the whole review then: last resort, everything in the body.
      log("review", "인라인 위치 거부 → 본문으로: \(jsSlice(res.stdout + res.stderr, 0, 200))")
      let all = r.findings.map { "- `\(ReviewAnalysis.at($0))`: \(ReviewAnalysis.commentBody($0))" }.joined(separator: "\n")
      let tail = (docUrl ?? "").isEmpty ? "" : "\n\nFull write-up (Korean): \(docUrl!)"
      res = try await send([], "🤖 \(r.summaryEn)\n\n\(all)\(tail)")
      movedToBody = true
    }
    if res.code != 0 { throw BotError("GitHub 리뷰 게시 실패: \(jsSlice(res.stdout + res.stderr, 0, 300))") }
    let out = try JSONParser.parse(res.stdout)
    return GitHubPostResult(
      url: out["html_url"].present.map(jsToString), id: out["id"]?.numberValue, event: pending ? "PENDING" : event.rawValue,
      movedToBody: movedToBody)
  }

  /// deletePendingReview
  public func deletePending(repo: String, number: Int, id: Double) async throws {
    _ = try await exec.must("gh", ["api", "-X", "DELETE", "repos/\(repo)/pulls/\(number)/reviews/\(jsNumberToString(id))"], timeoutMs: 60_000)
  }
}
