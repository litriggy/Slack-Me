import SlackMeKit

// The review's Slack summary (review-worker.ts slackSummary). Byte-identical to TS (vectors). The write-up itself is the
// shared site's section (SitePublisher).

public enum ReviewWriteups {
  private static let sentenceEnd = JSRegex(#"(?<=[.!?。])\s+"#)
  private static let nothingToFix = JSRegex("(고칠|문제|이슈)[^.]*없어요")
  static let blockersLead = JSRegex("^승인하지 않아요: ")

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
