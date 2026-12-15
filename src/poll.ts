/**
 * Main loop without a Slack app: polls the allowlisted channels through the claude.ai Slack MCP,
 * answers through Core, posts through the guarded MCP poster. No long-lived Claude session:
 * every MCP read/post and every answer is its own short `claude -p` run.
 */
import { selfCheckGuards } from "./hookcmd.ts";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { loadConfig, postMode, STATE_DIR } from "./config.ts";
import { Core } from "./core.ts";
import { type DigestItem, digestMessages } from "./knowledge.ts";
import { type FetchedMessage, getReactions, readMessage, readRecent, readThread, searchChannels } from "./mcpfetch.ts";
import { postViaMcp } from "./poster.ts";
import { syncRepos } from "./repos.ts";
import { exportHistory } from "./history.ts";
import type { SignalRef } from "./signal.ts";
import { captureOwnerMessages, maybeDistill, ownerVoiceEligible } from "./owner.ts";
import { activity } from "./activity.ts";
import { HealthWriter, healthCfg } from "./health.ts";
import { packHealth } from "./packs.ts";
import { enqueueReview, killReviewChildren, knownSecrets } from "./review.ts";
import { maybeExtractChatDecisions } from "./chat-decisions.ts";
import { checkReviewApprovals, reviewAwaitingCount, startReviewWorker } from "./review-worker.ts";
import { startSignalServer } from "./signal.ts";
import { JsonStore, log } from "./state.ts";
import { isDmChannel, ownerAnsweredAfter, threadReason, triggerReason, type TriggerReason } from "./trigger.ts";
import { hasLegacyMarker, isBotPost, isOwnPost, rememberPost } from "./posted.ts";

/**
 * Single instance. Two pollers sharing state/ would double-answer and could race on approvals, so a
 * new process takes over: it stops whatever poll.ts the pid file names, then records itself.
 */
const PID_FILE = path.join(STATE_DIR, "poll.pid");
function takeOver(): void {
  try {
    const old = Number(fs.readFileSync(PID_FILE, "utf8").trim());
    if (old && old !== process.pid) {
      const cmd = execFileSync("ps", ["-o", "command=", "-p", String(old)]).toString();
      if (cmd.includes("src/poll.ts")) {
        process.kill(old, "SIGTERM");
        const until = Date.now() + 5000;
        while (Date.now() < until) {
          try { process.kill(old, 0); } catch { break; } // gone
          execFileSync("sleep", ["0.2"]);
        }
        try { process.kill(old, "SIGKILL"); } catch { /* already exited */ }
        console.log(new Date().toISOString(), "[boot]", `이전 poll.ts(${old})를 종료하고 이어받음`);
      }
    }
  } catch {
    /* no pid file, or the old process is already gone */
  }
  fs.mkdirSync(STATE_DIR, { recursive: true });
  fs.writeFileSync(PID_FILE, String(process.pid));
}
takeOver();

const cfg = loadConfig();
// Shadow — decided before anything can act: nothing leaves the machine. Slack posts go to state/shadow.log (post()),
// pack actions are dry runs (DRY_RUN for Core) and the review worker never posts to GitHub or the review site.
const guardProblems = selfCheckGuards();
for (const g of guardProblems) log("boot", `가드 점검 실패: ${g}`);
const SHADOW = postMode(cfg) === "shadow" || guardProblems.length > 0;
if (SHADOW) process.env.DRY_RUN = "1";
const core = new Core(cfg, undefined, undefined, "markdown");
const model = cfg.trigger.posterModel;

interface PollState {
  cursor: Record<string, string>; // channel -> last processed ts
  digestBuffer: Record<string, DigestItem[]>;
  lastDigestAt: number;
  idleStreak: number; // consecutive ticks with zero new messages in any watched channel
  activeThreads?: Record<string, number>; // "channel:threadTs" → expiry (ms) of threads the bot replied in
  ownerThreads?: Record<string, number>; // threads the owner's account posted in (human or bot) → expiry
  threadChecked?: Record<string, number>; // threads read once and found owner-free → expiry (negative cache)
}
const st = new JsonStore<PollState>("poll.json", () => ({ cursor: {}, digestBuffer: {}, lastDigestAt: Date.now(), idleStreak: 0 }));

