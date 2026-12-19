// review-pure.jsonl (scripts/parity/review-pure.ts): the pure review functions against what the TS code returns.
// Texts compare byte for byte. Records (finalize, siteEntries, enqueued jobs) compare with keys sorted: the stores are
// rollback-readable, not byte-identical, and a TS spread can put a key elsewhere than Kit's record writers do.
import Foundation
import SlackMeReview
import SlackMeTesting
import Testing

/// Keys sorted recursively (JS order does not matter for a record).
func canonical(_ v: JSONValue) -> JSONValue {
  switch v {
  case let .object(o):
    var out = JSObject()
    for k in o.keys.jsSorted() { out[k] = canonical(o[k]!) }
    return .object(out)
  case let .array(a): return .array(a.map(canonical))
  default: return v
  }
}

func strings(_ v: JSONValue?) -> [String]? { v?.arrayValue.map { $0.compactMap(\.stringValue) } }

private func report(_ bad: [VectorMismatch]) -> Comment { "\(bad.count) differ:\n\(bad.prefix(5).map(\.description).joined(separator: "\n"))" }

@Suite("review vectors (review-pure.jsonl)")
struct ReviewPureVectorTests {
  let vectors: [Vector]
  init() throws { vectors = try Vectors.load("review-pure") }

  @Test("review-guard.ts parseHunks / inHunk / cleanFlow / repoAllowed and site-publish.ts goodFlow")
  func guards() {
    let bad = Vectors.check(vectors) { v in
      switch v.fn {
      case "parseHunks": return .object(ReviewGuard.parseHunks(v["diff"]?.stringValue ?? "").object)
      case "inHunk":
        return .bool(ReviewGuard.inHunk(ReviewGuard.parseHunks(v["diff"]?.stringValue ?? ""), v["file"]?.stringValue ?? "", v["line"]?.intValue))
      case "cleanFlow": return ReviewGuard.cleanFlow(strings(v["steps"])).map(JSONValue.strings) ?? .null
      case "goodFlow": return .bool(ReviewGuard.goodFlow(strings(v["steps"])))
      case "repoAllowed": return .bool(ReviewGuard.repoAllowed(v["slug"]?.stringValue ?? "", strings(v["patterns"]) ?? []))
      default: return v.output
      }
    }
    #expect(bad.isEmpty, report(bad))
  }

  @Test("review.ts normalizePath / extractJson / parseVerifierOutput / compactDeletions")
  func parsing() {
    let bad = Vectors.check(vectors) { v in
      switch v.fn {
      case "normalizePath": return .string(ReviewAnalysis.normalizePath(v["p"]?.stringValue ?? ""))
      case "extractJson": return try ReviewAnalysis.extractJson(v["s"]?.stringValue ?? "")
      case "parseVerifierOutput": return try ReviewAnalysis.parseVerifierOutput(v["text"]?.stringValue ?? "").value
      case "compactDeletions": return .string(ReviewAnalysis.compactDeletions(v["diff"]?.stringValue ?? ""))
      default: return v.output
      }
    }
    #expect(bad.isEmpty, report(bad))
  }

  @Test("review.ts finalize / githubReviewPlan / renderDocSection, review-worker.ts slackSummary")
  func writeups() throws {
    var bad = Vectors.check(vectors, fn: "finalize") { v in
      let out = try ReviewAnalysis.parseVerifierOutput(v["text"]?.stringValue ?? "")
      let r = ReviewAnalysis.finalize(
        out, pr: PrInfo(json: v["pr"] ?? .null), anchors: ReviewGuard.parseHunks(v["diff"]?.stringValue ?? ""),
        stats: ReviewResult(json: ["stats": v["stats"] ?? .null]).stats, login: v["login"]?.stringValue ?? "", nowMs: v["now"]?.intValue ?? 0)
      return canonical(r.json)
    }.filter { !Vectors.same(canonical($0.vector.output), canonical(try! JSONParser.parse($0.actual))) }
    bad += Vectors.check(vectors) { v in
      switch v.fn {
      case "githubReviewPlan":
        return ReviewAnalysis.githubReviewPlan(ReviewResult(json: v["r"] ?? .null), docUrl: v["docUrl"]?.stringValue).json
      case "renderDocSection":
        let job = v["job"] ?? .null
        return .string(ReviewWriteups.renderDocSection(repo: job["repo"]?.stringValue ?? "", number: job["number"]?.intValue ?? 0, ReviewResult(json: v["r"] ?? .null)))
      case "slackSummary":
        return .string(ReviewWriteups.slackSummary(number: v["number"]?.intValue ?? 0, ReviewResult(json: v["r"] ?? .null), docUrl: v["docUrl"]?.stringValue, tail: v["tail"]?.stringValue ?? ""))
      default: return v.output
      }
    }
    #expect(bad.isEmpty, report(bad))
  }

