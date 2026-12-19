// Ported from test/review.test.ts (E's 10 of its 16: the bash-guard ×2, docs-guard and egress tests are B's, parseAnswer
// and the router C's). Same names, same data, same assertions.
import Foundation
import SlackMeReview
import SlackMeTesting
import Testing

let DIFF = [
  "diff --git a/src/app/service.ts b/src/app/service.ts",
  "--- a/src/app/service.ts",
  "+++ b/src/app/service.ts",
  "@@ -10,3 +10,5 @@ fn x() {",
  " ctx",
  "+add1",
  "+add2",
  " ctx",
  " ctx",
  "@@ -40 +42,0 @@",
  "-gone",
  "diff --git a/old.md b/old.md",
  "--- a/old.md",
  "+++ /dev/null",
  "@@ -1,2 +0,0 @@",
  "-x",
  "-y",
].joined(separator: "\n")

let PR = PrInfo(
  title: "t", url: "https://github.com/example-org/example-repo/pull/7", author: "fake-author", headSha: "1a2b3c4def", base: "main",
  additions: 1, deletions: 1, isDraft: false, files: ["src/app/service.ts", "docs/adr-0002.md"])
let OK_STATS = ReviewResult.Stats(agyOk: true, agyCandidates: 3, codeReviewOk: true, truncated: false, minutes: 9)

/// `verifier(findings)`: summary + findings + one dropped point, through the schema.
func verifier(_ findings: [JSONValue]) -> VerifierOutput {
  let v: JSONValue = [
    "summary_ko": "요약이에요. 둘째 문장.", "summary_en": "Summary.", "findings": .array(findings),
    "dropped": [["title_ko": "d", "reason_ko": "r"]],
  ]
  return try! VerifierOutput.parse(v)
}

/// `F(path, line, severity)`
func F(_ path: String, _ line: Int?, _ severity: String = "major") -> JSONValue {
  [
    "path": .string(path), "line": line.map { .number(Double($0)) } ?? .null, "severity": .string(severity), "title_ko": "제목",
    "body_en": "need to check x", "why_ko": "이유", "evidence": .null,
  ]
}

func finalize(_ v: VerifierOutput, _ pr: PrInfo, _ anchors: HunkAnchors, _ stats: ReviewResult.Stats, _ login: String) -> ReviewResult {
  ReviewAnalysis.finalize(v, pr: pr, anchors: anchors, stats: stats, login: login, nowMs: 1_700_000_000_000)
}

@Suite("review (test/review.test.ts)")
struct ReviewTests {
  // TS: test("diff hunks: right-side ranges for inline comments")
  @Test("diff hunks: right-side ranges for inline comments")
  func diffHunks() {
    let h = ReviewGuard.parseHunks(DIFF)
    #expect(JSONWriter.stringify(.object(h.object)) == #"{"src/app/service.ts":[[10,14]]}"#)
    #expect(ReviewGuard.inHunk(h, "src/app/service.ts", 12) == true)
    #expect(ReviewGuard.inHunk(h, "src/app/service.ts", 15) == false)
    #expect(ReviewGuard.inHunk(h, "src/app/service.ts", nil) == false)
    #expect(ReviewGuard.inHunk(h, "old.md", 1) == false)
  }

  // TS: test("repo allowlist")
  @Test("repo allowlist")
  func repoAllowlist() {
    #expect(ReviewGuard.repoAllowed("example-org/example-repo", ["example-org/*"]) == true)
    #expect(ReviewGuard.repoAllowed("Example-Org/example-indexer", ["example-org/*"]) == true)
    #expect(ReviewGuard.repoAllowed("example-orgx/y", ["example-org/*"]) == false)
    #expect(ReviewGuard.repoAllowed("other-org/other-repo", ["example-org/*"]) == false)
    #expect(ReviewGuard.repoAllowed("example-org/../x", ["example-org/*"]) == false)
    #expect(ReviewGuard.repoAllowed("example-org/a", ["example-org/b"]) == false)
  }

