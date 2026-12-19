/**
 * Transport-agnostic core. The front-ends use it:
 *   - the poll loop (src/poll.ts): reads and posts through the claude.ai Slack MCP
 *   - relay mode: a Claude Code session with the claude.ai Slack MCP fetches threads and posts text
 *     (src/cli.ts respond / bind / pending / decide)
 * The core never touches Slack itself and decides everything deterministically except the answer text.
 * Actions beyond a PR review belong to packs (packs.ts): the core runs their approval flow — dedupe, policy,
 * the approver's ✅ / ❌, the deadline, the single execution claim — and the pack does the rest.
 */
import { type Approval, Approvals, utcDay } from "./approvals.ts";
import {
  ANSWER_SYSTEM_PROMPT,
  buildAnswerPrompt,
  styleGuard,
  containsPrivateTerm,
  parseAnswer,
  privateTerms,
  redact,
  type ThreadLine,
  toMrkdwn,
} from "./answer.ts";
import { runClaude } from "./claude.ts";
import { type Config, env } from "./config.ts";
import { syncRepos } from "./repos.ts";
import { routeQuestion } from "./route.ts";
import { classifyScope, REFUSAL_OFF_TOPIC, REFUSAL_PERSONAL } from "./scope.ts";
import { log, SeenSet } from "./state.ts";
import { activity } from "./activity.ts";
import { ownerVoiceSamples } from "./owner.ts";
import { answerText, approvalText } from "./messages.ts";
import { type ActionHandler, actionAmount, actionKey, actionPack, approvalControls, describeAction, type PackAction, packs } from "./packs.ts";
import type { TriggerReason } from "./trigger.ts";

/** Slack mrkdwn bits used in fixed texts → standard markdown for the MCP sender. */
export function toMarkdown(s: string): string {
  return s.replace(/(^|[\s(>])\*([^*\n]+)\*(?=[\s).,:]|$)/gm, "$1**$2**").replace(/(^|\s)_([^_\n]+)_(?=\s|$)/gm, "$1*$2*");
}

/** Triggers where nobody explicitly called the bot: never post refusals or errors for these. */
const PASSIVE = new Set<TriggerReason>(["question", "dm", "followup", "thread"]);
/** Triggers where someone is clearly waiting on the owner: these get the quick "on it" line for deep answers. */
const EXPLICIT = new Set<TriggerReason>(["mention", "bot-mention", "dm"]);

/**
 * Should a deep answer get the "on it" line first? Explicit calls always do. An untagged "followup" does too when it
 * replies straight to the bot's last line in the thread (the asker is clearly waiting on it; minutes of silence read as
 * being ignored). Never for the owner's own lines (the bot posts as him) nor for "thread"/"question", where the answer
 * model often <skip/>s and an orphan "넵 확인해볼게요" would be left behind.
 */
export function wantsAck(input: Pick<RespondInput, "reason" | "requester" | "messageTs" | "thread">, ownerId: string): boolean {
  if (EXPLICIT.has(input.reason)) return true;
  if (input.reason !== "followup" || input.requester === ownerId) return false;
  const before = input.thread.filter((t) => Number(t.ts) < Number(input.messageTs));
  const prev = before.reduce<ThreadLine | undefined>((a, t) => (!a || Number(t.ts) > Number(a.ts) ? t : a), undefined);
  return Boolean(prev?.isBot);
}
/** "<@U123|name> 리뷰해줘" → "리뷰해줘". */
export const stripMentions = (s: string) => s.replace(/<@[A-Z0-9]+(?:\|[^>]*)?>/g, "").trim();

export type TextFormat = "mrkdwn" | "markdown";

export interface RespondInput {
  channel: string;
  threadTs: string;
  messageTs: string;
  requester: string; // Slack user id of the asker
  reason: TriggerReason;
  thread: ThreadLine[];
  /** Posts a short "on it" line right away (deep questions only); the full answer follows. */
  ack?: (text: string) => Promise<unknown>;
  /** The owner already replied after this message in its thread or DM (trigger.ts ownerAnsweredAfter): mark it seen
   *  and stay out. */
  ownerAnswered?: boolean;
}

export interface OutPost {
  text: string;
  /** Set on an approval prompt: after posting, bind its ts with `bind <approvalId> <ts>`. */
  approvalId?: string;
}

export interface RespondResult {
  status: "posted" | "skipped" | "duplicate" | "refused" | "error";
  posts: OutPost[];
  note?: string;
  /** How the answer was made (for the activity log): router decision and model. */
  route?: string;
  model?: string;
  /** The answering model run's reported cost (the activity log / dashboard show it as an estimate). */
  costUsd?: number;
}

