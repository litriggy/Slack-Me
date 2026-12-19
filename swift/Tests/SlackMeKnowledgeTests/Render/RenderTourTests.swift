// Agent A (renderers): the review-tour.ts tests (test/review-tour.test.ts, 5), ported with their TS names.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let EVIL = #"</script><script>alert(1)</script><img src=x onerror=alert(2)>"'&"#
private let DIFF = [
  "diff --git a/src/app/service.ts b/src/app/service.ts", "--- a/src/app/service.ts", "+++ b/src/app/service.ts", "@@ -1,4 +1,6 @@", " function load() {",
  "+  const x = \"\(EVIL)\";", "+  call();", "   keep();", "-  old();", "   end();", " }",
].joined(separator: "\n")

private let git: Render.Tour.Git = { args in
  if args[0] == "merge-base" { return "mb\n" }
  if args[0] == "diff" && args[1] == "--numstat" { return "2\t1\tsrc/app/service.ts\n0\t3\tsrc/app/old.ts\n" }
  if args[0] == "diff" { return args.last == "src/app/service.ts" ? DIFF : "" }
  if args[0] == "show" { return (0..<60).map { i in "line \(i + 1) \(i == 39 ? EVIL : "")" }.joined(separator: "\n") }
  throw BotError("unexpected git \(args.joined(separator: " "))")
}

private func F(_ severity: Severity, _ p: String, _ line: Int? = nil) -> ReviewFinding {
  ReviewFinding(
    path: p, line: line, severity: severity, titleKo: "\(severity.rawValue) \(p):\(line.map { "\($0)" } ?? "undefined") \(EVIL)", bodyEn: "",
    whyKo: "why \(EVIL)", inline: true, flowKo: ["a", "b"], fixKo: "fix it")
}

private func result(_ findings: [ReviewFinding]) -> ReviewResult {
  ReviewResult(
    pr: PrInfo(
      title: "PR \(EVIL)", url: "javascript:alert(3)", author: "x", headSha: "head0000000", base: "main", additions: 2, deletions: 4, isDraft: false,
      files: ["src/app/service.ts", "src/app/old.ts"]),
    summaryKo: "summary \(EVIL)", summaryEn: "", findings: findings, dropped: [.init(titleKo: "dropped \(EVIL)", reasonKo: "already said", alreadyRaised: true)],
    approveBlockers: [], stats: .init(agyOk: true, agyCandidates: 0, codeReviewOk: true, truncated: false, minutes: 1),
    reviewedAt: jsDateParseISO("2026-01-02T03:04:00.000Z")!)
}

private let en = Locale(identifier: "en_US")

private func build(_ number: Int, _ findings: [ReviewFinding]) async throws -> Render.Tour.Model {
  try await Render.Tour.build(repo: "example-org/x", number: number, result: result(findings), base: "base0", collation: en, git: git)
}

