/**
 * Runs queued PR reviews one at a time in the background (the poll loop never waits on one), then:
 *   1. posts a short Slack summary in the request thread (linking the review's section on the shared site),
 *      with a ✅ prompt when there is something to post on GitHub,
 *   2. republishes the shared review website with this review on it (diagram per issue),
 *   3. after the owner's ✅ — or right away for his own requests when review.ownerAutoPost is on —
 *      posts the GitHub review from his account (line comments, or an approval) and refreshes the site.
 * Without review.site configured, the legacy Claude Docs write-up (review.doc) is used instead.
 */
import { privateTerms, redact } from "./answer.ts";
import type { Config } from "./config.ts";
import { addToReviewDoc } from "./docs.ts";
import { egressProblem } from "./review-guard.ts";
import { publishSite, shareableSiteLink } from "./site-publish.ts";
import { writeReviewKnowledge } from "./review-knowledge.ts";
import {
  cleanupStaleReviews,
  githubReviewPlan,
  knownSecrets,
  postGithubReview,
  type ReviewJob,
  type ReviewResult,
  ReviewUserError,
  renderDocSection,
  reviewStore,
  runReview,
  updateJob,
} from "./review.ts";
import { log } from "./state.ts";
import { activity } from "./activity.ts";
import { writeTour } from "./review-tour.ts";
import { reviewSummary, reviewText } from "./messages.ts";
import { rememberPost } from "./posted.ts";
import { approvalControls } from "./packs.ts";

/** A review milestone for the activity log (the SlackMe menu bar app shows it). */
function act(job: Pick<ReviewJob, "repo" | "number" | "channel" | "threadTs">, status: string, extra: { text?: string; note?: string; url?: string } = {}): void {
  activity({ kind: "review", repo: job.repo, number: job.number, channel: job.channel, threadTs: job.threadTs || undefined, status, ...extra });
}

export interface WorkerDeps {
  /**
   * Shadow mode: never post to GitHub, republish the review site or add the Docs write-up (Slack posts are already
   * shadowed by post()). Wave 2, as the Swift bot: shadow runs only the jobs it queued itself (marked `shadow`), ends
   * each with a terminal status, and never claims or finishes a live job (a ✅ / ❌ is only logged).
   */
  shadow?: boolean;
  cfg: Config;
  ownerId: string;
  post: (channel: string, threadTs: string, text: string) => Promise<string | undefined>;
  getReactions: (channel: string, ts: string) => Promise<{ name: string; users: string[] }[]>;
  /** Tests only: stand-ins for the analysis, the doc/site writers and the GitHub poster. */
  impl?: {
    runReview?: typeof runReview;
    addToReviewDoc?: typeof addToReviewDoc;
    postGithubReview?: typeof postGithubReview;
    publishSite?: typeof publishSite;
    shareableLink?: typeof shareableSiteLink;
  };
}

/**
 * Where the write-up of this review can be opened: the site section only while the page is up to date and shared
 * (a link people can't open is worse than none), else the legacy doc.
 */
function writeupUrl(d: WorkerDeps, job: Pick<ReviewJob, "repo" | "number" | "docAdded">): string | undefined {
  if (d.cfg.review.site) return (d.impl?.shareableLink ?? shareableSiteLink)(d.cfg, job.repo, job.number);
  return job.docAdded ? d.cfg.review.doc?.url : undefined;
}

/** Republish the shared site; a failed publish never blocks the review flow. Resolves true when it went up. */
function refreshSite(d: WorkerDeps): Promise<boolean> {
  writeReviewKnowledge(); // the answering model reads past results from knowledge/reviews.md
  if (d.shadow || !d.cfg.review.site) return Promise.resolve(false);
  return (d.impl?.publishSite ?? publishSite)(d.cfg).then(
    (url) => {
      if (!url) log("site", "리뷰 사이트 갱신 실패 (다음 리뷰 때 다시 게시)");
      return !!url;
    },
    (e) => {
      log("site", "리뷰 사이트 갱신 실패:", (e as Error).message.slice(0, 200));
      return false;
    },
  );
}

// No visible marker: posts are recognised through posted.ts (recorded in say()).