/** Hands a PR review request to whoever runs reviews (poll.ts). ok:false carries the reason to post. */
export type ReviewRequestHandler = (req: {
  repo: string;
  number: number;
  requester: string;
  channel: string;
  threadTs: string;
  /** What the requester wrote: the review uses it to know what to check first (never as rules). */
  request?: string;
  /** "다시 돌려": run the analysis again even for an already reviewed commit. */
  force?: boolean;
}) => { ok: true } | { ok: false; reason: string };

export class Core {
  readonly approvals: Approvals;
  /** Set by the front-end that runs PR reviews; without it review requests are declined politely. */
  onReviewRequest?: ReviewRequestHandler;
  private readonly seen = new SeenSet();
  /** Each pack's actions, bound to this config. */
  private readonly handlers = new Map<string, ActionHandler>();
  private readonly ttlMs: number;
  /** DRY_RUN=1 (or shadow): the pack's execute runs as a dry run. */
  private readonly dryRun: boolean;
  /** Shadow: approvals whose would-be decision this process has already recorded (never repeated every tick). */
  private readonly shadowLogged = new Set<string>();

  constructor(
    private readonly cfg: Config,
    readonly approverUserId = env("APPROVER_USER_ID"),
    private readonly approverName = process.env.APPROVER_NAME || "the bot owner",
    /** relay posts through the Slack MCP (standard markdown); socket mode posts mrkdwn. */
    private readonly format: TextFormat = "mrkdwn",
    /**
     * Shadow (poll.ts; wave 2, lead decision L8 — the Swift bot does the same): nothing leaves the machine and no
     * approval changes. An approved, rejected, owner-requested or auto-run action never reaches the pack's execute —
     * not even as a dry run — and its record stays as it is (a pending one stays pending, so the live bot acts on it, or
     * expires it, later). The would-be decision is recorded once per approval per process: an `action` activity line
     * with status "shadow", and approvalText.shadowSkipped, which post() writes to state/shadow.log. Expiry runs as
     * usual. DRY_RUN=1 alone (live) still runs execute as a dry run.
     */
    private readonly shadow = false,
  ) {
    this.dryRun = process.env.DRY_RUN === "1" || shadow;
    this.ttlMs = approvalControls(cfg).ttlMin * 60_000;
    this.approvals = new Approvals(this.ttlMs, undefined, undefined, actionKey);
    for (const p of packs) if (p.actions) this.handlers.set(p.name, p.actions(cfg));
  }

  /** The pack handler for an action (packs registered after this Core started get theirs on first use). */
  private handler(a: PackAction): ActionHandler | undefined {
    const p = actionPack(a.type);
    if (!p?.actions) return undefined;
    let h = this.handlers.get(p.name);
    if (!h) {
      h = p.actions(this.cfg);
      this.handlers.set(p.name, h);
    }
    return h;
  }

  private out(text: string): string {
    // No visible marker: poll.ts records every post (posted.ts) as the loop guard, and Slack itself shows
    // "Claude로 보냄" under each one.
    return redact(this.format === "markdown" ? toMarkdown(text) : text);
  }