@Suite("render: review tour (TS review-tour.test.ts)")
struct RenderTourTests {
  // TS: review-tour.test.ts "tour: step order — overview, blocking→major→minor then path:line, dropped last; out-of-diff marked"
  @Test("tour: step order — overview, blocking→major→minor then path:line, dropped last; out-of-diff marked")
  func stepOrder() async throws {
    let t = try await build(7, [F(.minor, "src/app/old.ts", 5), F(.blocking, "src/app/service.ts", 40), F(.major, "src/app/service.ts", 2), F(.blocking, "src/app/service.ts", 2)])
    #expect(
      t.steps.map { "\($0.kind.rawValue):\($0.severity?.rawValue ?? ""):\($0.path ?? ""):\($0.line.map { "\($0)" } ?? "")" } == [
        "overview:::", "finding:blocking:src/app/service.ts:2", "finding:blocking:src/app/service.ts:40", "finding:major:src/app/service.ts:2",
        "finding:minor:src/app/old.ts:5", "dropped:::",
      ])
    let inDiff = t.steps[1]
    #expect(inDiff.outside == false)
    #expect(inDiff.rows.contains { $0.hit && $0.kind == .add && $0.new == 2 })
    let out = t.steps[2]
    #expect(out.outside == true, "line 40 is not in the diff")
    #expect(out.rows.count == 31)
    #expect(out.rows.first { $0.hit }?.new == 40)
  }

  // TS: review-tour.test.ts "tour: zero findings → the changed code and '이슈 없음'"
  @Test("tour: zero findings → the changed code and '이슈 없음'")
  func zeroFindings() async throws {
    let t = try await build(8, [])
    #expect(t.steps.map(\.kind) == [.overview, .changes, .dropped])
    #expect(t.steps[1].text.first == "이슈 없음")
  }

  // TS: review-tour.test.ts "tour HTML: every PR/model/code string escaped, no external loads, only our two scripts"
  @Test("tour HTML: every PR/model/code string escaped, no external loads, only our two scripts")
  func htmlEscaped() async throws {
    let t = try await build(7, [F(.major, "src/app/service.ts", 2), F(.minor, "src/app/service.ts", 40)])
    let html = try Render.Tour.render(t, hljs: "window.hljs={getLanguage:function(){return null}};", license: "BSD-3 test")
    #expect(!html.contains("<script>alert("), "no injected script")
    #expect(!html.contains("<img"), "no injected tags")
    #expect(JSRegex("<script>", "g").allMatches(in: html).count == 2, "only the inlined highlight.js and the tour UI")
    #expect(JSRegex("<\\/script>", "g").allMatches(in: html).count == 2)
    #expect(html.contains("&lt;/script&gt;&lt;script&gt;alert(1)&lt;/script&gt;"))
    #expect(!html.contains("href=\"javascript:"), "non-GitHub URLs are never linked")
    #expect(JSRegex(#"Content-Security-Policy" content="default-src 'none'"#).test(html))
    let refs = JSRegex(#"\b(?:src|href|action)\s*=\s*"([^"]*)""#, "gi").allMatches(in: html).compactMap { $0[1] }
      .filter { JSRegex(#"^(https?:)?\/\/"#, "i").test($0) }
    #expect(refs.isEmpty, "no external references at all in this fixture")
    #expect(!JSRegex(#"url\(\s*["']?https?:|<link\b"#, "i").test(html))
    #expect(html.contains("변경 밖") && html.contains("리뷰 2026-01-02 12:04 KST"))
  }

  // TS: review-tour.test.ts "parseDiff: old/new line numbers through adds and deletes"
  @Test("parseDiff: old/new line numbers through adds and deletes")
  func parseDiff() {
    let rows = Render.Tour.parseDiff(DIFF)
    let fmt = { (x: Double?) in x.map { jsNumberToString($0) } ?? "-" }
    #expect(rows.filter { $0.kind != .hunk }.map { "\($0.kind.rawValue)\(fmt($0.old))/\(fmt($0.new))" } == ["ctx1/1", "add-/2", "add-/3", "ctx2/4", "del3/-", "ctx4/5", "ctx5/6"])
  }

  // TS: review-tour.test.ts "first page: methods are declarations (not calls or test names), a finding names its outer method"
  @Test("first page: methods are declarations (not calls or test names), a finding names its outer method")
  func firstPage() {
    let T = Render.Tour.self
    #expect(T.declName("  async #loadItems(") == "#loadItems", "multi-line signature")
    #expect(T.declName("export class OrderService {") == "OrderService")
    #expect(T.declName("pub async fn place_order(&self, id: &str) -> Result<()> {") == "place_order")
    #expect(T.declName("    const read = async (at: readonly number[]) => {") == "read")
    #expect(T.declName("  it(\"returns the items of an order\", async () => {") == nil, "a test name is not a method")
    #expect(T.declName("    expect(x).toEqual({") == nil)
    #expect(T.declName("  if (shown[first]) {") == nil)
    let file = ["export class OrderService {", "  async #loadItems(", "    orderId: string,", "  ): Promise<Item[]> {", "    const read = async (at) => {", "      const rows = await x()", "    }", "  }", "}"]
    #expect(T.enclosing(file, 6) == "#loadItems", "the method, not the closure inside it")
    let m = T.changedMethods(["diff --git a/a.ts b/a.ts", "@@ -1,2 +1,2 @@ export class A {", "-function gone() {", "+function fresh() {"].joined(separator: "\n"))
    #expect(m.count == 1 && m[0].file == "a.ts")
    #expect(m[0].items.map { "\($0.name)\($0.removed ? ":removed" : "")" } == ["A", "gone:removed", "fresh"])
    #expect(T.isTestPath("apps/x/test/unit/a.test.ts") && T.isTestPath("src/a.spec.ts") && !T.isTestPath("src/latest.ts"))
  }
}
