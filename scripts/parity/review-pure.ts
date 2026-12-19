/**
 * Agent E (PR review): vectors for the pure review functions — review-guard.ts (parseHunks, inHunk, cleanFlow,
 * repoAllowed), review.ts (extractJson, parseVerifierOutput, normalizePath, compactDeletions, finalize,
 * githubReviewPlan, renderDocSection, enqueueReview), review-worker.ts slackSummary, review-knowledge.ts
 * renderReviewKnowledge (under several TZs), site-publish.ts (goodFlow, siteEntries, siteLink).
 * Public only (fixture principal, invented data). Restores TZ, Date.now and the scratch reviews.json it writes.
 */
import fs from "node:fs";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";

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

/** A verifier answer as the model would write it. */
function answer(findings: unknown[], extra: Record<string, unknown> = {}): string {
  return JSON.stringify({ summary_ko: "머지 전에 고칠 게 있어요. 둘째 문장.", summary_en: "Two things to fix.", findings, dropped: [{ title_ko: "d", reason_ko: "r" }], ...extra });
}
const F = (p: string, line: unknown, severity = "major", more: Record<string, unknown> = {}) => ({
  path: p,
  line,
  severity,
  title_ko: `제목 ${p}`,
  body_en: `need to check ${p}`,
  why_ko: "이유예요.",
  evidence: null,
  ...more,
});

