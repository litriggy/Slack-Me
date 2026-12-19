// The review worker under shadow (wave 2, as the Swift bot: review H1 + M8). Shadow never adds the legacy Docs write-up,
// never claims or finishes the live bot's review records (a ✅ / ❌ on them is only logged, once), runs only the jobs it
// queued itself and ends each with a terminal status; a live worker never runs or posts a job queued in shadow.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { pathToFileURL } from "node:url";
import type { Config } from "../src/config.ts";
import type { ReviewJob, ReviewResult } from "../src/review.ts";

const STATE = fs.mkdtempSync(path.join(os.tmpdir(), "acs-shadow-review-"));
process.env.SLACKME_TEST_STATE_DIR = STATE;
process.env.PRIVATE_TERMS = "zzfakesidezz";
const { loadConfig } = await import("../src/config.ts");
const R = await import("../src/review.ts");
const W = await import("../src/review-worker.ts");
const { ACTIVITY_FILE } = await import("../src/activity.ts");

const OWNER = "U0FAKEOWNER";
const cfg = loadConfig();
cfg.review.doc = { id: "doc", bodyId: "node", anchorId: "a.1", url: "https://claude.ai/artifact/DOC" };
cfg.review.site = undefined; // the legacy Docs write-up path
cfg.review.autoApprove = false;
cfg.review.ownerAutoPost = false;

const result = (findings: number): ReviewResult => ({
  pr: { title: "t", url: "u", author: "fake-author", headSha: `sha${Math.random()}`, base: "main", additions: 1, deletions: 1, isDraft: false, files: ["src/app/service.ts"] },
  summaryKo: "요약이에요.",
  summaryEn: "Summary.",
  findings: Array.from({ length: findings }, (_, i) => ({
    path: "src/app/service.ts",
    line: 10 + i,
    severity: "major" as const,
    titleKo: `이슈 ${i}`,
    bodyEn: "need to check",
    whyKo: "이유",
    inline: true,
  })),
  dropped: [],
  approveBlockers: [],
  stats: { agyOk: true, agyCandidates: 1, codeReviewOk: true, truncated: false, minutes: 1 },
  reviewedAt: Date.now() + Math.random(),
});

