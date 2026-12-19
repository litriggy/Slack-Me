// Expectation files the review side writes right before a guarded run and the guards read/update (E writes, B's
// slackme-guard reads). TS field names; JSON.stringify(compact), mode 600.

/// review-guard.ts DocsExpectation: the docs guard lets through one insert of exactly this markdown (by sha).
public struct DocsExpectation: Sendable, Equatable {
  /// The env var naming the file in the writer's environment (docs.ts connectorEnv({ DOCS_EXPECT_FILE })).
  public static let envVar = "DOCS_EXPECT_FILE"
  /// state/docs-expect.json
  public static func file(stateDir: String) -> String { JSPath.join(stateDir, "docs-expect.json") }

  public var docId: String
  public var bodyId: String
  /// Insert after this block; nil = at the end of the tab.
  public var anchorId: String?
  /// sha256 of the trimmed markdown.
  public var sha: String
  public var createdAt: Double
  public var used: Bool?

  public init(docId: String, bodyId: String, anchorId: String? = nil, sha: String, createdAt: Double, used: Bool? = nil) {
    self.docId = docId
    self.bodyId = bodyId
    self.anchorId = anchorId
    self.sha = sha
    self.createdAt = createdAt
    self.used = used
  }

  /// nil unless docId, bodyId, sha are strings and createdAt a number (the guard then blocks: no expectation).
  public init?(json: JSONValue) {
    guard let o = json.objectValue, let d = o["docId"]?.stringValue, let b = o["bodyId"]?.stringValue, let s = o["sha"]?.stringValue,
      let c = o["createdAt"]?.numberValue
    else { return nil }
    self.init(docId: d, bodyId: b, anchorId: o["anchorId"]?.stringValue, sha: s, createdAt: c, used: o["used"]?.boolValue)
  }

  /// {docId, bodyId, anchorId?, sha, createdAt, used?} — the order docs.ts writes and the guard re-writes.
  public var json: JSONValue {
    var w = RecordWriter()
    w.put("docId", docId)
    w.put("bodyId", bodyId)
    w.put("anchorId", anchorId)
    w.put("sha", sha)
    w.put("createdAt", createdAt)
    w.put("used", used)
    return w.json
  }
}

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
