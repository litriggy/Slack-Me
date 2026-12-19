import Foundation
import SlackMeKit

// review-knowledge.ts (SEAMS L2): knowledge/reviews.md — what the bot's PR reviews found, per PR and per reviewed
// commit, newest first. The answering model reads it for follow-ups in the thread ("리뷰 어떻게 됐어?", "머지해도 돼?"), so
// it answers from the actual results instead of guessing. Merge decisions stay the owner's.

public enum ReviewKnowledge {
  private static let repoOwner = JSRegex(#"^[^/]+\/"#)

  /// knowledge/reviews.md
  public static func file(_ paths: Paths) -> String { JSPath.join(paths.knowledgeDir, "reviews.md") }

  /// `when(ms)`: local "YYYY-MM-DD HH:MM" (JS Date getters in `timeZone`).
  static func when(_ ms: Double, _ timeZone: TimeZone) -> String {
    let p = jsLocalParts(Int(ms.rounded(.towardZero)), timeZone: timeZone)
    func z(_ n: Int) -> String { jsPadStart(String(n), 2, "0") }
    return "\(p.year)-\(z(p.month))-\(z(p.day)) \(z(p.hours)):\(z(p.minutes))"
  }

  static func githubState(_ j: ReviewJob, name: String, nameI: String) -> String {
    switch j.status {
    case .posted: return "GitHub에 올림 (\(j.githubUrl ?? ""))"
    case .awaitingApproval: return "GitHub 게시는 \(name) 확인(✅) 대기"
    case .rejected: return "\(nameI) GitHub 게시를 거절(❌)"
    case .expired: return "확인 만료로 GitHub에 안 올림"
    default:
      let note = j.note.map { ReviewWriteups.blockersLead.replace($0, with: "") }
      return "GitHub에 안 올림\((j.note ?? "").isEmpty ? "" : " (\(note!))")"
    }
  }

  /// renderReviewKnowledge(jobs): the 20 most recently reviewed PRs, each with up to 5 reviewed commits.
  public static func render(_ jobs: [ReviewJob], principal: Config.Principal, timeZone: TimeZone = .current) -> String {
    let tokens = Persona.tokens(principal)
    let name = tokens.first { $0.key == "name" }?.value ?? ""
    let nameI = tokens.first { $0.key == "nameI" }?.value ?? ""
    var order: [String] = []
    var byPr: [JSKey: [ReviewJob]] = [:]
    for j in jobs {
      guard j.result != nil else { continue }
      let k = "\(j.repo)#\(j.number)"
      if byPr[JSKey(k)] == nil { order.append(k) }
      byPr[JSKey(k), default: []].append(j)
    }
    let newestFirst: (ReviewJob, ReviewJob) -> Double = { $1.result!.reviewedAt - $0.result!.reviewedAt }
    let prs = order
      .map { k in (k, byPr[JSKey(k)]!.jsSorted(by: newestFirst)) }
      .jsSorted { $1.1[0].result!.reviewedAt - $0.1[0].result!.reviewedAt }
      .prefix(20)
    var lines = [
      "# PR 리뷰 기록 (봇이 자동으로 남김)",
      "PR마다 최근 리뷰가 위에 있다. 커밋이 바뀌면 다시 리뷰한다. 머지 여부는 \(nameI) 정한다.",
      "",
    ]
    for (k, js) in prs {
      let latest = js[0].result!
      lines.append("## \(repoOwner.replace(k, with: "")) — \(latest.pr.title)")
      lines.append("PR: \(latest.pr.url) · 작성자 \(latest.pr.author)")
      var seen = Set<JSKey>()
      for j in js {
        let r = j.result!
        let key = JSKey("\(r.pr.headSha):\(jsNumberToString(r.reviewedAt))")
        if seen.contains(key) || seen.count >= 5 { continue }
        seen.insert(key)
        let blockers = r.findings.isEmpty && !r.approveBlockers.isEmpty ? " · 승인 안 함: \(r.approveBlockers.joined(separator: ", "))" : ""
        lines.append("- \(when(r.reviewedAt, timeZone)) · 커밋 \(jsSlice(r.pr.headSha, 0, 7)) · 이슈 \(r.findings.count)개\(blockers) · \(githubState(j, name: name, nameI: nameI))")
        for f in r.findings { lines.append("  - [\(f.severity.rawValue)] \(f.titleKo) (\(ReviewAnalysis.at(f)))") }
        for x in r.resolved ?? [] { lines.append("  - [고쳐짐] \(x.titleKo) — \(x.howKo)") }
      }
      lines.append("")
    }
    return lines.joined(separator: "\n")
  }

  /// writeReviewKnowledge(): best effort, and never a suspicious string into knowledge.
  public static func write(_ ctx: ReviewContext) {
    let md = render(ctx.store.jobs(), principal: ctx.persona.principal)
    if ctx.egressProblem(md) != nil { return }
    do {
      try FS.mkdirp(ctx.paths.knowledgeDir)
      try FS.writeFile(file(ctx.paths), md)
    } catch {
      // knowledge is best effort
    }
  }
}
