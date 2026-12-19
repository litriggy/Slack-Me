import SlackMeKit

// The review's own write-ups: the Korean section for the shared review doc (review.ts renderDocSection) and the Slack
// summary (review-worker.ts slackSummary). Byte-identical to TS (vectors).

public enum ReviewWriteups {
  private static let pipe = JSRegex(#"\|"#, "g")
  private static let breaks = JSRegex(#"\s*\n\s*"#, "g")
  private static let sentenceEnd = JSRegex(#"(?<=[.!?。])\s+"#)
  private static let nothingToFix = JSRegex("(고칠|문제|이슈)[^.]*없어요")
  static let blockersLead = JSRegex("^승인하지 않아요: ")

  /// SEV_KO
  static func severityKo(_ s: Severity) -> String {
    switch s {
    case .blocking: "머지 전 필수"
    case .major: "고쳐야 함"
    case .minor: "작은 문제"
    }
  }

  /// `cell(s)`: one table cell — no pipes, one line.
  static func cell(_ s: String) -> String { jsTrim(breaks.replace(pipe.replace(s, with: "/"), with: " ")) }

  /// renderDocSection: the Korean section for the shared review doc (newest first).
  public static func renderDocSection(repo: String, number: Int, _ r: ReviewResult) -> String {
    let date = jsSlice(jsISOString(r.reviewedAt) ?? "Invalid Date", 0, 10)
    let parts = jsSplit(repo, "/")
    let repoName = parts.count > 1 ? parts[1] : "undefined"
    func blob(_ p: String, _ l: Int?) -> String {
      "https://github.com/\(repo)/blob/\(r.pr.headSha)/\(p)\((l ?? 0) != 0 ? "#L\(l!)" : "")"
    }
    let open = r.dropped.filter { $0.alreadyRaised == true }.count
    let verdict: String
    if !r.findings.isEmpty {
      verdict = "실질적인 이슈 \(r.findings.count)개\(open > 0 ? " · 이미 달린 지적 \(open)개도 남음" : "")"
    } else if open > 0 {
      verdict = "새 이슈 없음 · 이미 달린 지적 \(open)개가 아직 남음"
    } else if !r.approveBlockers.isEmpty {
      verdict = "이슈 없음 (승인은 안 함: \(r.approveBlockers.joined(separator: ", ")))"
    } else {
      verdict = "이슈 없음 — 승인 대상"
    }
    var lines = [
      "## \(repoName) #\(number) · \(cell(r.pr.title))",
      "",
      "**\(verdict)** · \(date) · 작성자 \(r.pr.author) · +\(r.pr.additions)/−\(r.pr.deletions) · [PR 보기](\(r.pr.url)) · 리뷰한 커밋 `\(jsSlice(r.pr.headSha, 0, 7))`",
      "",
      jsTrim(r.summaryKo),
    ]
    if !r.findings.isEmpty {
      lines += ["", "| 심각도 | 위치 | 이슈 | 왜 문제인지 |", "| --- | --- | --- | --- |"]
      for f in r.findings {
        lines.append("| \(severityKo(f.severity)) | [\(ReviewAnalysis.at(f))](\(blob(f.path, f.line))) | \(cell(f.titleKo)) | \(cell(f.whyKo)) |")
      }
    }
    if !r.dropped.isEmpty {
      lines += ["", "<details><summary>걸러낸 지적 \(r.dropped.count)개</summary>", ""]
      for x in r.dropped.prefix(30) {
        lines.append("- \(x.alreadyRaised == true ? "(이미 지적됨, 아직 남음) " : "")\(cell(x.titleKo)): \(cell(x.reasonKo))")
      }
      lines += ["", "</details>"]
    }
    return lines.joined(separator: "\n")
  }

  /// slackSummary: the Slack summary. A clean review says why it's fine (the summary minus a sentence that only repeats
  /// "nothing to fix").
  public static func slackSummary(number: Int, _ r: ReviewResult, docUrl: String?, tail: String) -> String {
    let why = jsTrim(sentenceEnd.split(r.summaryKo).filter { !nothingToFix.test($0) }.joined(separator: " "))
    return reviewSummary(SummaryInput(
      number: number,
      findings: r.findings.map { SummaryInput.Finding(severity: $0.severity, titleKo: $0.titleKo, path: $0.path, line: $0.line) },
      openRaised: r.dropped.filter { $0.alreadyRaised == true }.count,
      resolved: (r.resolved ?? []).map(\.titleKo),
      cleanLead: jsSlice(why.isEmpty ? r.summaryKo : why, 0, 300),
      pageUrl: docUrl,
      control: tail))
  }
}