  @Test("review-knowledge.ts renderReviewKnowledge in UTC, Asia/Seoul and America/Los_Angeles")
  func knowledge() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let principal = Persona.principal(try root.config(), env: root.env())
    let bad = Vectors.check(vectors, fn: "renderReviewKnowledge") { v in
      let jobs = (v["jobs"]?.arrayValue ?? []).map(ReviewJob.init(json:))
      let tz = try #require(TimeZone(identifier: v["tz"]?.stringValue ?? ""))
      return .string(ReviewKnowledge.render(jobs, principal: principal, timeZone: tz))
    }
    #expect(bad.isEmpty, report(bad))
  }

  @Test("site-publish.ts siteEntries / siteLink")
  func site() {
    var bad = Vectors.check(vectors, fn: "siteEntries") { v in
      let jobs = (v["jobs"]?.arrayValue ?? []).map(ReviewJob.init(json:))
      return canonical(.array(SitePages.entries(from: jobs, limit: v["limit"]?.intValue ?? 30).map(SitePages.json)))
    }.filter { !Vectors.same(canonical($0.vector.output), try! JSONParser.parse($0.actual)) }
    bad += Vectors.check(vectors, fn: "siteLink") { v in
      let site = v["site"]?.objectValue.map { Config.ReviewSite(slug: $0["slug"]?.stringValue ?? "", url: $0["url"]?.stringValue ?? "") }
      return .optional(SitePages.link(site, repo: v["repo"]?.stringValue ?? "", number: v["number"]?.intValue ?? 0))
    }
    #expect(bad.isEmpty, report(bad))
  }

  @Test("review.ts enqueueReview: the scripted sequence (allowlist, dedupe, queue, daily cap, store)")
  func enqueue() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let base = try root.config()
    let env = root.env()
    let clock = FakeClock(1_768_446_245_678)
    let ctx = ReviewContext(
      paths: root.paths, env: env, clock: clock, persona: PersonaContext(cfg: base, env: env), guardBinary: "/x/slackme-guard",
      home: root.base, newId: { "abcd1234" })
    var bad: [String] = []
    for v in vectors where v.fn == "enqueueReview" {
      let op = v["op"] ?? .null
      if let set = op["setStatus"]?.arrayValue, let i = set[0].intValue, let status = set[1].stringValue {
        try ctx.store.mutate { jobs in
          if case var .object(o) = jobs[i] {
            o["status"] = .string(status)
            jobs[i] = .object(o)
          }
        }
      }
      clock.set(op["now"]?.intValue ?? 1_768_446_245_678)
      var cfg = base
      if let r = op["review"]?.objectValue {
        if let e = r["enabled"]?.boolValue { cfg.review.enabled = e }
        if let repos = strings(r["repos"]) { cfg.review.repos = repos }
        if let q = r["maxQueue"]?.intValue { cfg.review.maxQueue = q }
        if let d = r["maxRunsPerPrPerDay"]?.intValue { cfg.review.maxRunsPerPrPerDay = d }
      }
      let q = v["req"] ?? .null
      let req = ReviewRequest(
        repo: q["repo"]?.stringValue ?? "", number: q["number"]?.intValue ?? 0, requester: q["requester"]?.stringValue ?? "",
        channel: q["channel"]?.stringValue ?? "", threadTs: q["threadTs"]?.stringValue ?? "", request: q["request"]?.stringValue,
        force: q["force"]?.boolValue)
      let stored = { Double(ctx.store.jobs().count) }
      let out: JSONValue
      switch try ReviewPipeline.enqueue(cfg, req, ctx: ctx) {
      case let .ok(job):
        var j = job
        j.id = "<id>"
        out = ["ok": true, "job": j.json, "stored": .number(stored())]
      case let .declined(reason): out = ["ok": false, "reason": .string(reason), "stored": .number(stored())]
      }
      if !Vectors.same(canonical(out), canonical(v.output)) { bad.append("\(v.location): \(out) ≠ \(v.output)") }
    }
    #expect(bad.isEmpty, "\(bad.joined(separator: "\n"))")
  }
}
