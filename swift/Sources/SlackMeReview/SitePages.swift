import SlackMeKit

// site-publish.ts, the pure parts: which reviews the shared site shows and the link to a PR's section on it.

public enum SitePages {
  /// siteEntries(limit): the latest finished review per PR (failed, rejected and queued ones are left off), newest
  /// first. A posted job replaces a not-posted one of the same review (same reviewedAt).
  public static func entries(from jobs: [ReviewJob], limit: Int = 30) -> [SiteEntry] {
    var order: [String] = []
    var keep: [JSKey: SiteEntry] = [:]
    for j in jobs {
      guard let result = j.result, ![.failed, .rejected, .queued].contains(j.status) else { continue }
      let key = "\(jsToLowerCase(j.repo))#\(j.number)"
      let prev = keep[JSKey(key)]
      let newer = prev == nil || result.reviewedAt > prev!.result.reviewedAt
      let samePostedNow = prev != nil && result.reviewedAt == prev!.result.reviewedAt && j.status == .posted
      if newer || samePostedNow {
        if prev == nil { order.append(key) }
        keep[JSKey(key)] = SiteEntry(repo: j.repo, number: j.number, status: j.status, githubUrl: j.githubUrl, result: result)
      }
    }
    let list = order.map { keep[JSKey($0)]! }.jsSorted { $1.result.reviewedAt - $0.result.reviewedAt }
    return Array(list.prefix(max(0, limit)))
  }

  /// siteLink: the PR's section on the configured site, nil without a site.
  public static func link(_ site: Config.ReviewSite?, repo: String, number: Int) -> String? {
    site.map { "\($0.url)#\(SiteAnchor.of(repo: repo, number: number))" }
  }

  /// A SiteEntry as site.ts holds it: {repo, number, status, githubUrl?, result}.
  public static func json(_ e: SiteEntry) -> JSONValue {
    var o = JSObject()
    o["repo"] = .string(e.repo)
    o["number"] = .number(Double(e.number))
    o["status"] = .string(e.status.rawValue)
    if let g = e.githubUrl { o["githubUrl"] = .string(g) }
    o["result"] = e.result.json
    return .object(o)
  }
}