  // TS: test("finalize: kept findings are never dropped in code, paths normalised, fail-closed blockers")
  @Test("finalize: kept findings are never dropped in code, paths normalised, fail-closed blockers")
  func finalizeRules() {
    let anchors = ReviewGuard.parseHunks(DIFF)
    let r = finalize(verifier([F("./pr/src/app/service.ts", 12, "minor"), F("src/app/service.ts", 99, "blocking"), F("src/other/elsewhere.ts", 3)]), PR, anchors, OK_STATS, "fake-owner-login")
    #expect(r.findings.count == 3)  // a finding outside the PR still blocks an approval (goes to the body)
    #expect(r.findings.map { "\($0.severity.rawValue) \($0.path) \($0.inline)" } == [
      "blocking src/app/service.ts false",
      "major src/other/elsewhere.ts false",
      "minor src/app/service.ts true",
    ])
    #expect(ReviewAnalysis.githubReviewPlan(r).event == .COMMENT)
    #expect(ReviewAnalysis.normalizePath("b/./pr/a/x.ts") == "x.ts")
    #expect(r.approveBlockers == [])
    var ownPr = PR
    ownPr.author = "fake-owner-login"
    let own = finalize(verifier([]), ownPr, anchors, OK_STATS, "fake-owner-login")
    #expect(own.approveBlockers.contains { $0.contains("내 PR") })
    var failedStats = OK_STATS
    failedStats.agyOk = false
    failedStats.truncated = true
    let failed = finalize(verifier([]), PR, anchors, failedStats, "fake-owner-login")
    #expect(failed.approveBlockers.count == 2)
    var draftPr = PR
    draftPr.isDraft = true
    let draft = finalize(verifier([]), draftPr, anchors, OK_STATS, "fake-owner-login")
    #expect(draft.approveBlockers.contains("draft PR"))
  }

  // TS: test("already-raised open points block an approval and are said in Slack")
  @Test("already-raised open points block an approval and are said in Slack")
  func alreadyRaised() throws {
    let anchors = ReviewGuard.parseHunks(DIFF)
    let v = try ReviewAnalysis.parseVerifierOutput(
      "prose ```json\n{\"summary_ko\":\"머지 전에 고칠 건 없어요.\",\"summary_en\":\"s\",\"findings\":[],\"dropped\":[{\"title_ko\":\"열린 지적\",\"reason_ko\":\"이미 달림\",\"already_raised\":\"true\"},{\"title_ko\":\"n\",\"reason_ko\":\"r\"}]}\n```")
    #expect(v.dropped.map(\.alreadyRaised) == [true, false])
    let r = finalize(v, PR, anchors, OK_STATS, "fake-owner-login")
    #expect(r.approveBlockers.contains { $0.contains("이미 달린 지적 1개") })
    #expect(ReviewAnalysis.githubReviewPlan(r).skipReason != nil)
    let s = ReviewWriteups.slackSummary(number: 7, r, docUrl: nil, tail: "")
    #expect(JSRegex("#7 봤는데 새로 찾은 건 없고 전에 단 지적 1개가 아직 남아 있어요").test(s))
    #expect(!s.contains("문제없어 보여요"))
    #expect(JSRegex("새 이슈 없음 · 이미 달린 지적 1개가 아직 남음").test(ReviewWriteups.renderDocSection(repo: "example-org/example-repo", number: 7, r)))
    // a missing findings key is an error, never a clean review
    #expect(throws: (any Error).self) { try ReviewAnalysis.parseVerifierOutput(#"{"summary_ko":"x","summary_en":"y","dropped":[]}"#) }
  }

  // TS: test("github plan: approve only when clean, line comments where possible")
  @Test("github plan: approve only when clean, line comments where possible")
  func githubPlan() throws {
    let anchors = ReviewGuard.parseHunks(DIFF)
    let clean = finalize(verifier([]), PR, anchors, OK_STATS, "fake-owner-login")
    let p1 = ReviewAnalysis.githubReviewPlan(clean, docUrl: "https://claude.ai/artifact/doc")
    guard case let .review(e1, body1, _) = p1 else { Issue.record("expected a review"); return }
    #expect(e1 == .APPROVE && body1.contains("Full write-up"))
    var noCodeReview = OK_STATS
    noCodeReview.codeReviewOk = false
    let blocked = finalize(verifier([]), PR, anchors, noCodeReview, "fake-owner-login")
    #expect(ReviewAnalysis.githubReviewPlan(blocked).skipReason != nil)
    let issues = finalize(verifier([F("src/app/service.ts", 12), F("src/app/service.ts", 99, "blocking")]), PR, anchors, OK_STATS, "fake-owner-login")
    let p2 = ReviewAnalysis.githubReviewPlan(issues)
    guard case let .review(e2, body2, comments) = p2 else { Issue.record("expected a review"); return }
    #expect(e2 == .COMMENT)
    #expect(comments.count == 1)
    #expect(comments[0].path == "src/app/service.ts" && comments[0].line == 12 && comments[0].side == "RIGHT")
    #expect(body2.contains("**Blocking:**") && body2.contains("src/app/service.ts:99"))
  }

  // TS: test("write-ups: doc table and Slack summary say what happened, not more")
  @Test("write-ups: doc table and Slack summary say what happened, not more")
  func writeups() {
    let anchors = ReviewGuard.parseHunks(DIFF)
    let r = finalize(verifier([F("src/app/service.ts", 12)]), PR, anchors, OK_STATS, "fake-owner-login")
    let doc = ReviewWriteups.renderDocSection(repo: "example-org/example-repo", number: 7, r)
    #expect(doc.hasPrefix("## example-repo #7"))
    #expect(doc.contains("| 고쳐야 함 | [src/app/service.ts:12](https://github.com/example-org/example-repo/blob/1a2b3c4def/src/app/service.ts#L12)"))
    #expect(doc.contains("<details><summary>걸러낸 지적 1개</summary>"))
    #expect(!JSRegex("gemini|code-review|opus", "i").test(doc))  // the write-up is one review, not a list of tools
    let s = ReviewWriteups.slackSummary(number: 7, r, docUrl: "https://claude.ai/artifact/doc", tail: "TAIL")
    #expect(s.hasPrefix("#7 봤는데 실질적인 이슈 1개 있어요\n1) ") && s.contains("리뷰 페이지 https://claude.ai/artifact/doc") && s.hasSuffix("\nTAIL"), "\(s)")
    #expect(!s.contains("승인했어요"))
  }

  // TS: test("diagram steps: stray Chinese characters or too few steps mean no diagram")
  @Test("diagram steps: stray Chinese characters or too few steps mean no diagram")
  func diagramSteps() {
    #expect(ReviewGuard.cleanFlow([" 두 요청이 동시에 도착 ", "둘 다 재고 확인 통과", ""]) == ["두 요청이 동시에 도착", "둘 다 재고 확인 통과"])
    #expect(ReviewGuard.cleanFlow(["결제 확認 실패", "주문 취소"]) == nil)
    #expect(ReviewGuard.cleanFlow(["한 단계"]) == nil)
    #expect(ReviewGuard.cleanFlow(nil) == nil)
  }

  // TS: test("compactDeletions: deleted files become one line each, other changes stay")
  @Test("compactDeletions: deleted files become one line each, other changes stay")
  func compactDeletions() {
    let d = [
      "diff --git a/examples/a.ts b/examples/a.ts",
      "deleted file mode 100644",
      "index 123..000",
      "--- a/examples/a.ts",
      "+++ /dev/null",
      "@@ -1,3 +0,0 @@",
      "-x",
      "-y",
      "-z",
      "diff --git a/README.md b/README.md",
      "--- a/README.md",
      "+++ b/README.md",
      "@@ -1 +1 @@",
      "-old",
      "+new",
      "",
    ].joined(separator: "\n")
    let c = ReviewAnalysis.compactDeletions(d)
    #expect(JSRegex(#"\[deleted file: examples\/a\.ts, 3 lines removed — content omitted\]"#).test(c))
    #expect(!c.contains("-y"))
    #expect(c.contains("+new") && c.contains("-old"))
  }

  // TS: test("review knowledge: per PR, per commit, with GitHub state")
  @Test("review knowledge: per PR, per commit, with GitHub state")
  func reviewKnowledge() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let principal = Persona.principal(try root.config(), env: root.env())  // the test data root's principal
    let anchors = ReviewGuard.parseHunks(DIFF)
    var r1 = finalize(verifier([F("src/app/service.ts", 12)]), PR, anchors, OK_STATS, "fake-owner-login")
    r1.reviewedAt = 1
    var pr2 = PR
    pr2.headSha = "bbbbbbb"
    var r2 = finalize(verifier([]), pr2, anchors, OK_STATS, "fake-owner-login")
    r2.reviewedAt = 2
    r2.resolved = [.init(titleKo: "제목", howKo: "고침")]
    func job(_ id: String, _ status: ReviewStatus, _ result: ReviewResult) -> ReviewJob {
      ReviewJob(id: id, repo: "example-org/example-repo", number: 7, requester: "u", channel: "c", threadTs: "t", createdAt: 0, status: status, attempts: 1, result: result)
    }
    let md = ReviewKnowledge.render([job("a", .posted, r1), job("b", .awaitingApproval, r2)], principal: principal)
    #expect(JSRegex("## example-repo#7 — t").test(md))
    let newer = try #require(md.range(of: "커밋 bbbbbbb"))
    let older = try #require(md.range(of: "커밋 1a2b3c4"))
    #expect(newer.lowerBound < older.lowerBound)  // newest first
    #expect(JSRegex(#"\[고쳐짐\] 제목 — 고침"#).test(md))
    #expect(JSRegex(#"GitHub 게시는 Alex 확인\(✅\) 대기"#).test(md))  // the test data root's principal
  }

  // TS: test("agy is optional: without it the review runs on Claude alone and may still be approved")
  @Test("agy is optional: without it the review runs on Claude alone and may still be approved")
  func agyOptional() throws {
    let dir = try TempDataRoot.makeTempDir("acs bin ")
    defer { FS.rm(dir, recursive: true) }
    let bin = JSPath.join(dir, "fake-agy")
    try FS.writeFile(bin, "#!/bin/sh\nexit 0\n", mode: 0o755)
    try FS.writeFile(JSPath.join(dir, "not-executable"), "x", mode: 0o644)
    let home = NSHomeDirectory()
    let path = ProcessInfo.processInfo.environment["PATH"]
    #expect(ReviewPipeline.binAvailable(bin, path: path, home: home), "an absolute path")
    #expect(ReviewPipeline.binAvailable("fake-agy", path: "/nonexistent:\(dir)", home: home), "a bare name through PATH")
    #expect(!ReviewPipeline.binAvailable("fake-agy", path: "/nonexistent", home: home))
    #expect(!ReviewPipeline.binAvailable(JSPath.join(dir, "not-executable"), path: path, home: home))
    #expect(!ReviewPipeline.binAvailable(JSPath.join(dir, "missing"), path: path, home: home))
    #expect(!ReviewPipeline.binAvailable("", path: path, home: home))
    let anchors = ReviewGuard.parseHunks(DIFF)
    let claudeOnly = finalize(verifier([]), PR, anchors, .init(agyOk: false, agySkipped: true, agyCandidates: 0, codeReviewOk: true, truncated: false, minutes: 9), "fake-owner-login")
    #expect(claudeOnly.approveBlockers == [], "not installed is not failed")
    #expect(ReviewAnalysis.githubReviewPlan(claudeOnly).event == .APPROVE)
    var agyFailed = OK_STATS
    agyFailed.agyOk = false
    let failed = finalize(verifier([]), PR, anchors, agyFailed, "fake-owner-login")
    #expect(failed.approveBlockers.contains { $0.contains("gemini") }, "an installed agy that failed still blocks")
  }
}