  async respond(input: RespondInput): Promise<RespondResult> {
    if (!this.seen.claim(`${input.channel}:${input.messageTs}`)) return { status: "duplicate", posts: [] };
    // He already answered it himself: his reply stands (claimed above, so the next tick does not retry it).
    if (input.ownerAnswered) {
      log("answer", `주인이 이미 답함 · 건너뜀 ${input.channel} ${input.messageTs}`);
      return { status: "skipped", posts: [], note: "owner-answered" };
    }
    const convo = input.thread.map((t) => `${t.isBot ? "(bot) " : t.otherBot ? "(other bot) " : ""}${t.user}: ${t.text}`).join("\n");

    // 1) scope gate (tool-less, fails closed) and, in parallel, the router: how much thinking this needs
    const [verdict, route] = await Promise.all([
      classifyScope(convo, this.approverName),
      routeQuestion(convo, this.approverName, this.cfg.answer.routerModel),
    ]);
    if (verdict !== "in_scope") {
      log("scope", `${verdict} ${input.channel} ${input.messageTs}`);
      // Passive triggers (channel questions, DMs) never get a refusal posted: just stay silent.
      if (PASSIVE.has(input.reason)) return { status: "skipped", posts: [], note: verdict };
      return {
        status: "refused",
        posts: [{ text: this.out(verdict === "personal" ? REFUSAL_PERSONAL : REFUSAL_OFF_TOPIC) }],
        note: verdict,
      };
    }

    // 2) a deep answer takes minutes: when someone called the owner directly, say "on it" first (not awaited)
    const deep = route.route === "deep";
    const ackP =
      deep && input.ack && wantsAck(input, this.approverUserId)
        ? input.ack(this.out(route.ack || "넵 확인해볼게요")).catch((e) => log("answer", "확인 메시지 실패:", (e as Error).message.slice(0, 160)))
        : Promise.resolve();

    // 3) answer from repos + knowledge only: quick → lighter model; deep → strongest model, high effort
    const heads = await syncRepos(this.cfg.repos, this.cfg.repoMaxAgeSec);
    let raw: string;
    let costUsd: number | undefined;
    try {
      const a = this.cfg.answer;
      const r = await runClaude({
        prompt: buildAnswerPrompt(input.thread, heads, input.reason, this.approverName, ownerVoiceSamples(10)),
        systemPrompt: ANSWER_SYSTEM_PROMPT,
        model: deep ? a.model : a.quickModel,
        effort: deep ? a.deepEffort : a.quickEffort,
        timeoutSec: a.timeoutSec,
        tools: ["Read", "Grep", "Glob"],
        packTools: true,
      });
      raw = r.text;
      costUsd = r.costUsd;
      log("answer", `${input.messageTs} ${route.route}(${deep ? a.model : a.quickModel}) cost=$${r.costUsd?.toFixed(3) ?? "?"}`);
      await ackP; // the "on it" line always lands before the answer
    } catch (e) {
      log("answer", "claude 실패:", (e as Error).message);
      if (PASSIVE.has(input.reason)) return { status: "error", posts: [] };
      return { status: "error", posts: [{ text: this.out(answerText.error) }] };
    }
    const parsed = parseAnswer(raw);
    if (parsed.skip) return { status: "skipped", posts: [], costUsd };

    // 3) output gate
    if (containsPrivateTerm(`${parsed.reply}\n${JSON.stringify(parsed.intents ?? [])}\n${JSON.stringify(parsed.review ?? {})}`, privateTerms())) {
      log("scope", `private term blocked ${input.messageTs}`);
      return { status: "refused", posts: [{ text: this.out(REFUSAL_PERSONAL) }], note: "private-term", costUsd };
    }

    // A PR review runs in the background; if it can't be queued, say why instead of "starting…".
    if (parsed.review) {
      const asked = input.thread.find((t) => t.ts === input.messageTs)?.text ?? "";
      const req = {
        repo: parsed.review.repo,
        number: parsed.review.number,
        requester: input.requester,
        channel: input.channel,
        threadTs: input.threadTs,
        request: stripMentions(asked).slice(0, 1000),
        force: parsed.review.rerun,
      };
      const r = this.onReviewRequest?.(req) ?? { ok: false as const, reason: "PR 리뷰는 지금 이 경로로는 못 해요." };
      log("review", `요청 ${req.repo}#${req.number} → ${r.ok ? "접수" : `거절 (${r.reason})`}`);
      if (!r.ok) return { status: "posted", posts: [{ text: this.out(answerText.reviewDeclined(r.reason)) }], note: "review-declined", costUsd };
    }

    const posts: OutPost[] = [];
    // No automatic "기준: repo@sha" footer any more: code/design answers carry a short "(기준 <sha>)" themselves.
    // Old footers copied from earlier replies in the thread are still dropped.
    const body = styleGuard(parsed.reply.replace(/^\s*_?\*?기준:.*$/gm, "")).trimEnd();
    if (body) posts.push({ text: this.out(this.format === "mrkdwn" ? toMrkdwn(body) : body) });
    if (parsed.intentError) log("answer", "action 무시:", parsed.intentError);
    // Several actions run one after another, in order (each is its own tx and result line).
    for (const intent of parsed.intents ?? []) posts.push(await this.proposal(input, intent));
    return { status: "posted", posts, route: route.route, model: deep ? this.cfg.answer.model : this.cfg.answer.quickModel, costUsd };
  }