export default async function reviewPure(v: ParityContext): Promise<void> {
  if (v.mode !== "public") return;
  const G = await import("../../src/review-guard.ts");
  const R = await import("../../src/review.ts");
  const W = await import("../../src/review-worker.ts");
  const K = await import("../../src/review-knowledge.ts");
  const S = await import("../../src/site-publish.ts");
  const { loadConfig } = await import("../../src/config.ts");
  const add = (fn: string, input: Json, output: Json) => v.add("review-pure", fn, input, output);
  const J = (x: unknown): Json => (x === undefined ? null : (JSON.parse(JSON.stringify(x)) as Json));

  // ---------------------------------------------------------------- review-guard.ts
  const diffs = [
    DIFF,
    "diff --git a/x b/x\r\n--- a/x\r\n+++ b/x\r\n@@ -1,2 +1,3 @@\r\n a\r\n+b\r\n a\r\n",
    "@@ -1 +1 @@\n+orphan hunk before any file\n+++ b/a.ts\n@@ -5 +7 @@\n-x\n+y\n@@ -9,0 +12,0 @@\n@@ -20,1 +30,2 @@ ctx\n",
    "--- /dev/null\n+++ b/new.ts\n@@ -0,0 +1,4 @@\n+a\n+b\n+c\n+d\n+++ b/dir with space/f.ts\t\n@@ -1 +1,2 @@\n+++ b/b/nested.ts\n@@ -3,4 +3,6 @@\n",
    "+++ b/a.ts\n@@ -1 +1,2 @@\n+++ b/123\n@@ -1 +1 @@\n+++ b/a.ts\n@@ -50 +60,3 @@\n",
    "@@ -1,2 +1,3 @@ no file\n+++ \n@@ -1 +1 @@\n",
    "",
  ];
  for (const d of diffs) add("parseHunks", { diff: d }, J(G.parseHunks(d)));
  const anchors = G.parseHunks(DIFF);
  for (const [file, line] of [["src/app/service.ts", 12], ["src/app/service.ts", 10], ["src/app/service.ts", 14], ["src/app/service.ts", 15], ["src/app/service.ts", 0], ["src/app/service.ts", null], ["old.md", 1], ["missing.ts", 3]] as [string, number | null][])
    add("inHunk", { diff: DIFF, file, line }, G.inHunk(anchors, file, line ?? undefined));
  const flows: (string[] | null)[] = [
    null,
    [],
    ["one"],
    ["a", "b"],
    [" a ", "", " b ", "c"],
    ["1", "2", "3", "4", "5", "6", "7"],
    ["결제 확認 실패", "주문 취소"],
    ["\ud638\ud658 \uf900 \ubb38\uc790", "둘째"],
    ["경계 㐀", "b"],
    ["경계 鿿", "b"],
    ["밖 ㏿", "밖 ﬀ"],
    ["", " "],
    ["a", ""],
  ];
  for (const f of flows) {
    add("cleanFlow", { steps: f }, J(G.cleanFlow(f)));
    add("goodFlow", { steps: f }, S.goodFlow(f ?? undefined));
  }
  const repos: [string, string[]][] = [
    ["example-org/example-repo", ["example-org/*"]],
    ["Example-Org/example-indexer", ["example-org/*"]],
    ["example-orgx/y", ["example-org/*"]],
    ["other-org/other-repo", ["example-org/*"]],
    ["example-org/../x", ["example-org/*"]],
    ["example-org/a", ["example-org/b"]],
    ["example-org/b", ["EXAMPLE-ORG/B"]],
    ["example-org/a.b_c-d", ["other/*", "example-org/a.b_c-d"]],
    ["example-org/a b", ["example-org/*"]],
    ["example-org", ["example-org/*"]],
    ["a/b/c", ["a/*"]],
    ["a/b", []],
    ["a/b", ["*"]],
    ["a/b", ["a/"]],
  ];
  for (const [slug, patterns] of repos) add("repoAllowed", { slug, patterns }, G.repoAllowed(slug, patterns));

  // ---------------------------------------------------------------- review.ts pure parts
  for (const p of ["`./pr/a.ts`", "b/./pr/a/x.ts", " pr/src/x ", "./a/b/c", "pr", "pr/", "c/d", "``", "`a`b`", "././x", "a/a/a/x", "prx/y", "./", ""])
    add("normalizePath", { p }, R.normalizePath(p));

  const texts = [
    'prose ```json\n{"a":1}\n``` tail',
    '```\n{"a":[1,2]}\n```',
    "no json here",
    '{"a":1} and {"b":2}',
    "}{",
    '```json\n{"x":"```"}\n```',
    '{"nested":{"a":"}"}}',
    '```json {"a":1}```',
    'x {"a":1} ```json\nnope\n```',
    '  {"k": "값", "n": 1e2}  ',
    '{"bad": tru}',
    "{}",
  ];
  for (const s of texts) add("extractJson", { s }, v.attempt(() => J(R.extractJson(s))));

  const verifierTexts = [
    answer([F("./pr/src/app/service.ts", 12, "minor", { flow_ko: ["a", "b", "c"], fix_ko: "고쳐요", evidence: "src/app/service.ts:12", extra_key: 1 })], { resolved: [{ title_ko: "전 지적", how_ko: "고침" }], extra_top: true }),
    '{"summary_ko":"x","summary_en":"y","dropped":[]}',
    '{"summary_ko":"x","summary_en":"y","findings":{}}',
    answer([F("a.ts", "12"), F("b.ts", "12.5"), F("c.ts", 0), F("d.ts", -1), F("e.ts", "abc"), F("f.ts", null), F("g.ts", true), F("h.ts", [3]), F("i.ts", ""), F("j.ts", 1e400)]),
    answer([F("a.ts", 9007199254740993), F("b.ts", 3.0), F("c.ts", "0x10"), F("d.ts", " 7 ")]),
    answer([F("a.ts", 1, "critical"), { path: "b.ts", title_ko: "t", body_en: "b", why_ko: "w" }]),
    answer([{ ...F("a.ts", 1), title_ko: 5, evidence: 3, flow_ko: ["a", 1], fix_ko: null }]),
    JSON.stringify({ summary_ko: "x", summary_en: "y", findings: [], dropped: null }),
    JSON.stringify({ summary_ko: "x", summary_en: "y", findings: [] }),
    JSON.stringify({
      summary_ko: "x",
      summary_en: "y",
      findings: [],
      dropped: [
        { title_ko: "a", reason_ko: "r", already_raised: true },
        { title_ko: "b", reason_ko: "r", already_raised: "true" },
        { title_ko: "c", reason_ko: "r", already_raised: "TRUE" },
        { title_ko: "d", reason_ko: "r", already_raised: 1 },
        { title_ko: "e", reason_ko: "r", already_raised: false },
        { title_ko: "f", reason_ko: "r" },
        { title_ko: "g", reason_ko: "r", already_raised: null },
      ],
    }),
    JSON.stringify({ summary_ko: "x", summary_en: "y", findings: [], dropped: [{ title_ko: "a" }, "s"], resolved: [{ title_ko: "t" }] }),
    JSON.stringify({ summary_en: 1, findings: [3], resolved: "x" }),
    "[]",
    "not json",
    '```json\n{"summary_ko":"머지 전에 고칠 건 없어요.","summary_en":"s","findings":[],"dropped":[{"title_ko":"열린 지적","reason_ko":"이미 달림","already_raised":"true"}]}\n```',
  ];
  for (const text of verifierTexts) add("parseVerifierOutput", { text }, v.attempt(() => J(R.parseVerifierOutput(text))));

  const compact = [
    [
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
    ].join("\n"),
    "diff --git a/img.png b/img.png\ndeleted file mode 100644\nindex 1..0\nBinary files a/img.png and /dev/null differ\n",
    "leading text\ndiff --git a/x b/x\ndeleted file mode 100644\n--- a/x\n+++ /dev/null\n@@ -1 +0,0 @@\n--- not a header\n-only\n",
    "diff --git a/a b/a\r\ndeleted file mode 100644\r\n--- a/a\r\n+++ /dev/null\r\n-1\r\n-2\r\n",
    "diff --git a/k b/k\nnew file mode 100644\n--- /dev/null\n+++ b/k\n+deleted file mode \n",
    "",
  ];
  for (const d of compact) add("compactDeletions", { diff: d }, R.compactDeletions(d));

  // finalize: through the schema, like stage C; reviewedAt = Date.now() (fixed).
  const stats = [
    OK_STATS,
    { ...OK_STATS, agyOk: false },
    { ...OK_STATS, agyOk: false, agySkipped: true, agyCandidates: 0 },
    { ...OK_STATS, codeReviewOk: false, truncated: true },
  ];
  const finals: { name: string; text: string; pr: typeof PR & { isDraft: boolean }; stats: (typeof stats)[number]; login: string }[] = [
    {
      name: "mixed",
      text: answer([
        F("./pr/src/app/service.ts", 12, "minor", { flow_ko: [" 요청 ", "재고 통과", "음수 재고"], fix_ko: "잠금을 걸어요" }),
        F("src/app/service.ts", 99, "blocking", { flow_ko: ["하나"] }),
        F("`b/src/other/elsewhere.ts`", 3, "major", { flow_ko: ["확認", "b"] }),
        F("a/src/app/service.ts", null, "blocking"),
        F("src/app/service.ts", "11", "major"),
      ]),
      pr: PR,
      stats: OK_STATS,
      login: "fake-owner-login",
    },
    { name: "clean", text: answer([]), pr: PR, stats: OK_STATS, login: "fake-owner-login" },
    { name: "own", text: answer([]), pr: { ...PR, author: "Fake-Owner-Login" }, stats: OK_STATS, login: "fake-owner-login" },
    { name: "noLogin", text: answer([]), pr: { ...PR, author: "" }, stats: OK_STATS, login: "" },
    { name: "draft+failures", text: answer([]), pr: { ...PR, isDraft: true }, stats: stats[3], login: "x" },
    { name: "agyFailed", text: answer([]), pr: PR, stats: stats[1], login: "x" },
    { name: "agySkipped", text: answer([]), pr: PR, stats: stats[2], login: "x" },
    {
      name: "openRaised",
      text: JSON.stringify({ summary_ko: "머지 전에 고칠 건 없어요.", summary_en: "s", findings: [], dropped: [{ title_ko: "열린", reason_ko: "이미", already_raised: true }, { title_ko: "열린2", reason_ko: "이미", already_raised: "true" }, { title_ko: "n", reason_ko: "r" }] }),
      pr: PR,
      stats: OK_STATS,
      login: "x",
    },
    {
      name: "resolved",
      text: answer([F("src/app/service.ts", 13)], { resolved: [{ title_ko: "전 지적 1", how_ko: "고침" }, { title_ko: "전 지적 2", how_ko: "없앰" }, { title_ko: "전 지적 3", how_ko: "옮김" }] }),
      pr: PR,
      stats: OK_STATS,
      login: "x",
    },
  ];
  const results: Record<string, import("../../src/review.ts").ReviewResult> = {};
  for (const f of finals) {
    const r = R.finalize(R.parseVerifierOutput(f.text), f.pr, G.parseHunks(DIFF), f.stats, f.login);
    results[f.name] = r;
    add("finalize", { name: f.name, text: f.text, pr: f.pr, diff: DIFF, stats: f.stats, login: f.login, now: v.now }, J(r));
  }
  // Results the write-ups see (as stored: plain JSON).
  const many = R.finalize(
    R.parseVerifierOutput(answer(Array.from({ length: 7 }, (_, i) => F(`src/m${i}.ts`, i % 3 === 0 ? null : 10 + i, ["minor", "major", "blocking"][i % 3], { title_ko: `이슈 ${i}.`, why_ko: `줄|바꿈\n 있음 ${i}` })))),
    PR,
    G.parseHunks(DIFF),
    OK_STATS,
    "x",
  );
  results.many = many;
  results.piped = {
    ...results.mixed,
    pr: { ...PR, title: "a | b\n  c", additions: 120, deletions: 3 },
    summaryKo: "  요약 앞뒤 공백.  ",
    dropped: Array.from({ length: 31 }, (_, i) => ({ titleKo: `걸러냄 | ${i}`, reasonKo: `이유\n${i}`, ...(i % 4 === 0 ? { alreadyRaised: true } : i % 4 === 1 ? { alreadyRaised: false } : {}) })),
  };
  results.blockersOnly = { ...results.clean, approveBlockers: ["diff가 커서 일부만 봄", "draft PR"], dropped: [] };
  results.cleanApprove = { ...results.clean, dropped: [] };

  for (const [name, r] of Object.entries(results))
    for (const docUrl of [undefined, "", "https://claude.ai/artifact/DOC"]) add("githubReviewPlan", { name, r: J(r), docUrl: docUrl ?? null }, J(R.githubReviewPlan(r, docUrl)));
  const jobs: { repo: string; number: number }[] = [{ repo: "example-org/example-repo", number: 7 }, { repo: "noslash", number: 3 }, { repo: "a/b/c", number: 0 }];
  for (const [name, r] of Object.entries(results)) for (const job of jobs) add("renderDocSection", { name, job, r: J(r) }, R.renderDocSection(job, r));
  const summaries: { name: string; summaryKo?: string; docUrl?: string; tail: string }[] = [
    { name: "mixed", docUrl: "https://claude.ai/artifact/DOC", tail: "TAIL" },
    { name: "many", tail: "" },
    { name: "many", docUrl: "https://p", tail: "끝" },
    { name: "cleanApprove", summaryKo: "변경이 작아요. 고칠 건 없어요! 테스트도 있어요.", tail: "" },
    { name: "cleanApprove", summaryKo: "고칠 건 없어요. 문제 없어요.", tail: "x" },
    { name: "cleanApprove", summaryKo: "이슈가 없어요.변경은 작아요.", tail: "" },
    { name: "openRaised", tail: "" },
    { name: "resolved", docUrl: "", tail: "T" },
    { name: "blockersOnly", summaryKo: "a".repeat(400), tail: "" },
  ];
  for (const s of summaries) {
    const r = { ...results[s.name], ...(s.summaryKo !== undefined ? { summaryKo: s.summaryKo } : {}) };
    add("slackSummary", { number: 7, r: J(r), docUrl: s.docUrl ?? null, tail: s.tail }, W.slackSummary({ number: 7 }, r, s.docUrl, s.tail));
  }

  // ---------------------------------------------------------------- review-knowledge.ts (local time: several TZs)
  type Job = import("../../src/review.ts").ReviewJob;
  const job = (id: string, repo: string, number: number, status: string, result: unknown, more: Partial<Job> = {}): Job =>
    ({ repo, number, requester: "U0FAKEUSER1", channel: "C0FAKECHAN1", threadTs: "1700000000.000100", id, createdAt: 1700000000000, status, attempts: 1, ...(result ? { result } : {}), ...more }) as Job;
  const at = (r: object, reviewedAt: number, headSha?: string) => ({ ...r, reviewedAt, ...(headSha ? { pr: { ...(r as { pr: object }).pr, headSha } } : {}) });
  const kjobs: Job[] = [
    job("a", "example-org/example-repo", 7, "posted", at(results.mixed, 1700000000000), { githubUrl: "https://github.com/example-org/example-repo/pull/7#pullrequestreview-1" }),
    job("b", "example-org/example-repo", 7, "awaiting_approval", at(results.resolved, 1700003600000, "bbbbbbbcccc")),
    job("c", "example-org/example-repo", 7, "rejected", at(results.clean, 1700003600000, "bbbbbbbcccc")),
    job("d", "Example-Org/Example-Repo", 7, "expired", at(results.clean, 1700000500000)),
    job("e", "example-org/other", 1, "not_posted", at(results.blockersOnly, 1699990000000), { note: "승인하지 않아요: diff가 커서 일부만 봄" }),
    job("f", "example-org/other", 1, "failed", at(results.clean, 1699990000001)),
    job("g", "example-org/other", 1, "posted", at(results.clean, 1699990000002)),
    job("h", "example-org/queued", 2, "queued", undefined),
    ...Array.from({ length: 6 }, (_, i) => job(`m${i}`, "example-org/many", 9, i % 2 ? "posting" : "not_posted", at(results.many, 1699900000000 + i * 60_000, `sha${i}xxxx`), i === 3 ? { note: "같은 커밋 리뷰 있음 (#x)" } : {})),
    job("dup", "example-org/many", 9, "posted", at(results.many, 1699900000000 + 5 * 60_000, "sha5xxxx")),
    ...Array.from({ length: 21 }, (_, i) => job(`p${i}`, `example-org/r${i}`, i + 100, "posted", at(results.cleanApprove, 1600000000000 + i * 86_400_000))),
  ];
  const kcases: Job[][] = [kjobs.slice(0, 8), kjobs.slice(8, 15), kjobs, []];
  try {
    for (const tz of ["UTC", "Asia/Seoul", "America/Los_Angeles"]) {
      process.env.TZ = tz;
      for (const js of kcases) add("renderReviewKnowledge", { tz, jobs: J(js) }, K.renderReviewKnowledge(js));
    }
  } finally {
    process.env.TZ = "UTC";
  }

  // ---------------------------------------------------------------- site-publish.ts siteEntries / siteLink (scratch store)
  const store = path.join(v.stateDir, "reviews.json");
  const siteJobs: Job[] = [
    job("s1", "example-org/example-repo", 7, "awaiting_approval", at(results.mixed, 10)),
    job("s2", "Example-Org/example-repo", 7, "not_posted", at(results.clean, 20)),
    job("s3", "example-org/example-repo", 7, "posted", at(results.clean, 20), { githubUrl: "https://g/1" }),
    job("s4", "example-org/example-repo", 7, "failed", at(results.clean, 30)),
    job("s5", "example-org/b", 1, "rejected", at(results.clean, 40)),
    job("s6", "example-org/c", 2, "queued", at(results.clean, 50)),
    job("s7", "example-org/d", 3, "expired", at(results.clean, 5)),
    job("s8", "example-org/e", 4, "posting", at(results.clean, 60)),
    job("s9", "example-org/f", 5, "running", undefined),
    job("s10", "example-org/d", 3, "posted", at(results.clean, 5)),
  ];
  try {
    fs.writeFileSync(store, JSON.stringify({ jobs: siteJobs }, null, 2));
    for (const limit of [30, 2]) add("siteEntries", { jobs: J(siteJobs), limit }, J(S.siteEntries(limit)));
  } finally {
    fs.rmSync(store, { force: true });
  }
  const cfg = loadConfig();
  for (const site of [undefined, { slug: "slug", url: "https://claude.ai/artifact/SITE" }])
    for (const [repo, n] of [["example-org/Example_Repo", 7], ["noslash", 2]] as [string, number][])
      add("siteLink", { site: site ?? null, repo, number: n }, J(S.siteLink({ ...cfg, review: { ...cfg.review, site } }, repo, n)));

  // ---------------------------------------------------------------- review.ts enqueueReview (a scripted sequence)
  type Op = { req: { repo: string; number: number; requester?: string; request?: string; force?: boolean }; review?: Record<string, unknown>; now?: number; setStatus?: [number, string] };
  const ops: Op[] = [
    { req: { repo: "example-org/example-repo", number: 1 }, review: { enabled: false } },
    { req: { repo: "other-org/other-repo", number: 1 } },
    { req: { repo: "other-org/other-repo", number: 1 }, review: { repos: ["a/*", "b/x"] } },
    { req: { repo: "other-org/other-repo", number: 1 }, review: { repos: [] } },
    { req: { repo: "https://github.com/a/b", number: 1 } },
    { req: { repo: "example-org/example-repo", number: 2, request: "보안 위주로", force: true } },
    { req: { repo: "Example-Org/Example-Repo", number: 2 } },
    { req: { repo: "example-org/example-repo", number: 3 } },
    { req: { repo: "example-org/example-repo", number: 4 }, review: { maxQueue: 2 } },
    { req: { repo: "example-org/example-repo", number: 2 }, setStatus: [0, "posted"] },
    { req: { repo: "example-org/example-repo", number: 2 }, setStatus: [2, "failed"], review: { maxRunsPerPrPerDay: 2 } },
    { req: { repo: "example-org/example-repo", number: 2 }, now: v.now + 24 * 3600_000 + 1, review: { maxRunsPerPrPerDay: 2 } },
  ];
  try {
    fs.rmSync(store, { force: true });
    for (const op of ops) {
      if (op.setStatus) {
        const [i, status] = op.setStatus;
        R.reviewStore.update((s) => void (s.jobs[i].status = status as never));
      }
      v.setNow(op.now ?? v.now);
      const c = { ...cfg, review: { ...cfg.review, ...(op.review ?? {}) } };
      const req = { requester: "U0FAKECOLL1", channel: "C0FAKECHAN1", threadTs: "1700000000.000100", ...op.req };
      const r = R.enqueueReview(c as never, req);
      const stored = R.reviewStore.read().jobs.length;
      const out = r.ok ? { ok: true, job: J({ ...r.job, id: "<id>" }), stored } : { ok: false, reason: r.reason, stored };
      add("enqueueReview", { op: J(op), req }, out as unknown as Json);
    }
  } finally {
    v.setNow(v.now);
    fs.rmSync(store, { force: true });
  }
}
