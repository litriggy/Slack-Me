import assert from "node:assert/strict";
import { test } from "node:test";
import { parseAnswer } from "../src/answer.ts";
import { type ReviewResult, finalize, githubReviewPlan, normalizePath, parseVerifierOutput, renderDocSection } from "../src/review.ts";
import { docsCallProblem, egressProblem, inHunk, parseHunks, repoAllowed, reviewBashProblem, sha } from "../src/review-guard.ts";
import { slackSummary } from "../src/review-worker.ts";

test("review bash guard: read-only git and stdin filters pass", () => {
  for (const c of [
    "git diff origin/HEAD...review/pr-7-a1b2c3d4 --stat",
    "git rev-parse review/pr-7-a1b2c3d4 && git diff origin/HEAD...review/pr-7-a1b2c3d4 --stat",
    "git show 1a2b3c4:src/app/service.ts | sed -n 25,70p; git show 1a2b3c4:src/app/a.ts | head -40",
    'git grep -n "OrderService\\|^import \\|loadItems(" 1a2b3c4 -- src/app/service.ts | head -60',
    "git log --oneline -5 2>/dev/null",
    "git show HEAD@{1} --stat",
    "git branch --show-current",
    "git log -p -- src/app/x.ts | grep -n -C 3 foo | wc -l",
    "git log -p | grep -n -e foo -e bar",
    "git log --format=%H -n 3 --since=2.weeks",
  ])
    assert.equal(reviewBashProblem(c), null, c);
});

test("review bash guard: escapes are blocked", () => {
  for (const c of [
    "git diff --no-index /dev/null /Users/x/.env",
    "git diff --no-ind a b",
    "cat /etc/passwd",
    "git -C / log",
    "git -c core.pager=sh log",
    "git log; rm -rf x",
    "git show HEAD:../../.env",
    "git log $(whoami)",
    "git log `id`",
    'git log "$HOME"',
    "git log | cat /etc/passwd",
    "git log | grep x /etc/passwd",
    "git log | sed -n '1w /tmp/x'",
    "git diff --output=/tmp/x",
    "git grep -O x",
    "git log > /tmp/x",
    "git log < /etc/passwd",
    "git branch -D main",
    "git diff {--no-index,x} a b",
    "git log ~/.ssh",
    "git log & sleep 1",
    "sed -n 1p /etc/passwd",
    "git push origin main",
    "git fetch origin",
    "FOO=1 git log",
    "git log 'unterminated",
    "git log | grep -e x /Users/x/.env",
    "git log | grep x /Users/x/.env",
    "git log | grep -l x",
    "git blame --contents=/Users/x/.env src/app/service.ts",
    "git blame --contents /Users/x/.env src/app/service.ts",
    "git log -1 --format=x --foo=~/.ssh/id_rsa",
    "git log -1 --output=out.txt",
  ])
    assert.notEqual(reviewBashProblem(c), null, c);
});

test("docs guard: only the expected insert into the expected doc", () => {
  const content = "## example-repo #7 · x\n\n| a | b |\n| --- | --- |";
  const exp = { docId: "doc1", bodyId: "node1", anchorId: "s.21", sha: sha(content), createdAt: Date.now() };
  const op = { op: "insert", target: { kind: "blocks", ids: ["s.21"] }, side: "after", source: { from: { kind: "inline", content }, as: "markdown" } };
  const good = { ref: { object: "node", id: "node1" }, engine: "prose", container: { kind: "project", id: "doc1" }, payload: { ops: [op] } };
  const U = "mcp__claude_ai_Claude_Docs__update";
  assert.equal(docsCallProblem(U, good, exp), null);
  assert.equal(docsCallProblem(U, { ...good, payload: JSON.stringify(good.payload) }, exp), null); // payload sent as a string
  assert.notEqual(docsCallProblem("mcp__claude_ai_Claude_Docs__delete", good, exp), null);
  assert.notEqual(docsCallProblem("mcp__claude_ai_Claude_Docs__batch", good, exp), null);
  assert.notEqual(docsCallProblem(U, { ...good, container: { kind: "project", id: "other" } }, exp), null);
  assert.notEqual(docsCallProblem(U, { ...good, ref: { object: "node", id: "other" } }, exp), null);
  const edited = { ...op, source: { from: { kind: "inline", content: `${content}\n추가` }, as: "markdown" } };
  assert.notEqual(docsCallProblem(U, { ...good, payload: { ops: [edited] } }, exp), null);
  assert.notEqual(docsCallProblem(U, { ...good, payload: { ops: [op, op] } }, exp), null);
  const replace = { ...op, op: "replace" };
  assert.notEqual(docsCallProblem(U, { ...good, payload: { ops: [replace] } }, exp), null);
  assert.notEqual(docsCallProblem(U, good, { ...exp, used: true }), null);
  assert.notEqual(docsCallProblem(U, good, { ...exp, createdAt: Date.now() - 11 * 60_000 }), null);
  assert.notEqual(docsCallProblem(U, good, null), null);
});