/** One of the bot's own posts (posted.ts: recorded ts or text fingerprint; the old 🤖 prefix for older posts). */
const isOwnReply = (m: { text: string; ts?: string; channel?: string; user?: string }) => isOwnPost(m, core.approverUserId);
/** Any SlackMe bot's post, ours or another person's (marked): never answered, never team knowledge. */
const isAnyBot = (m: { text: string; ts?: string; channel?: string; user?: string }) => isBotPost(m, core.approverUserId);
const DM_KEY = "@dm";
const cursorKey = (channel: string) => (isDmChannel(channel) ? DM_KEY : channel);

/**
 * Adaptive cadence, not fixed. Any new message in a watched channel (not just a trigger hit)
 * resets to the fast interval, since a live conversation tends to get more replies soon. Quiet
 * ticks back off geometrically toward the night interval, used as the idle ceiling either way.
 * Outside day hours the ceiling drops to nightSec immediately, regardless of idleStreak.
 */
function intervalSec(idleStreak: number): number {
  const h = new Date().getHours();
  const day = h >= (cfg.poll?.dayStartHour ?? 8) && h < (cfg.poll?.dayEndHour ?? 23);
  const fast = cfg.poll?.daySec ?? 180;
  const ceiling = cfg.poll?.nightSec ?? 900;
  // An approver's ✅ makes no Slack notification for us to see, so poll fast while one is pending.
  if (core.approvals.pending().length) return fast;
  // Same for a PR review waiting on his ✅ — daytime only (those wait up to a day; nights stay slow).
  if (day && reviewAwaitingCount()) return fast;
  return day ? Math.min(fast * 2 ** idleStreak, cfg.poll?.dayMaxSec ?? 300) : ceiling;
}

/**
 * Shadow: run the whole pipeline on real traffic but write would-be posts to state/shadow.log instead of Slack.
 * From config trigger.postMode (POST_MODE in .env wins); a shared install starts in it. Also forced when a guard hook
 * fails its boot self-check (hookcmd.ts): a send guard that might not block must never front a live post.
 */

/** state/health.json for the SlackMe dashboard (src/health.ts): what the loop is doing, the last good search, the
 * next check. Created after takeOver(), so a duplicate launch never stamps its pid here. */
const health = new HealthWriter({ pid: process.pid, mode: SHADOW ? "shadow" : "live", cfg: healthCfg(cfg) });
health.setPack(packHealth(cfg));

const allowedTarget = (channel: string) =>
  cfg.trigger.channels.includes(channel) || (cfg.trigger.dms && isDmChannel(channel));

/**
 * config trigger.markPosts (a shared install's default): every post starts with the old 🤖 marker, which every
 * SlackMe install ignores (posted.ts hasLegacyMarker) — bots of different people in one channel never answer each other.
 */
const markPost = (text: string) => (cfg.trigger.markPosts && !hasLegacyMarker(text) ? `:robot_face: ${text}` : text);

/**
 * config trigger.maxRepliesPerThread: passive triggers (question channels, thread follow-ups) answer a thread at most
 * this often per 24 h — a backstop against two bots trading answers. Mentions and DMs are never capped.
 */
const PASSIVE = new Set<TriggerReason>(["question", "followup", "thread"]);
const repliesByThread = new Map<string, number[]>();
function overThreadCap(key: string): boolean {
  const cap = cfg.trigger.maxRepliesPerThread;
  if (!cap) return false;
  const recent = (repliesByThread.get(key) ?? []).filter((t) => t > Date.now() - 86400_000);
  repliesByThread.set(key, recent);
  return recent.length >= cap;
}