let slackTs = 0;
/** Worker deps as poll.ts builds them: in shadow, post() writes state/shadow.log and returns no ts. */
function deps(o: { shadow: boolean; findings?: number; reactions?: { name: string; users: string[] }[]; cfg?: Config }) {
  const posts: string[] = [];
  const docs: string[] = [];
  const gh: string[] = [];
  const d = {
    shadow: o.shadow,
    cfg: o.cfg ?? cfg,
    ownerId: OWNER,
    post: async (_c: string, _t: string, text: string) => {
      posts.push(text);
      return o.shadow ? undefined : `1700000000.${String(++slackTs).padStart(6, "0")}`;
    },
    getReactions: async () => o.reactions ?? [],
    impl: {
      runReview: async () => result(o.findings ?? 2),
      addToReviewDoc: async (_doc: unknown, md: string) => (docs.push(md), true),
      postGithubReview: async (job: Pick<ReviewJob, "number">) => {
        gh.push(String(job.number));
        return { url: "https://github.com/example-org/example-repo/pull/1#pullrequestreview-1", event: "COMMENT" };
      },
      publishSite: async () => "https://claude.ai/artifact/SITE",
      shareableLink: () => undefined,
    },
  };
  return { d, posts, docs, gh };
}
const req = (n: number, requester = "U0FAKECOLL1") => ({ repo: "example-org/example-repo", number: n, requester, channel: "C0FAKECHAN1", threadTs: "1.1" });
const reviewLines = (n: number) =>
  fs.existsSync(ACTIVITY_FILE)
    ? fs.readFileSync(ACTIVITY_FILE, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((e) => e.kind === "review" && e.number === n)
    : [];
async function withLogs<T>(fn: () => Promise<T>): Promise<string[]> {
  const logs: string[] = [];
  const orig = console.log;
  console.log = (...a: unknown[]) => void logs.push(a.map(String).join(" "));
  try {
    await fn();
  } finally {
    console.log = orig;
  }
  return logs;
}

test("enqueue in shadow marks the job; a live enqueue adds no such field", () => {
  const s = R.enqueueReview(cfg, req(101), true);
  assert.ok(s.ok);
  assert.equal(s.job.shadow, true);
  assert.equal(R.getJob(s.job.id)?.shadow, true, "stored");
  const l = R.enqueueReview(cfg, req(102));
  assert.ok(l.ok);
  assert.ok(!("shadow" in l.job) && !("shadow" in R.getJob(l.job.id)!), "live records are as before");
  for (const id of [s.job.id, l.job.id]) R.updateJob(id, (j) => void (j.status = "not_posted"));
});

test("shadow: the legacy Docs write-up is never added; the review ends not_posted (no approval request went out)", async () => {
  const s = deps({ shadow: true });
  const q = R.enqueueReview(cfg, req(110), true);
  assert.ok(q.ok);
  const logs = await withLogs(() => W.processJob(s.d, q.job.id));
  assert.equal(s.docs.length, 0, "no `claude -p` against the shared doc");
  assert.ok(logs.some((l) => l.includes(`[review] shadow 모드라 문서에 추가하지 않음 (${q.job.id})`)), logs.join("\n"));
  const j = R.getJob(q.job.id)!;
  assert.equal(j.docAdded, undefined);
  assert.equal(j.status, "not_posted");
  assert.equal(j.note, "shadow 모드라 승인 요청을 보내지 않음");
  assert.ok(j.finishedAt);
  assert.equal(s.posts.length, 1, "the summary went to post() (shadow.log)");
  assert.doesNotMatch(s.posts[0], /리뷰 페이지/, "no link to a write-up that was not written");
  assert.equal(s.gh.length, 0);

  // live control: the write-up is added
  const l = deps({ shadow: false });
  const q2 = R.enqueueReview(cfg, req(111));
  assert.ok(q2.ok);
  await W.processJob(l.d, q2.job.id);
  assert.equal(l.docs.length, 1);
  assert.equal(R.getJob(q2.job.id)!.status, "awaiting_approval");
});

test("shadow auto-review (ownerAutoPost, the owner's own request): nothing reaches GitHub and it ends not_posted", async () => {
  const auto = { ...cfg, review: { ...cfg.review, ownerAutoPost: true } };
  const s = deps({ shadow: true, cfg: auto });
  const q = R.enqueueReview(auto, req(120, OWNER), true);
  assert.ok(q.ok);
  await W.processJob(s.d, q.job.id);
  assert.equal(s.gh.length, 0);
  const j = R.getJob(q.job.id)!;
  assert.equal(j.status, "not_posted", "terminal: never queued again, never posted after the switch");
  assert.equal(j.note, "shadow 모드라 GitHub에 올리지 않음");
  assert.ok(j.finishedAt);
});

test("shadow never claims or finishes a live review: ✅, ❌, expiry and autoApprove are only logged, once", async () => {
  const live = deps({ shadow: false });
  const clean = deps({ shadow: false, findings: 0 }); // an APPROVE plan: what autoApprove would post unasked
  const waiting: ReviewJob[] = [];
  for (const [n, l] of [[130, live], [131, live], [132, clean]] as const) {
    const q = R.enqueueReview(cfg, req(n));
    assert.ok(q.ok);
    await W.processJob(l.d, q.job.id);
    waiting.push(R.getJob(q.job.id)!);
    assert.equal(waiting.at(-1)!.status, "awaiting_approval");
  }
  const [a, b, c] = waiting;
  R.updateJob(c.id, (j) => void (j.approvalAt = Date.now() - 365 * 86400_000)); // and long past its deadline
  const OK = [{ name: "white_check_mark", users: [OWNER] }];
  const NO = [{ name: "x", users: [OWNER] }];
  const s = deps({ shadow: true, cfg: { ...cfg, review: { ...cfg.review, autoApprove: true } } });
  const reactions: Record<string, { name: string; users: string[] }[]> = { [a.approvalMsgTs!]: OK, [b.approvalMsgTs!]: NO, [c.approvalMsgTs!]: [] };
  const d = { ...s.d, getReactions: async (_c: string, ts: string) => reactions[ts] ?? [] };
  const logs = await withLogs(async () => {
    await W.checkReviewApprovals(d);
    await W.checkReviewApprovals(d);
  });
  for (const j of waiting) {
    const now = R.getJob(j.id)!;
    assert.equal(now.status, "awaiting_approval", `#${j.number} untouched`);
    assert.equal(now.finishedAt, undefined);
  }
  assert.equal(s.gh.length + live.gh.length + clean.gh.length, 0, "nothing to GitHub");
  assert.equal(s.posts.length, 0, "no expiry or rejection message");
  assert.deepEqual(reviewLines(130).filter((e) => e.status === "shadow").map((e) => e.note), ["승인(✅) — GitHub 게시"]);
  assert.deepEqual(reviewLines(131).filter((e) => e.status === "shadow").map((e) => e.note), ["거절(❌)"]);
  assert.deepEqual(reviewLines(132).filter((e) => e.status === "shadow"), []);
  assert.equal(logs.filter((l) => l.includes("shadow 모드라") && l.includes("처리 안 함 (기록 그대로)")).length, 2, logs.join("\n"));

  // live control: the owner's ✅ is acted on
  await W.checkReviewApprovals({ ...live.d, getReactions: async () => OK });
  assert.equal(R.getJob(a.id)!.status, "posted");
});

test("rollback: the live TS bot never runs a job the Swift bot queued in shadow, closes it not_posted, keeps unknown fields", () => {
  // reviews.json as the Swift bot writes it: "shadow": true last on a job queued in shadow, fields TS does not know.
  const root = path.join(import.meta.dirname, "..");
  const dir = fs.mkdtempSync(path.join(STATE, "rollback-"));
  const swiftJob = (id: string, status: string, extra: object = {}) => ({
    repo: "example-org/example-repo", number: 950, requester: "U0FAKECOLL1", channel: "C0FAKECHAN1", threadTs: "1700000100.000100",
    id, createdAt: 1700000000000, status, attempts: 0, ...extra,
  });
  const unknown = { key: "k-FAKE-1", swiftOnly: { nested: [1, "two", null], flag: false } };
  const seeded = {
    jobs: [
      swiftJob("sw-queued", "queued", { ...unknown, shadow: true }),
      swiftJob("sw-running", "running", { attempts: 1, startedAt: 1700000001000, ...unknown, shadow: true }),
      swiftJob("sw-posting", "posting", { attempts: 1, ...unknown, shadow: true }),
      swiftJob("sw-done", "not_posted", { attempts: 1, note: "shadow 모드라 GitHub에 올리지 않음", finishedAt: 1700000180000, ...unknown, shadow: true }),
    ],
    swiftTop: { v: 2 },
  };
  fs.writeFileSync(path.join(dir, "reviews.json"), JSON.stringify(seeded, null, 2));
  // The live worker boots on it; right after its boot recovery (synchronous), before the loop's first look, a shadow job
  // and a live job are queued — the shadow one first, so a loop that ignored the mark would take it.
  const script = path.join(dir, "rollback-child.mjs");
  fs.writeFileSync(
    script,
    [
      `const W = await import(${JSON.stringify(pathToFileURL(path.join(root, "src", "review-worker.ts")).href)});`,
      `const R = await import(${JSON.stringify(pathToFileURL(path.join(root, "src", "review.ts")).href)});`,
      `const { loadConfig } = await import(${JSON.stringify(pathToFileURL(path.join(root, "src", "config.ts")).href)});`,
      `W.startReviewWorker({ shadow: false, cfg: loadConfig(), ownerId: "U0FAKEOWNER", post: async () => undefined,`,
      `  getReactions: async () => [], impl: { runReview: () => new Promise(() => {}) } });`,
      `const job = ${JSON.stringify(swiftJob("x", "queued"))};`,
      `R.reviewStore.update((s) => { s.jobs.unshift({ ...job, id: "sw-late", ...${JSON.stringify(unknown)}, shadow: true }); s.jobs.push({ ...job, id: "live-late" }); });`,
      "setTimeout(() => process.exit(0), 800);",
    ].join("\n"),
  );
  execFileSync(process.execPath, ["--import", "tsx", script], { cwd: root, env: { ...process.env, SLACKME_TEST_STATE_DIR: dir }, stdio: "ignore" });
  const out = JSON.parse(fs.readFileSync(path.join(dir, "reviews.json"), "utf8")) as { jobs: Record<string, unknown>[]; swiftTop?: unknown };
  const byId = Object.fromEntries(out.jobs.map((j) => [j.id as string, j]));

  assert.deepEqual(out.swiftTop, { v: 2 }, "an unknown top-level key is written back");
  for (const [i, id] of ["sw-queued", "sw-running", "sw-posting"].entries()) {
    const { status, note, finishedAt, ...rest } = byId[id];
    const { status: _s, ...seededRest } = seeded.jobs[i];
    assert.equal(status, "not_posted", `${id}: closed with Swift's terminal status`);
    assert.equal(note, "shadow 모드 중 요청이라 올리지 않음 — 다시 요청해 주세요");
    assert.equal(typeof finishedAt, "number");
    assert.deepEqual(rest, seededRest, `${id}: every other field as the Swift bot wrote it (attempts unchanged: never run)`);
  }
  assert.deepEqual(byId["sw-done"], seeded.jobs[3], "a closed shadow job is left exactly as it was");
  assert.equal(byId["sw-late"].status, "queued", "a shadow job is never run by the live worker");
  assert.equal(byId["sw-late"].attempts, 0);
  assert.equal(byId["sw-late"].shadow, true);
  assert.deepEqual(byId["sw-late"].swiftOnly, unknown.swiftOnly);
  assert.equal(byId["live-late"].status, "running", "the live job behind it is the one taken");
  assert.equal(byId["live-late"].attempts, 1);
});

test("boot: shadow touches only its own jobs; a live worker retires the jobs queued in shadow", async () => {
  // startReviewWorker never returns from its loop: run it in a child that exits after one pass.
  const root = path.join(import.meta.dirname, "..");
  const script = path.join(STATE, "boot-child.mjs");
  fs.writeFileSync(
    script,
    [
      `const W = await import(${JSON.stringify(pathToFileURL(path.join(root, "src", "review-worker.ts")).href)});`,
      `const { loadConfig } = await import(${JSON.stringify(pathToFileURL(path.join(root, "src", "config.ts")).href)});`,
      `W.startReviewWorker({ shadow: process.argv[2] === "shadow", cfg: loadConfig(), ownerId: "U0FAKEOWNER", post: async () => undefined,`,
      `  getReactions: async () => [], impl: { runReview: () => new Promise(() => {}) } });`,
      "setTimeout(() => process.exit(0), 800);",
    ].join("\n"),
  );
  const job = (id: string, status: string, shadow: boolean, extra: object = {}) => ({
    id, repo: "example-org/example-repo", number: 900, requester: "U0FAKECOLL1", channel: "C0FAKECHAN1", threadTs: "1.1",
    createdAt: Date.now(), status, attempts: 0, ...(shadow ? { shadow: true } : {}), ...extra,
  });
  const boot = (mode: "shadow" | "live", jobs: object[]): Record<string, ReviewJob> => {
    const dir = fs.mkdtempSync(path.join(STATE, `boot-${mode}-`));
    fs.writeFileSync(path.join(dir, "reviews.json"), JSON.stringify({ jobs }, null, 2));
    execFileSync(process.execPath, ["--import", "tsx", script, mode], { cwd: root, env: { ...process.env, SLACKME_TEST_STATE_DIR: dir }, stdio: "ignore" });
    const out = JSON.parse(fs.readFileSync(path.join(dir, "reviews.json"), "utf8")) as { jobs: ReviewJob[] };
    return Object.fromEntries(out.jobs.map((j) => [j.id, j]));
  };

  const sh = boot("shadow", [
    job("live-run", "running", false),
    job("live-post", "posting", false),
    job("live-q", "queued", false),
    job("shad-run", "running", true),
    job("shad-q", "queued", true),
    job("shad-wait", "awaiting_approval", true, { approvalMsgTs: "1.5" }),
  ]);
  assert.equal(sh["live-run"].status, "running", "the live bot's jobs are left exactly as they are");
  assert.equal(sh["live-post"].status, "posting");
  assert.equal(sh["live-q"].status, "queued", "and never run by the shadow worker");
  assert.equal(sh["live-q"].attempts, 0);
  assert.equal(sh["shad-run"].status, "running", "its own interrupted job: queued again, then picked up");
  assert.equal(sh["shad-run"].attempts, 1);
  assert.equal(sh["shad-q"].status, "queued");
  assert.equal(sh["shad-wait"].status, "awaiting_approval");

  const lv = boot("live", [
    job("shad-q", "queued", true),
    job("shad-run", "running", true),
    job("shad-post", "posting", true),
    job("shad-done", "not_posted", true),
    job("live-run", "running", false),
    job("live-post", "posting", false),
    job("live-q", "queued", false),
  ]);
  for (const id of ["shad-q", "shad-run", "shad-post"]) {
    assert.equal(lv[id].status, "not_posted", `${id}: never run or posted live`);
    assert.equal(lv[id].note, "shadow 모드 중 요청이라 올리지 않음 — 다시 요청해 주세요");
    assert.ok(lv[id].finishedAt);
    assert.equal(lv[id].attempts, 0);
  }
  assert.equal(lv["shad-done"].status, "not_posted");
  assert.equal(lv["shad-done"].note, undefined);
  assert.equal(lv["live-run"].status, "running", "live: an interrupted job is run again, as before");
  assert.equal(lv["live-run"].attempts, 1);
  assert.equal(lv["live-post"].status, "failed");
  assert.equal(lv["live-post"].note, "게시 중 재시작됨 — GitHub에서 확인 필요");
  assert.equal(lv["live-q"].status, "queued");
});