test("egress check: secrets and private terms never leave, hashes do", () => {
  // Secret-shaped strings are built at run time, so no scanner mistakes this file for a leak.
  const secret = `${["sk", "secret", "value"].join("-")}-1234567890`;
  assert.equal(egressProblem("tx 0x" + "ab".repeat(32) + " and kid 0x" + "cd".repeat(32), [secret], ["zzfakesidezz"]), null);
  assert.equal(egressProblem(`-----BEGIN ${"OPENSSH PRIVATE"} KEY-----`, [], []), "pem-private-key");
  assert.equal(egressProblem(`token ${["xoxb", "1234567890", "abcdef"].join("-")}`, [], []), "token-pattern");
  assert.equal(egressProblem(`leak ${secret} here`, [secret], []), "known-secret");
  assert.equal(egressProblem("about ZzFakeSideZz project", [], ["zzfakesidezz"]), "private-term");
});

const DIFF = [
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
].join("\n");

test("diff hunks: right-side ranges for inline comments", () => {
  const h = parseHunks(DIFF);
  assert.deepEqual(h, { "src/app/service.ts": [[10, 14]] });
  assert.equal(inHunk(h, "src/app/service.ts", 12), true);
  assert.equal(inHunk(h, "src/app/service.ts", 15), false);
  assert.equal(inHunk(h, "src/app/service.ts", undefined), false);
  assert.equal(inHunk(h, "old.md", 1), false);
});

test("repo allowlist", () => {
  assert.equal(repoAllowed("example-org/example-repo", ["example-org/*"]), true);
  assert.equal(repoAllowed("Example-Org/example-indexer", ["example-org/*"]), true);
  assert.equal(repoAllowed("example-orgx/y", ["example-org/*"]), false);
  assert.equal(repoAllowed("other-org/other-repo", ["example-org/*"]), false);
  assert.equal(repoAllowed("example-org/../x", ["example-org/*"]), false);
  assert.equal(repoAllowed("example-org/a", ["example-org/b"]), false);
});

test("parseAnswer: pr_review action", () => {
  const ok = parseAnswer('<reply>넵, 시작할게요</reply>\n<action>{"type":"pr_review","repo":"example-org/example-repo","number":"7"}</action>');
  assert.deepEqual(ok.review, { repo: "example-org/example-repo", number: 7 });
  assert.equal(ok.intent, undefined);
  const bad = parseAnswer('<reply>x</reply><action>{"type":"pr_review","repo":"https://github.com/a/b","number":1}</action>');
  assert.equal(bad.review, undefined);
  assert.ok(bad.intentError);
});

const PR = {
  title: "t",
  url: "https://github.com/example-org/example-repo/pull/7",
  author: "fake-author",
  headSha: "1a2b3c4def",
  base: "main",
  additions: 1,
  deletions: 1,
  isDraft: false,
  files: ["src/app/service.ts", "docs/adr-0002.md"],
};
const OK_STATS = { agyOk: true, agyCandidates: 3, codeReviewOk: true, truncated: false, minutes: 9 };
const verifier = (findings: unknown[]) => ({ summary_ko: "요약이에요. 둘째 문장.", summary_en: "Summary.", findings, dropped: [{ title_ko: "d", reason_ko: "r" }] }) as never;
const F = (path: string, line: number | null, severity = "major") => ({ path, line, severity, title_ko: "제목", body_en: "need to check x", why_ko: "이유", evidence: null });

test("finalize: kept findings are never dropped in code, paths normalised, fail-closed blockers", () => {
  const anchors = parseHunks(DIFF);
  const r = finalize(verifier([F("./pr/src/app/service.ts", 12, "minor"), F("src/app/service.ts", 99, "blocking"), F("src/other/elsewhere.ts", 3)]), PR, anchors, OK_STATS, "fake-owner-login");
  assert.equal(r.findings.length, 3); // a finding outside the PR still blocks an approval (goes to the body)
  assert.deepEqual(
    r.findings.map((f) => [f.severity, f.path, f.inline]),
    [
      ["blocking", "src/app/service.ts", false],
      ["major", "src/other/elsewhere.ts", false],
      ["minor", "src/app/service.ts", true],
    ],
  );
  assert.ok("event" in githubReviewPlan(r) && (githubReviewPlan(r) as { event: string }).event === "COMMENT");
  assert.equal(normalizePath("b/./pr/a/x.ts"), "x.ts");
  assert.deepEqual(r.approveBlockers, []);
  const own = finalize(verifier([]), { ...PR, author: "fake-owner-login" }, anchors, OK_STATS, "fake-owner-login");
  assert.ok(own.approveBlockers.some((b) => b.includes("내 PR")));
  const failed = finalize(verifier([]), PR, anchors, { ...OK_STATS, agyOk: false, truncated: true }, "fake-owner-login");
  assert.equal(failed.approveBlockers.length, 2);
  const draft = finalize(verifier([]), { ...PR, isDraft: true }, anchors, OK_STATS, "fake-owner-login");
  assert.ok(draft.approveBlockers.includes("draft PR"));
});