  private async proposal(input: RespondInput, intent: PackAction): Promise<OutPost> {
    const h = this.handler(intent);
    if (!h) return { text: this.out(approvalText.notExecuted("-")) }; // parseAnswer only yields actions a pack handles
    // Already done (or running) in this thread: say so instead of a second attempt that fails its preflight.
    const same = this.approvals.recentSame(intent, input.threadTs);
    if (same) {
      log("approve", `#${same.id}와 같은 요청이라 다시 보내지 않음: ${describeAction(intent)}`);
      return { text: this.out(h.alreadyDone(same.id, same.status === "done" ? same.result : undefined)) };
    }
    const problems = h.policy(intent, this.approvals.spentToday(utcDay()));
    if (problems.length) return { text: this.out(approvalText.policyBlocked(problems)) };
    const notReady = h.notReady(intent);
    if (notReady) return { text: this.out(notReady) };
    const pre = await h.preflight(intent);
    const record = {
      intent,
      summary: describeAction(intent),
      amount: actionAmount(intent),
      channel: input.channel,
      threadTs: input.threadTs,
      requestMsgTs: input.messageTs,
      approvalMsgTs: "",
      requester: input.requester,
    };
    // The owner asking is the approval: execute right away (same policy + preflight in execute()). A pack may run
    // anyone's request right away too (h.autoExecute), e.g. on a network where nothing has real value.
    if (input.requester === this.approverUserId || h.autoExecute(intent)) {
      const auto = this.approvals.create(record); // approvalMsgTs "": never listed as pending, nothing to react to
      log("approve", `#${auto.id} 소유자 요청이라 바로 실행: ${describeAction(intent)}`);
      return (await this.execute(auto.id)) ?? { text: this.out(approvalText.notExecuted(auto.id)) };
    }
    const a = this.approvals.create(record);
    return {
      approvalId: a.id,
      text: this.out(h.approvalRequest({ id: a.id, requester: input.requester, action: intent, preflight: pre, dryRun: this.dryRun })),
    };
  }

  bind(id: string, approvalMsgTs: string): boolean {
    return this.approvals.bindMessage(id, approvalMsgTs);
  }

  /**
   * Decides a pending approval from the reactions on its approval message. Only reactions by the
   * approver count; the caller passes what Slack reports and code makes the decision.
   */
  async decide(id: string, reactions: { name: string; users: string[] }[]): Promise<OutPost | null> {
    const a = this.approvals.get(id);
    if (!a || a.status !== "pending") return null;
    const by = (emoji: string) =>
      reactions.some((r) => r.name.split("::")[0] === emoji && r.users.includes(this.approverUserId));
    const c = approvalControls(this.cfg);
    if (by(c.rejectEmoji)) {
      if (this.shadow) return this.shadowDecision(a, "거절(❌)");
      return this.approvals.reject(id) ? { text: this.out(approvalText.rejected(id)) } : null;
    }
    if (by(c.approveEmoji)) return this.execute(id);
    if (Date.now() - a.createdAt > this.ttlMs) {
      this.approvals.claimForExecution(id); // marks expired
      return { text: this.out(approvalText.expired(id)) };
    }
    return null;
  }

  /** Shadow: the would-be decision, recorded once per approval per process; the record is not touched. */
  private shadowDecision(a: Approval, decision: string): OutPost | null {
    if (this.shadowLogged.has(a.id)) return null;
    this.shadowLogged.add(a.id);
    const text = a.summary ?? JSON.stringify(a.intent);
    activity({ kind: "action", channel: a.channel, threadTs: a.threadTs, status: "shadow", requester: a.requester, text, note: decision });
    log("approve", `#${a.id} shadow 모드라 ${decision} 처리 안 함 (기록 그대로): ${text}`);
    return { text: this.out(approvalText.shadowSkipped(a.id)) };
  }

  /** The single execution claim and the pack's run. Shadow: no claim, no pack call, no status change (shadowDecision). */
  private async execute(id: string): Promise<OutPost | null> {
    if (this.shadow) {
      const a = this.approvals.get(id);
      if (!a) return null;
      return this.shadowDecision(a, a.approvalMsgTs ? "승인(✅)" : "바로 실행(주인 요청·자동)");
    }
    const claimed = this.approvals.claimForExecution(id);
    if (claimed === null) return null;
    if (claimed === "expired") return { text: this.out(approvalText.expired(id, false)) };
    const a = claimed;
    const text = describeAction(a.intent);
    try {
      const h = this.handler(a.intent);
      if (!h) throw new Error(`이 설치에는 ${a.intent.type} 실행기가 없어요`);
      const r = await h.execute(a.intent, { id, dryRun: this.dryRun, spentToday: this.approvals.spentToday(utcDay()) });
      if (r.spent) this.approvals.addSpent(utcDay(), r.spent);
      this.approvals.finish(id, r.status, r.result);
      if (r.activity) activity({ kind: "action", channel: a.channel, threadTs: a.threadTs, status: r.activity.status, requester: a.requester, text, url: r.activity.url });
      return { text: this.out(r.text) };
    } catch (e) {
      this.approvals.finish(id, "failed", (e as Error).message);
      activity({ kind: "action", channel: a.channel, threadTs: a.threadTs, status: "failed", requester: a.requester, text, note: (e as Error).message.slice(0, 200) });
      return { text: this.out(approvalText.failed(id, (e as Error).message)) };
    }
  }
}