/** threadTs "" = top-level message in the conversation (DM replies that aren't in a thread). */
async function post(channel: string, threadTs: string, text: string): Promise<string | undefined> {
  if (!allowedTarget(channel)) throw new Error(`허용되지 않은 채널: ${channel}`);
  text = markPost(text);
  if (SHADOW) {
    fs.appendFileSync(
      path.join(STATE_DIR, "shadow.log"),
      `\n===== ${new Date().toISOString()} ${channel} thread=${threadTs}\n${text}\n`,
      { mode: 0o600 },
    );
    log("shadow", `게시 대신 기록함 → state/shadow.log (${channel} ${threadTs})`);
    activity({ kind: "post", channel, threadTs, text, status: "shadow", shadow: true });
    return undefined;
  }
  try {
    // How later reads know it is ours (no visible marker): recorded before the send, since a send can land
    // on Slack and still fail to return its ts, then again with the ts.
    rememberPost(channel, undefined, text);
    const ts = await postViaMcp(channel, threadTs, text, model);
    if (ts) rememberPost(channel, ts, text);
    activity({ kind: "post", channel, threadTs, ts, text, status: "sent" });
    return ts;
  } catch (e) {
    activity({ kind: "post", channel, threadTs, text, status: "failed", note: (e as Error).message.slice(0, 200) });
    throw e;
  }
}

/** Messages already handled through a notification's exact pointer; the next search tick skips them. */
const exactHandled = new Set<string>();

async function handle(m: FetchedMessage, prefetchedThread?: FetchedMessage[]): Promise<void> {
  const initialReason = triggerReason(
    { channel: m.channel, user: m.user, text: m.text, ts: m.ts, threadTs: m.threadTs },
    {
      channels: cfg.trigger.channels,
      approverUserId: core.approverUserId,
      botUserId: "",
      questionChannels: cfg.trigger.questionChannels,
      allowDMs: cfg.trigger.dms,
      activeThreads: new Set(Object.keys(st.read().activeThreads ?? {})),
    },
  );
  let reason2 = initialReason;
  let fetched: FetchedMessage[] | null = prefetchedThread ?? null;
  const isReply = !!m.threadTs && m.threadTs !== m.ts;
  if (!reason2 && isReply && cfg.trigger.channels.includes(m.channel) && !isAnyBot(m)) {
    // Untagged reply in a channel thread: is it part of a conversation with the owner?
    const key = `${m.channel}:${m.threadTs}`;
    const s = st.read();
    const authorIsOwner = m.user === core.approverUserId;
    const botActiveInThread = Boolean(s.activeThreads?.[key]);
    let ownerInThread = Boolean(s.ownerThreads?.[key]);
    let previousIsBot = false;
    const needThread = authorIsOwner ? botActiveInThread : !ownerInThread && !((s.threadChecked?.[key] ?? 0) > Date.now());
    if (needThread) {
      fetched ??= await readThread(m.channel, m.threadTs!, model);
      const before = fetched.filter((x) => x.ts < m.ts);
      previousIsBot = before.length > 0 && isOwnReply(before[before.length - 1]);
      if (!authorIsOwner) {
        ownerInThread = fetched.some((x) => x.user === core.approverUserId);
        rememberKey(ownerInThread ? "ownerThreads" : "threadChecked", key, ownerInThread ? OWNER_THREAD_TTL_MS : CHECKED_TTL_MS);
      }
    }
    reason2 = threadReason({ authorIsOwner, text: m.text, ts: m.ts, channel: m.channel, ownerInThread, botActiveInThread, previousIsBot });
  }
  if (!reason2) return;
  const reason = reason2;
  await health.busyWith("answer", m.channel, () => answer(m, reason, fetched));
}