test("already-raised open points block an approval and are said in Slack", () => {
  const anchors = parseHunks(DIFF);
  const v = parseVerifierOutput(
    'prose ```json\n{"summary_ko":"머지 전에 고칠 건 없어요.","summary_en":"s","findings":[],"dropped":[{"title_ko":"열린 지적","reason_ko":"이미 달림","already_raised":"true"},{"title_ko":"n","reason_ko":"r"}]}\n```',
  );
  assert.deepEqual(v.dropped.map((x) => x.already_raised), [true, false]);
  const r = finalize(v, PR, anchors, OK_STATS, "fake-owner-login");
  assert.ok(r.approveBlockers.some((b) => b.includes("이미 달린 지적 1개")));
  assert.ok("skip" in githubReviewPlan(r));
  const s = slackSummary({ number: 7 }, r, undefined, "");
  assert.match(s, /#7 봤는데 새로 찾은 건 없고 전에 단 지적 1개가 아직 남아 있어요/);
  assert.ok(!s.includes("문제없어 보여요"));
  assert.match(renderDocSection({ repo: "example-org/example-repo", number: 7 }, r), /새 이슈 없음 · 이미 달린 지적 1개가 아직 남음/);
  // a missing findings key is an error, never a clean review
  assert.throws(() => parseVerifierOutput('{"summary_ko":"x","summary_en":"y","dropped":[]}'));
});

test("github plan: approve only when clean, line comments where possible", () => {
  const anchors = parseHunks(DIFF);
  const clean = finalize(verifier([]), PR, anchors, OK_STATS, "fake-owner-login");
  const p1 = githubReviewPlan(clean, "https://claude.ai/artifact/doc");
  assert.ok("event" in p1 && p1.event === "APPROVE" && p1.body.includes("Full write-up"));
  const blocked = finalize(verifier([]), PR, anchors, { ...OK_STATS, codeReviewOk: false }, "fake-owner-login");
  assert.ok("skip" in githubReviewPlan(blocked));
  const issues = finalize(verifier([F("src/app/service.ts", 12), F("src/app/service.ts", 99, "blocking")]), PR, anchors, OK_STATS, "fake-owner-login");
  const p2 = githubReviewPlan(issues);
  assert.ok("event" in p2 && p2.event === "COMMENT");
  if ("event" in p2) {
    assert.equal(p2.comments.length, 1);
    assert.deepEqual({ path: p2.comments[0].path, line: p2.comments[0].line, side: p2.comments[0].side }, { path: "src/app/service.ts", line: 12, side: "RIGHT" });
    assert.ok(p2.body.includes("**Blocking:**") && p2.body.includes("src/app/service.ts:99"));
  }
});

test("write-ups: doc table and Slack summary say what happened, not more", () => {
  const anchors = parseHunks(DIFF);
  const r: ReviewResult = finalize(verifier([F("src/app/service.ts", 12)]), PR, anchors, OK_STATS, "fake-owner-login");
  const doc = renderDocSection({ repo: "example-org/example-repo", number: 7 }, r);
  assert.ok(doc.startsWith("## example-repo #7"));
  assert.ok(doc.includes("| 고쳐야 함 | [src/app/service.ts:12](https://github.com/example-org/example-repo/blob/1a2b3c4def/src/app/service.ts#L12)"));
  assert.ok(doc.includes("<details><summary>걸러낸 지적 1개</summary>"));
  assert.ok(!/gemini|code-review|opus/i.test(doc)); // the write-up is one review, not a list of tools
  const s = slackSummary({ number: 7 }, r, "https://claude.ai/artifact/doc", "TAIL");
  assert.ok(s.startsWith("#7 봤는데 실질적인 이슈 1개 있어요\n1) ") && s.includes("리뷰 페이지 https://claude.ai/artifact/doc") && s.endsWith("\nTAIL"), s);
  assert.ok(!s.includes("승인했어요"));
});

test("diagram steps: stray Chinese characters or too few steps mean no diagram", async () => {
  const { cleanFlow } = await import("../src/review-guard.ts");
  assert.deepEqual(cleanFlow([" 두 요청이 동시에 도착 ", "둘 다 재고 확인 통과", ""]), ["두 요청이 동시에 도착", "둘 다 재고 확인 통과"]);
  assert.equal(cleanFlow(["결제 확認 실패", "주문 취소"]), undefined);
  assert.equal(cleanFlow(["한 단계"]), undefined);
  assert.equal(cleanFlow(null), undefined);
});

test("compactDeletions: deleted files become one line each, other changes stay", async () => {
  const { compactDeletions } = await import("../src/review.ts");
  const d = [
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
  ].join("\n");
  const c = compactDeletions(d);
  assert.match(c, /\[deleted file: examples\/a\.ts, 3 lines removed — content omitted\]/);
  assert.ok(!c.includes("-y"));
  assert.ok(c.includes("+new") && c.includes("-old"));
});

test("router: parse route + ack, fall back to deep", async () => {
  const { parseRoute } = await import("../src/route.ts");
  assert.deepEqual(parseRoute('{"route":"quick","ack":"넵, 바로 볼게요!"}'), { route: "quick", ack: "넵, 바로 볼게요!" });
  assert.deepEqual(parseRoute('sure: {"route":"deep","ack":"  코드 보고   정리할게요 "}'), { route: "deep", ack: "코드 보고 정리할게요" });
  assert.deepEqual(parseRoute("nonsense"), { route: "deep", ack: "" });
  const { stripMentions } = await import("../src/core.ts");
  assert.equal(stripMentions("<@U0FAKEUSER1|Alex> <https://x/pull/7|pull/7> 다시 돌려"), "<https://x/pull/7|pull/7> 다시 돌려");
});

test("review knowledge: per PR, per commit, with GitHub state", async () => {
  const { renderReviewKnowledge } = await import("../src/review-knowledge.ts");
  const anchors = parseHunks(DIFF);
  const r1 = { ...finalize(verifier([F("src/app/service.ts", 12)]), PR, anchors, OK_STATS, "fake-owner-login"), reviewedAt: 1 };
  const r2 = { ...finalize(verifier([]), { ...PR, headSha: "bbbbbbb" }, anchors, OK_STATS, "fake-owner-login"), reviewedAt: 2, resolved: [{ titleKo: "제목", howKo: "고침" }] };
  const job = (id: string, status: string, result: unknown) => ({ id, repo: "example-org/example-repo", number: 7, requester: "u", channel: "c", threadTs: "t", createdAt: 0, status, attempts: 1, result }) as never;
  const md = renderReviewKnowledge([job("a", "posted", r1), job("b", "awaiting_approval", r2)]);
  assert.match(md, /## example-repo#7 — t/);
  assert.ok(md.indexOf("커밋 bbbbbbb") < md.indexOf("커밋 1a2b3c4")); // newest first
  assert.match(md, /\[고쳐짐\] 제목 — 고침/);
  assert.match(md, /GitHub 게시는 Alex 확인\(✅\) 대기/); // the test data root's principal
});

test("agy is optional: without it the review runs on Claude alone and may still be approved", async () => {
  const { binAvailable } = await import("../src/review.ts");
  const fs = await import("node:fs");
  const os = await import("node:os");
  const path = await import("node:path");
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "acs bin "));
  const bin = path.join(dir, "fake-agy");
  fs.writeFileSync(bin, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
  fs.writeFileSync(path.join(dir, "not-executable"), "x", { mode: 0o644 });
  assert.equal(binAvailable(bin), true, "an absolute path");
  assert.equal(binAvailable("fake-agy", { PATH: `/nonexistent${path.delimiter}${dir}` }), true, "a bare name through PATH");
  assert.equal(binAvailable("fake-agy", { PATH: "/nonexistent" }), false);
  assert.equal(binAvailable(path.join(dir, "not-executable")), false);
  assert.equal(binAvailable(path.join(dir, "missing")), false);
  assert.equal(binAvailable(""), false);
  const anchors = parseHunks(DIFF);
  const claudeOnly = finalize(verifier([]), PR, anchors, { ...OK_STATS, agyOk: false, agySkipped: true, agyCandidates: 0 }, "fake-owner-login");
  assert.deepEqual(claudeOnly.approveBlockers, [], "not installed is not failed");
  assert.ok("event" in githubReviewPlan(claudeOnly) && (githubReviewPlan(claudeOnly) as { event: string }).event === "APPROVE");
  const failed = finalize(verifier([]), PR, anchors, { ...OK_STATS, agyOk: false }, "fake-owner-login");
  assert.ok(failed.approveBlockers.some((b) => b.includes("gemini")), "an installed agy that failed still blocks");
});