async function say(d: WorkerDeps, job: ReviewJob, text: string): Promise<string | undefined> {
  const leak = egressProblem(text, knownSecrets(), privateTerms());
  const body = leak ? reviewText.leakBlocked(job.number) : text;
  const out = redact(body);
  rememberPost(job.channel, undefined, out); // before the send: it can land and still fail to return its ts
  const ts = await d.post(job.channel, job.threadTs, out);
  if (ts) rememberPost(job.channel, ts, out);
  return ts;
}

export function slackSummary(job: Pick<ReviewJob, "number">, r: ReviewResult, docUrl: string | undefined, tail: string): string {
  // Clean review: say why it's fine (the summary minus a sentence that only repeats "nothing to fix").
  const why = r.summaryKo
    .split(/(?<=[.!?。])\s+/)
    .filter((s) => !/(고칠|문제|이슈)[^.]*없어요/.test(s))
    .join(" ")
    .trim();
  return reviewSummary({
    number: job.number,
    findings: r.findings,
    openRaised: r.dropped.filter((x) => x.alreadyRaised).length,
    resolved: (r.resolved ?? []).map((x) => x.titleKo),
    cleanLead: (why || r.summaryKo).slice(0, 300),
    pageUrl: docUrl,
    control: tail,
  });
}

/** A review of the same commit that is already on GitHub, or already waiting for the ✅. */
function sameCommitJob(id: string, repo: string, number: number, headSha: string, statuses: string[]): ReviewJob | undefined {
  return reviewStore
    .read()
    .jobs.find(
      (j) => j.id !== id && j.repo.toLowerCase() === repo.toLowerCase() && j.number === number && statuses.includes(j.status) && j.result?.pr.headSha === headSha,
    );
}

function approvalTail(d: WorkerDeps, event: "APPROVE" | "COMMENT"): string {
  const c = approvalControls(d.cfg);
  return reviewText.control(event, { approveEmoji: c.approveEmoji, rejectEmoji: c.rejectEmoji, ttlHours: d.cfg.review.approvalTtlHours });
}

async function publishGithub(d: WorkerDeps, id: string): Promise<void> {
  if (d.shadow) {
    // A terminal status (wave 2): a shadow auto-review left "running" would be queued again, and posted, after the
    // switch to live.
    updateJob(id, (j) => Object.assign(j, { status: "not_posted", note: "shadow 모드라 GitHub에 올리지 않음", finishedAt: Date.now() }));
    log("review", `shadow 모드라 GitHub에 올리지 않음 (${id})`);
    return;
  }
  const job = updateJob(id, (j) => void (j.status = "posting"))!;
  const done = job.result && sameCommitJob(id, job.repo, job.number, job.result.pr.headSha, ["posted"]);
  if (done) {
    updateJob(id, (j) => Object.assign(j, { status: "not_posted", note: `이미 올림: ${done.githubUrl}`, finishedAt: Date.now() }));
    await say(d, job, reviewText.sameCommitPosted(job.number, done.githubUrl));
    return;
  }
  try {
    const res = await (d.impl?.postGithubReview ?? postGithubReview)(job, { docUrl: writeupUrl(d, job) });
    if (res.skipped && res.quiet) {
      // Already approved at this commit (the owner did it himself): record it, say nothing, post nothing.
      updateJob(id, (j) => Object.assign(j, { status: "posted", githubUrl: res.url, note: res.skipped, finishedAt: Date.now() }));
      log("review", `#${id} ${res.skipped} ${res.url ?? ""}`);
      void refreshSite(d);
      return;
    }
    if (res.skipped) {
      updateJob(id, (j) => Object.assign(j, { status: "not_posted", note: res.skipped, finishedAt: Date.now() }));
      act(job, "not_posted", { note: res.skipped });
      await say(d, job, reviewText.skipped(res.skipped));
      void refreshSite(d);
      return;
    }
    updateJob(id, (j) => Object.assign(j, { status: "posted", githubUrl: res.url, finishedAt: Date.now() }));
    await say(d, job, res.event === "APPROVE" ? reviewText.approved(res.url) : reviewText.commented(job.result?.findings.length ?? 0, res.url, res.movedToBody));
    log("review", `#${id} GitHub 게시: ${res.event} ${res.url}`);
    act(job, "github", { text: res.event === "APPROVE" ? "승인(Approve)" : "라인 코멘트", url: res.url });
    void refreshSite(d); // the page shows each review's GitHub status
  } catch (e) {
    const msg = (e as Error).message;
    updateJob(id, (j) => Object.assign(j, { status: "failed", note: msg, finishedAt: Date.now() }));
    log("review", `#${id} GitHub 게시 실패:`, msg.slice(0, 300));
    await say(d, job, reviewText.postFailed);
  }
}

