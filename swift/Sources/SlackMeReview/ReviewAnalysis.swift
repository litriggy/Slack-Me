import SlackMeKit

// review.ts, the pure half of the analysis: the JSON in a model's answer, path normalisation, deleted-file compaction,
// the code-side rules on the verifier's output (finalize) and the GitHub review plan. Byte-identical to TS (vectors).

/// One GitHub line comment (review.ts ReviewComment).
public struct ReviewComment: Sendable, Equatable {
  public var path: String
  /// The finding's line (always set for an inline finding).
  public var line: Int?
  public var side: String
  public var body: String
  public init(path: String, line: Int?, side: String = "RIGHT", body: String) {
    self.path = path
    self.line = line
    self.side = side
    self.body = body
  }
  /// {path, line, side, body}
  public var json: JSONValue {
    var o = JSObject()
    o["path"] = .string(path)
    if let line { o["line"] = .number(Double(line)) }
    o["side"] = .string(side)
    o["body"] = .string(body)
    return .object(o)
  }
}

/// review.ts GithubPlan: what would go to GitHub, or why nothing goes.
public enum GitHubPlan: Sendable, Equatable {
  case skip(String)
  case review(event: ReviewEvent, body: String, comments: [ReviewComment])

  public var event: ReviewEvent? {
    if case let .review(e, _, _) = self { return e }
    return nil
  }
  public var skipReason: String? {
    if case let .skip(s) = self { return s }
    return nil
  }
  /// `{skip}` or `{event, body, comments}` as TS returns it.
  public var json: JSONValue {
    switch self {
    case let .skip(s): return ["skip": .string(s)]
    case let .review(e, body, comments): return ["event": .string(e.rawValue), "body": .string(body), "comments": .array(comments.map(\.json))]
    }
  }
}

/// A failure the requester should see as is (review.ts ReviewUserError), vs. an internal error.
public struct ReviewUserError: JSErrorConvertible, CustomStringConvertible, Equatable {
  public let message: String
  public init(_ message: String) { self.message = message }
  public var jsName: String { "Error" }
  public var jsMessage: String { message }
  public var description: String { message }
}