/** Answers one message the trigger rules picked (the dashboard shows it as "busy: answer"). */
async function answer(m: FetchedMessage, reason: TriggerReason, fetched: FetchedMessage[] | null): Promise<void> {
  const askedAt = Number(m.ts) * 1000;
  // First post of THIS answer. Local on purpose: review summaries post through post() at the same time.
  let firstAt: number | undefined;
  // Channels: always answer in the message's thread. DMs: reply in place (thread only if it is one).
  const threadTs = m.threadTs ?? (reason === "dm" ? "" : m.ts);
  const capKey = `${m.channel}:${threadTs}`;
  if (PASSIVE.has(reason) && overThreadCap(capKey)) {
    log("answer", `스레드 답 한도(${cfg.trigger.maxRepliesPerThread}회/24h)라 건너뜀 ${m.channel} ${m.ts}`);
    return;
  }
  // The conversation around the message: its thread, the DM so far, or (a top-level channel message) its replies.
  const readConv = async (): Promise<FetchedMessage[]> =>
    m.threadTs
      ? readThread(m.channel, m.threadTs, model)
      : reason === "dm"
        ? readRecent(m.channel, 12, model).catch(() => [m])
        : readThread(m.channel, m.ts, model).catch(() => [m]);
  const conv = m.threadTs && fetched ? fetched : await readConv();
  // Context ends at the message being answered (later replies, e.g. a re-run, must not look "latest"); later lines
  // only tell whether the owner already answered it himself.
  const thread = m.threadTs
    ? conv.filter((x) => x.ts <= m.ts).slice(-cfg.answer.threadMessages)
    : reason === "dm"
      ? // unthreaded DM: the conversation so far is the context (e.g. "0xabc…, 10개" answering our question)
        conv.filter((x) => x.ts <= m.ts)
      : [m];
  if (!thread.some((x) => x.ts === m.ts)) thread.push(m);
  const startedAt = Date.now();
  // Only someone else's message can be "already answered by him": his own self-mention asks the bot to act, and a
  // later line of his (more detail, "아 그리고 …") must not cancel it.
  const fromOwner = m.user === core.approverUserId;
  // Set once the "on it" line went out: from then on the answer is always delivered (an "on it" with nothing after it
  // reads worse than a late answer).
  let acked = false;
  const res = await core.respond({
    channel: m.channel,
    threadTs,
    messageTs: m.ts,
    requester: m.user,
    reason,
    thread: thread.map((t) => ({ user: t.userName || t.user, text: t.text, ts: t.ts, isBot: isOwnReply(t), otherBot: !isOwnReply(t) && hasLegacyMarker(t.text) })),
    ownerAnswered: !fromOwner && ownerAnsweredAfter(conv, m.ts, core.approverUserId),
    // Deep answers take minutes: the router's short "on it" line goes out first.
    ack: async (text: string) => {
      acked = true; // committed as soon as it is sent, even if the send then reports an error
      await post(m.channel, threadTs, text);
      firstAt ??= Date.now();
      if (threadTs && !isDmChannel(m.channel)) rememberThread(m.channel, threadTs);
    },
  });
  // A deep answer takes minutes: if he answered it himself meanwhile, his reply stands and this one is dropped.
  // Never for his own requests, never when the answer carries an approval request (its approval already exists), and
  // never after the bot already said "on it" in his name: it then follows through.
  let posts = res.posts;
  let status: typeof res.status = res.status;
  let note = res.note;
  const late =
    !fromOwner && !acked && posts.length > 0 && status === "posted" && !posts.some((p) => p.approvalId) && Date.now() - startedAt > 30_000;
  if (late && ownerAnsweredAfter(await readConv().catch(() => []), m.ts, core.approverUserId)) {
    log("answer", `답을 만드는 동안 주인이 먼저 답함 · 게시 안 함 ${m.channel} ${m.ts}`);
    posts = [];
    status = "skipped";
    note = "owner-answered-late";
  }
  for (const p of posts) {
    try {
      const ts = await post(m.channel, threadTs, p.text);
      firstAt ??= Date.now();
      if (threadTs && !isDmChannel(m.channel)) rememberThread(m.channel, threadTs);
      if (p.approvalId && ts) core.bind(p.approvalId, ts);
    } catch (e) {
      log("post", `게시 실패 ${m.channel} ${threadTs}:`, (e as Error).message);
    }
  }
  if (firstAt && PASSIVE.has(reason)) repliesByThread.set(capKey, [...(repliesByThread.get(capKey) ?? []), firstAt]);
  log("answer", `${reason} ${m.channel} ${m.ts} → ${status}${note ? ` (${note})` : ""}`);
  activity({
    kind: "answer",
    channel: m.channel,
    threadTs: threadTs || undefined,
    ts: m.ts,
    reason,
    status,
    note,
    route: res.route,
    model: res.model,
    requester: m.userName || m.user,
    user: m.user,
    // ms from the question's Slack ts: first post of this answer, and done (all posts sent). Cost: answer model only.
    ...(status === "posted" || status === "refused"
      ? { firstMs: firstAt !== undefined ? firstAt - askedAt : undefined, doneMs: Date.now() - askedAt }
      : {}),
    costUsd: res.costUsd,
    // what was asked, only when the bot answered or refused it (a skipped DM between people leaves no text here)
    text: status === "posted" || status === "refused" ? m.text.slice(0, 1000) : undefined,
  });
}

