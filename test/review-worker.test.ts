// Worker flow with fakes: queue → analysis → doc → Slack summary → owner's ✅/❌/expiry → GitHub.
// Uses a temp state dir (set before the modules load) so the live bot's state is never touched.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

process.env.SLACKME_TEST_STATE_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "acs-review-"));
process.env.PRIVATE_TERMS = "zzfakesidezz";
const { loadConfig } = await import("../src/config.ts");
const R = await import("../src/review.ts");
const W = await import("../src/review-worker.ts");

const OWNER = "U0FAKEOWNER";
const cfg = loadConfig(); // the test data root: reviews allowed for example-org/*
cfg.review.doc = { id: "doc", bodyId: "node", anchorId: "a.1", url: "https://claude.ai/artifact/DOC" };
cfg.review.site = undefined; // these tests run the legacy doc path; the site path has its own test with a fake publisher
cfg.review.autoApprove = false; // the ✅ flow; autoApprove has its own tests
cfg.review.ownerAutoPost = false;
let sitePublishes = 0;

const result = (findings: number): import("../src/review.ts").ReviewResult => ({
  pr: { title: "t", url: "u", author: "fake-author", headSha: "abc1234", base: "main", additions: 1, deletions: 1, isDraft: false, files: ["src/app/service.ts"] },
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

function deps(over: { findings?: number; reactions?: { name: string; users: string[] }[]; docOk?: boolean } = {}) {
  const posts: string[] = [];
  const gh: string[] = [];
  const d = {
    cfg,
    ownerId: OWNER,
    post: async (_c: string, _t: string, text: string) => {
      posts.push(text);
      return `1700000000.${String(posts.length).padStart(6, "0")}`;
    },
    getReactions: async () => over.reactions ?? [],
    impl: {
      runReview: async () => result(over.findings ?? 2),
      addToReviewDoc: async () => over.docOk ?? true,
      postGithubReview: async (job: { result?: import("../src/review.ts").ReviewResult }) => {
        gh.push("posted");
        return { url: "https://github.com/x/pull/1#pullrequestreview-1", event: job.result?.findings.length ? "COMMENT" : "APPROVE" };
      },
      publishSite: async () => {
        sitePublishes++;
        return "https://claude.ai/artifact/SITE";
      },
      // the page counts as shared and up to date in these tests
      shareableLink: (c: { review: { site?: { url: string } } }, repo: string, n: number) =>
        c.review.site ? `${c.review.site.url}#${repo.split("/")[1]}-${n}` : undefined,
    },
  };
  return { d, posts, gh };
}

test("site configured: summary links the review's section, site republished after summary and after posting", async () => {
  const siteCfg = { ...cfg, review: { ...cfg.review, site: { slug: "slug", url: "https://claude.ai/artifact/SITE" } } };
  const s = deps({ findings: 1 });
  const q = R.enqueueReview(cfg, req(30));
  assert.ok(q.ok);
  const before = sitePublishes;
  await W.processJob({ ...s.d, cfg: siteCfg }, q.job.id);
  assert.match(s.posts[0], /리뷰 페이지 https:\/\/claude\.ai\/artifact\/SITE#example-repo-30/);
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(sitePublishes, before + 1);
  await W.checkReviewApprovals({ ...s.d, cfg: siteCfg, getReactions: async () => [{ name: "white_check_mark", users: [OWNER] }] });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(R.getJob(q.job.id)!.status, "posted");
  assert.equal(sitePublishes, before + 2);
  // ❌ takes the review off the shared page: the site is republished
  const r2 = deps({ findings: 1 });
  const q2 = R.enqueueReview(cfg, req(31));
  assert.ok(q2.ok);
  await W.processJob({ ...r2.d, cfg: siteCfg }, q2.job.id);
  await new Promise((r) => setTimeout(r, 10));
  const mid = sitePublishes;
  await W.checkReviewApprovals({ ...r2.d, cfg: siteCfg, getReactions: async () => [{ name: "x", users: [OWNER] }] });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(R.getJob(q2.job.id)!.status, "rejected");
  assert.equal(sitePublishes, mid + 1);
});

const req = (n: number, requester = "U0FAKECOLL1") => ({ repo: "example-org/example-repo", number: n, requester, channel: "C0FAKECHAN1", threadTs: "1.1" });

test("enqueue: repo allowlist, dedupe while running", () => {
  const refused = R.enqueueReview(cfg, { ...req(1), repo: "other-org/other-repo" });
  assert.equal(refused.ok, false);
  assert.match((refused as { reason: string }).reason, /^`other-org\/other-repo` 는 제가 리뷰하는 저장소가 아니에요 \(.+ 저장소만 봐요\)\.$/);
  const a = R.enqueueReview(cfg, req(2));
  assert.ok(a.ok);
  assert.equal(R.enqueueReview(cfg, req(2)).ok, false);
});

test("issues found → summary with ✅ prompt; owner ✅ → GitHub post", async () => {
  const { d, posts, gh } = deps({ findings: 2 });
  const q = R.enqueueReview(cfg, req(10));
  assert.ok(q.ok);
  await W.processJob(d, q.job.id);
  let j = R.getJob(q.job.id)!;
  assert.equal(j.status, "awaiting_approval");
  assert.equal(j.docAdded, true);
  assert.ok(j.approvalMsgTs);
  assert.match(posts[0], /실질적인 이슈 2개 있어요/);
  assert.match(posts[0], /GitHub에 라인 코멘트로 올라가요/);
  assert.match(posts[0], /리뷰 페이지 https:\/\/claude\.ai\/artifact\/DOC/);
  assert.equal(gh.length, 0, "nothing goes to GitHub before the ✅");
  assert.equal(W.reviewAwaitingCount() >= 1, true);

  // a colleague's ✅ does not count
  await W.checkReviewApprovals({ ...d, getReactions: async () => [{ name: "white_check_mark", users: ["U0FAKECOLL1"] }] });
  assert.equal(R.getJob(q.job.id)!.status, "awaiting_approval");
  // the owner's ✅ posts it, once
  const ok = { ...d, getReactions: async () => [{ name: "white_check_mark", users: [OWNER] }] };
  await W.checkReviewApprovals(ok);
  await W.checkReviewApprovals(ok);
  j = R.getJob(q.job.id)!;
  assert.equal(j.status, "posted");
  assert.equal(gh.length, 1);
  assert.match(posts.at(-1)!, /코멘트 2개 올렸어요/);
});

test("same commit re-requested after posting → points to the posted review, no second post", async () => {
  const first = deps({ findings: 1 });
  const q = R.enqueueReview(cfg, req(20));
  assert.ok(q.ok);
  await W.processJob(first.d, q.job.id);
  await W.checkReviewApprovals({ ...first.d, getReactions: async () => [{ name: "white_check_mark", users: [OWNER] }] });
  assert.equal(R.getJob(q.job.id)!.status, "posted");
  const again = deps({ findings: 1 }); // same headSha (abc1234)
  const q2 = R.enqueueReview(cfg, req(20));
  assert.ok(q2.ok);
  await W.processJob(again.d, q2.job.id);
  assert.equal(R.getJob(q2.job.id)!.status, "not_posted");
  assert.match(again.posts[0], /GitHub에도 올라가 있어요 https:\/\/github.com/);
  assert.equal(again.gh.length, 0);
  assert.equal(W.reviewAwaitingCount(), R.reviewStore.read().jobs.filter((j) => j.status === "awaiting_approval").length);
});

test("owner ❌ → not posted", async () => {
  const { d, posts, gh } = deps({ findings: 1 });
  const q = R.enqueueReview(cfg, req(11, OWNER));
  assert.ok(q.ok);
  await W.processJob(d, q.job.id);
  await W.checkReviewApprovals({ ...d, getReactions: async () => [{ name: "x", users: [OWNER] }, { name: "white_check_mark", users: [OWNER] }] });
  assert.equal(R.getJob(q.job.id)!.status, "rejected");
  assert.equal(gh.length, 0);
  assert.match(posts.at(-1)!, /GitHub에 안 올릴게요/);
});

test("clean review → approve prompt; blockers → no prompt; expiry", async () => {
  const clean = deps({ findings: 0 });
  const q = R.enqueueReview(cfg, req(12));
  assert.ok(q.ok);
  await W.processJob(clean.d, q.job.id);
  assert.match(clean.posts[0], /문제없어 보여요/);
  assert.match(clean.posts[0], /GitHub에서 승인돼요/);

  const blocked = deps({ findings: 0 });
  blocked.d.impl.runReview = async () => ({ ...result(0), approveBlockers: ["diff가 커서 일부만 봄"] });
  const q2 = R.enqueueReview(cfg, req(13));
  assert.ok(q2.ok);
  await W.processJob(blocked.d, q2.job.id);
  assert.equal(R.getJob(q2.job.id)!.status, "not_posted");
  assert.match(blocked.posts[0], /GitHub엔 안 올려요 \(diff가 커서 일부만 봄\)/);

  // expiry: approval older than the TTL
  R.updateJob(q.job.id, (j) => void (j.approvalAt = Date.now() - (cfg.review.approvalTtlHours * 3600_000 + 1000)));
  await W.checkReviewApprovals(clean.d);
  assert.equal(R.getJob(q.job.id)!.status, "expired");
});

test("ownerAutoPost: the owner's own request posts right away; colleagues still wait", async () => {
  const auto = { ...cfg, review: { ...cfg.review, ownerAutoPost: true } };
  const own = deps({ findings: 1 });
  const q = R.enqueueReview(cfg, req(14, OWNER));
  assert.ok(q.ok);
  await W.processJob({ ...own.d, cfg: auto }, q.job.id);
  assert.equal(R.getJob(q.job.id)!.status, "posted");
  assert.equal(own.gh.length, 1);
  const col = deps({ findings: 1 });
  const q2 = R.enqueueReview(cfg, req(15));
  assert.ok(q2.ok);
  await W.processJob({ ...col.d, cfg: auto }, q2.job.id);
  assert.equal(R.getJob(q2.job.id)!.status, "awaiting_approval");
  assert.equal(col.gh.length, 0);
});

test("analysis failure → short message, job failed; private term never posted", async () => {
  const f = deps();
  f.d.impl.runReview = async () => {
    throw new R.ReviewUserError("#16 은 열려 있는 PR이 아니에요 (MERGED).");
  };
  const q = R.enqueueReview(cfg, req(16));
  assert.ok(q.ok);
  await W.processJob(f.d, q.job.id);
  assert.equal(R.getJob(q.job.id)!.status, "failed");
  assert.match(f.posts[0], /열려 있는 PR이 아니에요/);

  const leak = deps();
  leak.d.impl.runReview = async () => ({ ...result(1), summaryKo: "zzfakesidezz 관련", findings: [{ ...result(1).findings[0], titleKo: "zzfakesidezz 프로젝트" }] });
  const q2 = R.enqueueReview(cfg, req(17));
  assert.ok(q2.ok);
  await W.processJob(leak.d, q2.job.id);
  assert.ok(leak.posts.every((p) => !/zzfakesidezz/i.test(p)));
});

test("no link while the page can't be opened; forced rerun of a posted commit never asks to post again", async () => {
  const siteCfg = { ...cfg, review: { ...cfg.review, site: { slug: "slug", url: "https://claude.ai/artifact/SITE" } } };
  const noShare = deps({ findings: 1 });
  noShare.d.impl.shareableLink = () => undefined;
  const q = R.enqueueReview(cfg, req(40));
  assert.ok(q.ok);
  await W.processJob({ ...noShare.d, cfg: siteCfg }, q.job.id);
  assert.ok(!noShare.posts[0].includes("리뷰 페이지"), noShare.posts[0]);
  await W.checkReviewApprovals({ ...noShare.d, cfg: siteCfg, getReactions: async () => [{ name: "white_check_mark", users: [OWNER] }] });
  assert.equal(R.getJob(q.job.id)!.status, "posted");
  // "다시 돌려" on the same commit: analysis runs again, summary says it's already on GitHub, no ✅ prompt
  const again = deps({ findings: 1 });
  const q2 = R.enqueueReview(cfg, { ...req(40), force: true });
  assert.ok(q2.ok);
  await W.processJob({ ...again.d, cfg: siteCfg }, q2.job.id);
  assert.equal(R.getJob(q2.job.id)!.status, "not_posted");
  assert.match(again.posts[0], /이미 GitHub에 올라가 있어요/);
  assert.ok(!again.posts[0].includes("누르면"));
  assert.equal(again.gh.length, 0);
});

test("autoApprove: a clean review is approved right away, issues still wait for the ✅, waiting approvals go out", async () => {
  const autoCfg = { ...cfg, review: { ...cfg.review, autoApprove: true } };
  const clean = deps({ findings: 0 });
  const q = R.enqueueReview(cfg, req(50));
  assert.ok(q.ok);
  await W.processJob({ ...clean.d, cfg: autoCfg }, q.job.id);
  assert.equal(R.getJob(q.job.id)!.status, "posted");
  assert.equal(clean.gh.length, 1);
  assert.ok(!clean.posts[0].includes("누르면"), clean.posts[0]);
  assert.match(clean.posts.at(-1)!, /GitHub에서 승인 드렸습니다/);

  const issues = deps({ findings: 1 });
  const q2 = R.enqueueReview(cfg, req(51));
  assert.ok(q2.ok);
  await W.processJob({ ...issues.d, cfg: autoCfg }, q2.job.id);
  assert.equal(R.getJob(q2.job.id)!.status, "awaiting_approval");
  assert.equal(issues.gh.length, 0);

  // an approval that was waiting before autoApprove was switched on: posted on the next check, no reaction needed
  const waiting = deps({ findings: 0 });
  const q3 = R.enqueueReview(cfg, req(52));
  assert.ok(q3.ok);
  await W.processJob(waiting.d, q3.job.id); // autoApprove off: waits
  assert.equal(R.getJob(q3.job.id)!.status, "awaiting_approval");
  await W.checkReviewApprovals({ ...waiting.d, cfg: autoCfg, getReactions: async () => [] });
  assert.equal(R.getJob(q3.job.id)!.status, "posted");
  assert.equal(R.getJob(q2.job.id)!.status, "awaiting_approval"); // the one with issues still waits
});

test("autoApprove: if the commit is already approved by the owner, record it quietly (no Slack post, no second approval)", async () => {
  const autoCfg = { ...cfg, review: { ...cfg.review, autoApprove: true } };
  const already = deps({ findings: 0 });
  already.d.impl.postGithubReview = async () => ({ skipped: "이 커밋은 이미 승인돼 있어요.", url: "https://github.com/x/pull/1#pullrequestreview-9", quiet: true }) as never;
  const q = R.enqueueReview(cfg, req(60));
  assert.ok(q.ok);
  await W.processJob({ ...already.d, cfg: autoCfg }, q.job.id);
  const j = R.getJob(q.job.id)!;
  assert.equal(j.status, "posted");
  assert.equal(j.githubUrl, "https://github.com/x/pull/1#pullrequestreview-9");
  assert.equal(already.posts.length, 1); // only the summary, no "already approved" chatter
});
