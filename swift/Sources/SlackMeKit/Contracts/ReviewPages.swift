// The review site and PR tours (site.ts, review-tour.ts). Agent A implements ReviewPages (Render/), agent E consumes it,
// the composition root wires it.

/// One PR's latest review on the shared site (site.ts SiteEntry).
public struct SiteEntry: Sendable, Equatable {
  public var repo: String
  public var number: Int
  public var status: ReviewStatus
  public var githubUrl: String?
  public var result: ReviewResult
  public init(repo: String, number: Int, status: ReviewStatus, githubUrl: String? = nil, result: ReviewResult) {
    self.repo = repo
    self.number = number
    self.status = status
    self.githubUrl = githubUrl
    self.result = result
  }
}

public enum SiteAnchor {
  private static let nonAlnum = JSRegex("[^a-z0-9]+", "g")
  private static let edgeDash = JSRegex("^-|-$", "g")

  /// site.ts siteAnchor: an ASCII-only #name for the artifact URL — the repo name lower-cased, runs of anything else
  /// as "-", no leading/trailing "-", then "-<number>".
  public static func of(repo: String, number: Int) -> String {
    let parts = jsSplit(repo, "/")
    let base = parts.count > 1 ? parts[1] : repo
    let name = edgeDash.replace(nonAlnum.replace(jsToLowerCase(base), with: "-"), with: "")
    return "\(name)-\(number)"
  }
}

/// The HTML renderers (site.ts renderSite, review-tour.ts writeTour).
public protocol ReviewPages: Sendable {
  /// site.ts renderSite(entries, updatedAt): the whole self-contained page.
  func renderSite(_ entries: [SiteEntry], updatedAtMs: Int) -> String
  /// review-tour.ts writeTour: renders the PR tour into `dir` (default state/review-tours) from the clone (default
  /// Paths.reviewClone), fetching a missing base/head once; `base` defaults to result.pr.baseSha, else GitHub.
  /// Returns the file written.
  func writeTour(job: ReviewJob, result: ReviewResult, dir: String?, base: String?, clone: String?) async throws -> String
}

extension ReviewPages {
  public func writeTour(job: ReviewJob, result: ReviewResult) async throws -> String {
    try await writeTour(job: job, result: result, dir: nil, base: nil, clone: nil)
  }
}