const THREAD_TTL_MS = 24 * 3600_000;
const OWNER_THREAD_TTL_MS = 3 * 24 * 3600_000;
const CHECKED_TTL_MS = 12 * 3600_000;

function rememberKey(field: "ownerThreads" | "threadChecked", key: string, ttlMs: number): void {
  st.update((x) => {
    const now = Date.now();
    const keep = Object.entries(x[field] ?? {}).filter(([, exp]) => exp > now);
    x[field] = Object.fromEntries([...keep, [key, now + ttlMs]]);
  });
}

/** Free signal from every search: any message by the owner's account marks its thread as the owner's. */
function markOwnerThreads(found: FetchedMessage[]): void {
  const keys = found
    .filter((m) => m.user === core.approverUserId && !isDmChannel(m.channel))
    .map((m) => `${m.channel}:${m.threadTs ?? m.ts}`);
  if (!keys.length) return;
  st.update((x) => {
    const now = Date.now();
    const keep = Object.entries(x.ownerThreads ?? {}).filter(([, exp]) => exp > now);
    x.ownerThreads = Object.fromEntries([...keep, ...keys.map((k) => [k, now + OWNER_THREAD_TTL_MS] as [string, number])]);
  });
}
function rememberThread(channel: string, threadTs: string): void {
  st.update((x) => {
    const now = Date.now();
    const keep = Object.entries(x.activeThreads ?? {}).filter(([, exp]) => exp > now);
    x.activeThreads = Object.fromEntries([...keep, [`${channel}:${threadTs}`, now + THREAD_TTL_MS]]);
  });
}

async function checkApprovals(): Promise<void> {
  for (const a of core.approvals.pending()) {
    try {
      const reactions = await getReactions(a.channel, a.approvalMsgTs, model);
      const out = await core.decide(a.id, reactions);
      if (out) await post(a.channel, a.threadTs, out.text);
    } catch (e) {
      log("approve", `#${a.id} 확인 실패:`, (e as Error).message);
    }
  }
  await checkReviewApprovals(reviewDeps);
}

// PR reviews run in the background (minutes each), one at a time; results come back to the thread.
const reviewDeps = {
  cfg,
  ownerId: core.approverUserId,
  post: async (channel: string, threadTs: string, text: string) => {
    const ts = await post(channel, threadTs, text);
    if (threadTs && !isDmChannel(channel)) rememberThread(channel, threadTs);
    return ts;
  },
  getReactions: (channel: string, ts: string) => getReactions(channel, ts, model),
  shadow: SHADOW,
};
const reviewWorker = startReviewWorker(reviewDeps);
core.onReviewRequest = (req) => {
  const r = enqueueReview(cfg, req);
  activity({ kind: "review", repo: req.repo, number: req.number, channel: req.channel, threadTs: req.threadTs, requester: req.requester, status: r.ok ? "queued" : "declined", note: r.ok ? (req.force ? "다시 돌리기" : undefined) : r.reason });
  if (!r.ok) return r;
  reviewWorker.wake();
  return { ok: true };
};

async function maybeDigest(): Promise<void> {
  const s = st.read();
  if (Date.now() - s.lastDigestAt < cfg.knowledge.intervalSec * 1000) return;
  for (const [channel, items] of Object.entries(s.digestBuffer)) {
    if (!items.length || !cfg.knowledge.channels.includes(channel)) continue;
    try {
      await digestMessages(cfg, `<#${channel}>`, items);
    } catch (e) {
      log("knowledge", `${channel} 실패:`, (e as Error).message);
      return; // keep the buffer, retry next time
    }
  }
  st.update((x) => {
    x.digestBuffer = {};
    x.lastDigestAt = Date.now();
  });
}