public enum ReviewAnalysis {
  private static let fence = JSRegex(#"```(?:json)?\s*\n([\s\S]*?)\n```"#)
  private static let backticks = JSRegex("^`|`$", "g")
  private static let dotSlash = JSRegex(#"^\.\/"#)
  private static let sidePrefix = JSRegex(#"^(pr|a|b)\/"#)
  private static let diffStart = JSRegex("(?=^diff --git )", "m")
  private static let deletedMode = JSRegex("^deleted file mode ", "m")
  private static let minusPath = JSRegex(#"^--- a\/(.+)$"#, "m")
  private static let gitPath = JSRegex(#"^diff --git a\/(\S+)"#)

  /// extractJson: the JSON object in a model's text answer (it may wrap it in prose or a code fence).
  public static func extractJson(_ s: String) throws -> JSONValue {
    let body = fence.exec(s).flatMap { $0[1] } ?? s
    let a = jsIndexOf(body, "{")
    let b = jsLastIndexOf(body, "}")
    if a < 0 || b < a { throw BotError("JSON 없음") }
    return try JSONParser.parse(jsSlice(body, a, b + 1))
  }

  /// parseVerifierOutput: the verifier's answer → the checked object. A missing `findings` key throws.
  public static func parseVerifierOutput(_ text: String) throws -> VerifierOutput {
    try VerifierOutput.parse(try extractJson(text))
  }

  /// normalizePath: the verifier runs from the job root, so paths come back as ./pr/x, pr/x, a/x, b/x or `x`.
  public static func normalizePath(_ p: String) -> String {
    var s = backticks.replace(jsTrim(p), with: "")
    while true {
      let n = sidePrefix.replace(dotSlash.replace(s, with: ""), with: "")
      if jsStrictEquals(n, s) { return s }
      s = n
    }
  }

  /// compactDeletions: each deleted file's body in a unified diff becomes one line (its path and how many lines went).
  public static func compactDeletions(_ diff: String) -> String {
    diffStart.split(diff).map { p -> String in
      if !deletedMode.test(p) { return p }
      let file = minusPath.exec(p)?[1] ?? gitPath.exec(p)?[1] ?? "?"
      let removed = jsSplit(p, "\n").filter { jsStartsWith($0, "-") && !jsStartsWith($0, "---") }.count
      return "diff --git a/\(file) b/\(file)\ndeleted file mode 100644\n[deleted file: \(file), \(removed) lines removed — content omitted]\n"
    }.joined()
  }

  /// finalize: the code-side rules on the verifier's output. A kept finding is never dropped in code (that would turn
  /// into an approval); a file outside the PR or a line outside the diff just can't be a line comment.
  public static func finalize(
    _ v: VerifierOutput, pr: PrInfo, anchors: HunkAnchors, stats: ReviewResult.Stats, login: String, nowMs: Int
  ) -> ReviewResult {
    let dropped = v.dropped.map { ReviewResult.Dropped(titleKo: $0.titleKo, reasonKo: $0.reasonKo, alreadyRaised: $0.alreadyRaised) }
    var findings: [ReviewFinding] = []
    for f in v.findings {
      let p = normalizePath(f.path)
      findings.append(ReviewFinding(
        path: p, line: f.line, severity: f.severity, titleKo: f.titleKo, bodyEn: f.bodyEn, whyKo: f.whyKo,
        inline: ReviewGuard.inHunk(anchors, p, f.line), flowKo: ReviewGuard.cleanFlow(f.flowKo), fixKo: f.fixKo))
    }
    findings = findings.jsSorted { Double(rank($0.severity) - rank($1.severity)) }
    var blockers: [String] = []
    if !stats.agyOk && stats.agySkipped != true { blockers.append("1차 리뷰(gemini)가 실패함") }
    if !stats.codeReviewOk { blockers.append("/code-review 가 실패함") }
    if stats.truncated { blockers.append("diff가 커서 일부만 봄") }
    if pr.isDraft { blockers.append("draft PR") }
    if !login.isEmpty && jsStrictEquals(jsToLowerCase(pr.author), jsToLowerCase(login)) { blockers.append("내 PR이라 GitHub에서 승인할 수 없음") }
    // "Already commented" is not "fixed": an open point someone raised before must still block an approval.
    let open = dropped.filter { $0.alreadyRaised == true }.count
    if open > 0 { blockers.append("이미 달린 지적 \(open)개가 아직 남아 있음") }
    let resolved = v.resolved.map { ReviewResult.Resolved(titleKo: $0.titleKo, howKo: $0.howKo) }
    return ReviewResult(
      pr: pr, summaryKo: v.summaryKo, summaryEn: v.summaryEn, findings: findings, dropped: dropped, resolved: resolved,
      approveBlockers: blockers, stats: stats, reviewedAt: Double(nowMs))
  }

  static func rank(_ s: Severity) -> Int {
    switch s {
    case .blocking: 0
    case .major: 1
    case .minor: 2
    }
  }

  /// A finding as a GitHub comment body.
  static func commentBody(_ f: ReviewFinding) -> String { f.severity == .blocking ? "**Blocking:** \(f.bodyEn)" : f.bodyEn }

  /// `${f.path}${f.line ? `:${f.line}` : ""}`
  static func at(_ f: ReviewFinding) -> String { f.path + ((f.line ?? 0) != 0 ? ":\(f.line!)" : "") }

  /// githubReviewPlan: line comments where the line is in the diff, the rest in the review body; an approval only for
  /// a clean review without blockers.
  public static func githubReviewPlan(_ r: ReviewResult, docUrl: String? = nil) -> GitHubPlan {
    let tail = (docUrl ?? "").isEmpty ? "" : "\n\nFull write-up (Korean): \(docUrl!)"
    if r.findings.isEmpty {
      if !r.approveBlockers.isEmpty { return .skip("승인하지 않아요: \(r.approveBlockers.joined(separator: ", "))") }
      return .review(event: .APPROVE, body: "🤖 \(r.summaryEn)\(tail)", comments: [])
    }
    let comments = r.findings.filter(\.inline).map { ReviewComment(path: $0.path, line: $0.line, body: commentBody($0)) }
    let rest = r.findings.filter { !$0.inline }.map { "- `\(at($0))`: \(commentBody($0))" }
    return .review(event: .COMMENT, body: "🤖 \(r.summaryEn)\(rest.isEmpty ? "" : "\n\n\(rest.joined(separator: "\n"))")\(tail)", comments: comments)
  }
}