export async function processJob(d: WorkerDeps, id: string): Promise<void> {
  const job = updateJob(id, (j) => {
    j.status = "running";
    j.startedAt = Date.now();
    j.attempts += 1;
  })!;
  if (job.attempts > 2) {
    updateJob(id, (j) => Object.assign(j, { status: "failed", note: "재시작 중 두 번 끊김", finishedAt: Date.now() }));
    await say(d, job, reviewText.interruptedTwice(job.number)).catch(() => undefined);
    return;
  }
  let result: ReviewResult;
  try {
    result = await (d.impl?.runReview ?? runReview)(job, d.cfg);
  } catch (e) {
    const msg = (e as Error).message;
    updateJob(id, (j) => Object.assign(j, { status: "failed", note: msg, finishedAt: Date.now() }));
    log("review", `#${id} 실패:`, msg.slice(0, 300));
    act(job, "failed", { note: msg.slice(0, 300) });
    const shown = e instanceof ReviewUserError ? msg : reviewText.internalError;
    await say(d, job, reviewText.failed(job.number, shown)).catch(() => undefined);
    return;
  }
  updateJob(id, (j) => void (j.result = result));
  // The local step-by-step review page (shown in the app only; the repos may be private, nothing is published).
  if (!d.impl) {
    try {
      log("review", `#${id} 리뷰 투어: ${writeTour(job, result)}`);
    } catch (e) {
      log("review", `#${id} 리뷰 투어 실패:`, (e as Error).message.slice(0, 200));
    }
  }
  act(job, "reviewed", {
    text: `이슈 ${result.findings.length}개 · 걸러냄 ${result.dropped.length}개${result.resolved?.length ? ` · 고쳐짐 ${result.resolved.length}개` : ""}`,
    note: result.summaryKo.slice(0, 300),
  });

  // 0) same commit already on GitHub, or already waiting for the ✅: point there, never post twice
  //    ("다시 돌려" runs the analysis anyway; it still never posts the same commit to GitHub twice)
  const prior = job.force ? undefined : sameCommitJob(id, job.repo, job.number, result.pr.headSha, ["posted", "awaiting_approval", "posting"]);
  if (prior) {
    updateJob(id, (j) => Object.assign(j, { status: "not_posted", note: `같은 커밋 리뷰 있음 (#${prior.id})`, docAdded: prior.docAdded, finishedAt: Date.now() }));
    const link = writeupUrl(d, prior);
    await say(d, job, reviewText.sameCommitReviewed(job.number, result.pr.headSha.slice(0, 7), { posted: prior.status === "posted", url: prior.githubUrl }, link));
    return;
  }

  // 1) status first (the page shows it), then the write-up: the shared site is republished BEFORE the summary,
  //    so the link in the summary opens the new section — and is only included when people can open it
  const plan = githubReviewPlan(result);
  const onGithub = sameCommitJob(id, job.repo, job.number, result.pr.headSha, ["posted"]);
  // Posted without waiting for the ✅: a clean, fully checked review when autoApprove is on (any requester),
  // or anything for the owner's own requests when ownerAutoPost is on. Line comments otherwise wait.
  const auto =
    !("skip" in plan) &&
    !onGithub &&
    ((d.cfg.review.autoApprove && plan.event === "APPROVE") || (d.cfg.review.ownerAutoPost && job.requester === d.ownerId));
  if ("skip" in plan) updateJob(id, (j) => Object.assign(j, { status: "not_posted", note: plan.skip, finishedAt: Date.now() }));
  else if (onGithub) updateJob(id, (j) => Object.assign(j, { status: "not_posted", note: `같은 커밋은 이미 GitHub에 있음 (#${onGithub.id})`, finishedAt: Date.now() }));
  else if (!auto) updateJob(id, (j) => void (j.status = "awaiting_approval"));
  let docUrl: string | undefined;
  const doc = d.cfg.review.doc;
  const reused = reviewStore.read().jobs.some((j) => j.id !== id && j.docAdded && j.result?.reviewedAt === result.reviewedAt);
  if (d.cfg.review.site) {
    const up = await refreshSite(d);
    if (up) updateJob(id, (j) => void (j.docAdded = true));
    docUrl = up ? writeupUrl(d, job) : undefined;
  } else if (doc && reused) {
    docUrl = doc.url; // same commit reviewed earlier: its write-up is already in the doc
    updateJob(id, (j) => void (j.docAdded = true));
  } else if (doc) {
    const md = renderDocSection(job, result);
    const leak = egressProblem(md, knownSecrets(), privateTerms());
    // Wave 2 (bug fixed): the legacy write-up is a real `claude -p` editing the shared doc; shadow never runs it.
    if (d.shadow) log("review", `shadow 모드라 문서에 추가하지 않음 (${id})`);
    else if (leak) log("review", `#${id} 문서 내용 차단 (${leak})`);
    else if (
      await (d.impl?.addToReviewDoc ?? addToReviewDoc)(doc, md).catch((e) => (log("review", `#${id} 문서 추가 실패:`, (e as Error).message.slice(0, 200)), false))
    ) {
      updateJob(id, (j) => void (j.docAdded = true));
      docUrl = doc.url;
    }
  }

  // 2) the Slack summary, then GitHub per the plan (after the owner's ✅ unless ownerAutoPost for his own request)
  const current = { ...job, result, docAdded: !!docUrl };
  if ("skip" in plan) {
    await say(d, current, slackSummary(job, result, docUrl, reviewText.notPosting(plan.skip.replace(/^승인하지 않아요: /, ""))));
    return;
  }
  if (onGithub) {
    await say(d, current, slackSummary(job, result, docUrl, reviewText.alreadyOnGithub(onGithub.githubUrl)));
    return;
  }
  if (auto) {
    await say(d, current, slackSummary(job, result, docUrl, ""));
    await publishGithub(d, id);
    return;
  }
  let ts: string | undefined;
  try {
    ts = await say(d, current, slackSummary(job, result, docUrl, approvalTail(d, plan.event)));
  } catch (e) {
    log("review", `#${id} 요약 게시 실패:`, (e as Error).message.slice(0, 200));
  }
  if (ts) updateJob(id, (j) => Object.assign(j, { approvalMsgTs: ts, approvalAt: Date.now() }));
  else
    updateJob(id, (j) =>
      Object.assign(j, { status: "not_posted", note: d.shadow ? "shadow 모드라 승인 요청을 보내지 않음" : "Slack 요약을 올리지 못함", finishedAt: Date.now() }),
    );
  writeReviewKnowledge();
}