async function tick(): Promise<{ found: number; fresh: number }> {
  const s = st.read();
  const now = String(Date.now() / 1000);
  // First run: start from "now" so old messages are not answered.
  // DMs share one cursor ("@dm"): conversations appear dynamically, so a per-id cursor would
  // treat the first message of a brand-new DM as old.
  const keys = [...cfg.trigger.channels, ...(cfg.trigger.dms ? [DM_KEY] : [])];
  // Nothing to watch (a shared install before any channel or DMs are set): no search run, no cost — but approvals
  // still expire and the digest still runs.
  if (!keys.length) {
    health.phase("approvals");
    await checkApprovals();
    health.phase("digest");
    await maybeDigest();
    return { found: 0, fresh: 0 };
  }
  for (const c of keys) if (!s.cursor[c]) st.update((x) => void (x.cursor[c] = now));

  const after = new Date(Date.now() - 2 * 86400_000).toISOString().slice(0, 10);
  const found = await searchChannels(cfg.trigger.channels, after, model, { dms: cfg.trigger.dms });
  markOwnerThreads(found);
  const cursor = st.read().cursor;
  const fresh = found.filter((m) => m.ts > (cursor[cursorKey(m.channel)] ?? now));
  if (found.length) log("tick", `검색 ${found.length}개 · 새 메시지 ${fresh.length}개`);
  st.update((x) => void (x.idleStreak = fresh.length ? 0 : x.idleStreak + 1));

  // Owner memory: what the owner typed in the allowlisted channels (not DMs, not bot replies, not
  // "@<owner> …" commands to the bot) becomes tone samples and, periodically, distilled positions.
  if (cfg.persona.learnVoice) captureOwnerMessages(
    fresh
      .filter((m) => ownerVoiceEligible(m, core.approverUserId))
      .map((m) => ({ ts: m.ts, channel: m.channel, text: m.text, link: m.permalink })),
  );

  health.phase("answers");
  for (const m of fresh) {
    // DMs are never recorded into the shared knowledge base.
    if (!isAnyBot(m) && !isDmChannel(m.channel) && cfg.knowledge.channels.includes(m.channel)) {
      st.update((x) => {
        (x.digestBuffer[m.channel] ??= []).push({ ts: m.ts, author: m.userName || m.user, text: m.text, link: m.permalink, replyTo: m.threadTs });
        x.digestBuffer[m.channel] = x.digestBuffer[m.channel].slice(-500);
      });
    }
    try {
      if (!exactHandled.has(`${m.channel}:${m.ts}`)) await handle(m);
    } catch (e) {
      log("answer", `${m.channel} ${m.ts} 실패:`, (e as Error).message);
    }
    const k = cursorKey(m.channel);
    st.update((x) => void (x.cursor[k] = m.ts > (x.cursor[k] ?? "0") ? m.ts : x.cursor[k]));
  }
  health.phase("approvals");
  await checkApprovals();
  health.phase("digest");
  await maybeDigest();
  health.phase("distill");
  if (cfg.persona.learnVoice) await maybeDistill(cfg).catch((e) => log("owner", "기억 갱신 실패:", (e as Error).message.slice(0, 200)));
  // Decisions from new Claude sessions (queued by the global hook): in the background, never overlapping.
  void maybeExtractChatDecisions(cfg, knownSecrets());
  return { found: found.length, fresh: fresh.length };
}

await syncRepos(cfg.repos, cfg.repoMaxAgeSec, true).then(
  (h) => log("repos", h.map((x) => `${x.name}@${x.sha}`).join(" ")),
  (e) => log("repos", "초기 동기화 실패:", (e as Error).message),
);
await exportHistory(cfg);
setInterval(
  () =>
    void syncRepos(cfg.repos, 0)
      .then(() => exportHistory(cfg))
      .catch((e) => log("repos", (e as Error).message)),
  cfg.repoRefreshIntervalSec * 1000,
);

// Woken by the notification watcher (the macOS app) when Slack shows a desktop notification for an allowlisted
// channel or DM. The watcher sends where the message is (channel, ts, thread_ts — never text), so
// the poller reads exactly that message/thread and answers without a search. A signal without a
// pointer falls back to an immediate search tick plus one recheck (search can lag notifications).
let wake: (() => void) | null = null;
let lastSignalWake = 0;
const MIN_SIGNAL_GAP_MS = 20_000;
const RECHECK_MS = 45_000;
let recheckAt = 0;
let nextTickAt = 0;
const exactQueue: SignalRef[] = [];

