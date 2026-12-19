// Expectation files the review side writes right before a guarded run and the guards read/update (E writes, B's
// slackme-guard reads). TS field names; JSON.stringify(compact), mode 600.

/// site-publish.ts EXPECT: the site guard lets the publisher look up the configured artifact and publish exactly the
/// rendered file (by sha), at most twice (a version conflict retry), within 15 minutes.
public struct SiteExpectation: Sendable, Equatable {
  /// state/site-expect.json (passed to the guard as its argument).
  public static func file(stateDir: String) -> String { JSPath.join(stateDir, "site-expect.json") }
  /// state/site-publish-result.json (the PostToolUse site-result hook writes {at, response}).
  public static func resultFile(stateDir: String) -> String { JSPath.join(stateDir, "site-publish-result.json") }

  public var slug: String
  public var path: String
  public var sha: String
  public var createdAt: Double
  public var uses: Int?

  public init(slug: String, path: String, sha: String, createdAt: Double, uses: Int? = nil) {
    self.slug = slug
    self.path = path
    self.sha = sha
    self.createdAt = createdAt
    self.uses = uses
  }

  public init?(json: JSONValue) {
    guard let o = json.objectValue, let slug = o["slug"]?.stringValue, let p = o["path"]?.stringValue, let s = o["sha"]?.stringValue,
      let c = o["createdAt"]?.numberValue
    else { return nil }
    self.init(slug: slug, path: p, sha: s, createdAt: c, uses: o["uses"]?.numberValue.map { Int($0) })
  }

  /// {slug, path, sha, createdAt, uses?}
  public var json: JSONValue {
    var w = RecordWriter()
    w.put("slug", slug)
    w.put("path", path)
    w.put("sha", sha)
    w.put("createdAt", createdAt)
    w.put("uses", uses)
    return w.json
  }
}