/** Boot recovery + the background loop. Returns wake() for the poller to call after enqueueing. */
export function startReviewWorker(d: WorkerDeps): { wake: () => void } {
  reviewStore.update((s) => {
    for (const j of s.jobs) {
      if (d.shadow) {
        // Shadow touches only its own jobs (wave 2): the live bot's are left exactly as they are.
        if (j.shadow === true && j.status === "running") j.status = "queued";
      } else if (j.shadow === true && (j.status === "queued" || j.status === "running" || j.status === "posting")) {
        // Queued in shadow: never run or posted live (ask again after the switch).
        Object.assign(j, { status: "not_posted", note: "shadow 모드 중 요청이라 올리지 않음 — 다시 요청해 주세요", finishedAt: Date.now() });
      } else {
        if (j.status === "running") j.status = "queued"; // the process died mid-review: run it again
        if (j.status === "posting") Object.assign(j, { status: "failed", note: "게시 중 재시작됨 — GitHub에서 확인 필요" });
      }
    }
  });
  let wakeFn: (() => void) | null = null;
  void (async () => {
    await cleanupStaleReviews().catch((e) => log("review", "정리 실패:", (e as Error).message));
    for (;;) {
      // Shadow runs only the jobs it queued itself; live never runs those.
      const next = reviewStore.read().jobs.find((j) => j.status === "queued" && (j.shadow === true) === !!d.shadow);
      if (!next) {
        await new Promise<void>((r) => {
          const t = setTimeout(r, 60_000);
          wakeFn = () => {
            clearTimeout(t);
            r();
          };
        });
        wakeFn = null;
        continue;
      }
      await processJob(d, next.id).catch((e) => log("review", "worker 오류:", (e as Error).message));
    }
  })();
  return { wake: () => wakeFn?.() };
}