const signal = await startSignalServer((ref) => {
  if (!ref.channel || !allowedTarget(ref.channel)) return; // watcher filters too; belt and braces
  health.signal();
  const now = Date.now();
  if (ref.ts) {
    const key = `${ref.channel}:${ref.ts}`;
    if (exactHandled.has(key) || exactQueue.some((q) => `${q.channel}:${q.ts}` === key)) return;
    // Slack re-shows old notifications (e.g. after wake): anything the search ticks already passed was handled.
    if (ref.ts <= (st.read().cursor[cursorKey(ref.channel)] ?? "0")) {
      log("signal", `알림 수신 (${ref.channel} ${ref.ts}) — 이미 처리한 메시지라 건너뜀`);
      return;
    }
    exactQueue.push(ref);
    log("signal", `알림 수신 (${ref.channel} ${ref.ts}) — 그 메시지를 바로 읽음`);
  } else {
    if (now - lastSignalWake < MIN_SIGNAL_GAP_MS) return;
    lastSignalWake = now;
    recheckAt = now + RECHECK_MS;
    nextTickAt = 0;
    log("signal", `알림 수신 (${ref.channel}) — 바로 검색`);
  }
  wake?.();
});

/** Answer notified messages straight from their pointer: one direct read, no search. */
async function processExact(): Promise<void> {
  while (exactQueue.length) {
    const ref = exactQueue.shift()!;
    const key = `${ref.channel}:${ref.ts}`;
    try {
      let m: FetchedMessage | undefined;
      let thread: FetchedMessage[] | undefined;
      if (ref.threadTs && ref.threadTs !== ref.ts) {
        thread = await readThread(ref.channel!, ref.threadTs, model);
        m = thread.find((x) => x.ts === ref.ts);
      } else {
        m = await readMessage(ref.channel!, ref.ts!, model);
      }
      if (!m) {
        log("signal", `${key} 를 바로 읽지 못함 — 검색으로 확인`);
        nextTickAt = 0;
        recheckAt = Date.now() + RECHECK_MS;
        continue;
      }
      exactHandled.add(key);
      if (exactHandled.size > 500) exactHandled.delete(exactHandled.values().next().value!);
      await handle(m, thread);
    } catch (e) {
      log("signal", `${key} 처리 실패 — 검색으로 확인:`, (e as Error).message.slice(0, 160));
      nextTickAt = 0;
    }
  }
}

// A SIGTERM listener replaces Node's default exit, so exit explicitly — otherwise launchd restarts
// leave the old poller running (several pollers would then answer the same messages).
function shutdown(): never {
  signal.stop();
  killReviewChildren();
  try {
    if (fs.readFileSync(PID_FILE, "utf8").trim() === String(process.pid)) fs.rmSync(PID_FILE);
  } catch { /* ignore */ }
  process.exit(0);
}
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);

log("boot", `SlackMe 봇 시작 — 채널 ${cfg.trigger.channels.join(",")}${SHADOW ? ` · SHADOW 모드(게시 안 함)${guardProblems.length ? " — 가드 점검 실패" : ""}` : " · LIVE"}`);
activity({ kind: "boot", status: SHADOW ? "shadow" : "live", user: core.approverUserId || undefined, requester: process.env.APPROVER_NAME || undefined });
for (;;) {
  if (exactQueue.length) await processExact();
  if (Date.now() >= nextTickAt) {
    const started = Date.now();
    health.tickStart();
    try {
      const r = await tick();
      health.tickEnd({ ok: true, ...r });
    } catch (e) {
      log("tick", "실패:", (e as Error).message);
      health.tickEnd({ ok: false, error: e }); // the class only: the message can carry Slack/model output
    }
    health.setPack(packHealth(cfg));
    const sec = intervalSec(st.read().idleStreak);
    let wait = Math.max(10_000, sec * 1000 - (Date.now() - started));
    if (recheckAt > Date.now()) wait = Math.min(wait, recheckAt - Date.now());
    else recheckAt = 0;
    nextTickAt = Date.now() + wait;
    health.next(nextTickAt, sec);
  }
  if (exactQueue.length) continue; // signals that arrived during the tick
  await new Promise<void>((r) => {
    const t = setTimeout(() => { wake = null; r(); }, Math.max(0, nextTickAt - Date.now()));
    wake = () => { clearTimeout(t); wake = null; r(); };
  });
}