export function reviewAwaitingCount(): number {
  return reviewStore.read().jobs.filter((j) => j.status === "awaiting_approval" && j.approvalMsgTs).length;
}

/**
 * The owner's ✅ / ❌ on a review summary decides the GitHub post; only his reactions count. With autoApprove on,
 * a waiting approval (clean review) is posted without a reaction — publishGithub still re-checks the head commit.
 */
export async function checkReviewApprovals(d: WorkerDeps): Promise<void> {
  if (d.shadow) return noteShadowApprovals(d);
  const ttl = d.cfg.review.approvalTtlHours * 3600_000;
  for (const job of reviewStore.read().jobs.filter((j) => j.status === "awaiting_approval" && j.approvalMsgTs)) {
    try {
      // autoApprove also covers approvals that were already waiting when it was switched on.
      const plan = job.result ? githubReviewPlan(job.result) : null;
      if (d.cfg.review.autoApprove && plan && "event" in plan && plan.event === "APPROVE") {
        if (getAwaiting(job.id)) await publishGithub(d, job.id);
        continue;
      }
      if (Date.now() - (job.approvalAt ?? job.createdAt) > ttl) {
        updateJob(job.id, (j) => Object.assign(j, { status: "expired", finishedAt: Date.now() }));
        await say(d, job, reviewText.expired(job.number));
        continue;
      }
      const reactions = await d.getReactions(job.channel, job.approvalMsgTs!);
      const by = (emoji: string) => reactions.some((r) => r.name.split("::")[0] === emoji && r.users.includes(d.ownerId));
      const c = approvalControls(d.cfg);
      if (by(c.rejectEmoji)) {
        updateJob(job.id, (j) => Object.assign(j, { status: "rejected", finishedAt: Date.now() }));
        await say(d, job, reviewText.rejected(job.number));
        act(job, "rejected");
        void refreshSite(d); // a rejected review comes off the shared page
      } else if (by(c.approveEmoji)) {
        // Claim first so a second tick can't post the same review twice.
        const claimed = getAwaiting(job.id);
        if (claimed) await publishGithub(d, job.id);
      }
    } catch (e) {
      log("review", `#${job.id} 승인 확인 실패:`, (e as Error).message.slice(0, 200));
    }
  }
}

/** Shadow: review jobs whose would-be ✅ / ❌ this process has already logged (never repeated every tick). */
const shadowNoted = new Set<string>();

/**
 * Shadow (wave 2): a ✅ / ❌ on a waiting review is never acted on — no claim, no status change, no GitHub, no expiry —
 * so the live bot (or the live run after the switch) still sees it. The would-be decision is logged once per job.
 */
async function noteShadowApprovals(d: WorkerDeps): Promise<void> {
  const c = approvalControls(d.cfg);
  for (const job of reviewStore.read().jobs.filter((j) => j.status === "awaiting_approval" && j.approvalMsgTs && !shadowNoted.has(j.id))) {
    let reactions: { name: string; users: string[] }[];
    try {
      reactions = await d.getReactions(job.channel, job.approvalMsgTs!);
    } catch {
      continue;
    }
    const by = (emoji: string) => reactions.some((r) => r.name.split("::")[0] === emoji && r.users.includes(d.ownerId));
    const what = by(c.rejectEmoji) ? "거절(❌)" : by(c.approveEmoji) ? "승인(✅) — GitHub 게시" : undefined;
    if (!what) continue;
    shadowNoted.add(job.id);
    log("review", `#${job.id} shadow 모드라 ${what} 처리 안 함 (기록 그대로)`);
    act(job, "shadow", { note: what });
  }
}

function getAwaiting(id: string): boolean {
  let ok = false;
  reviewStore.update((s) => {
    const j = s.jobs.find((x) => x.id === id);
    if (j && j.status === "awaiting_approval") {
      j.status = "posting";
      ok = true;
    }
  });
  return ok;
}
