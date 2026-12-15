/** Decides whether a Slack message deserves an answer. Pure except isOwnPost, which reads state/posted.jsonl. */
import { hasLegacyMarker, isBotPost, isOwnPost } from "./posted.ts";

export interface IncomingMessage {
  channel: string;
  channelType?: string; // "channel" | "group" | "im" | "mpim"
  user?: string;
  botId?: string;
  subtype?: string;
  text: string;
  ts: string;
  threadTs?: string;
}

export interface TriggerPolicy {
  /** Hard allowlist of channels. Anything else is ignored, mentions included. */
  channels: string[];
  approverUserId: string; // whose mention we answer (the principal)
  botUserId: string;
  questionChannels: string[];
  /** Answer 1:1 DMs sent to the approver. Group DMs (mpim) are never answered. */
  allowDMs: boolean;
  /** "channel:threadTs" of threads the bot replied in recently: replies there continue the conversation. */
  activeThreads?: Set<string>;
}

/**
 * thread: a reply (no @) by someone else in a thread the owner is part of — answered only if the
 * answer model judges it is addressed to the owner. Resolved in the poll loop (needs thread data).
 */
export type TriggerReason = "mention" | "bot-mention" | "question" | "dm" | "followup" | "thread";

/** 1:1 DM conversation ids start with D (search results carry no channel_type, only the id). */
export function isDmChannel(id: string, type?: string): boolean {
  return type === "im" || /^D[A-Z0-9]{6,}$/.test(id);
}

const ALLOWED_SUBTYPES = new Set([undefined, "", "thread_broadcast", "file_share"]);

/** What every reply the bot posted used to start with (posts are unmarked now; see posted.ts). */
export const BOT_PREFIX = ":robot_face:";
/** The old marker only (text alone). The loop guard is `isOwnPost` (posted.ts), which also knows unmarked posts. */
export function isBotReply(text: string): boolean {
  return hasLegacyMarker(text);
}

const QUESTION_RE =
  /[?？]|(나요|까요|가요|인가|있나|없나|되나|하나요|되나요|인가요|일까|ㄴ가요|알려\s*주|궁금|어떻게|왜|언제|어디|누가|무엇|뭐|방법|가능\s*(한가|할까|해요|하나))/;

export function looksLikeQuestion(text: string): boolean {
  const stripped = text.replace(/<[^>]+>/g, " ").trim();
  if (stripped.length < 4) return false;
  return QUESTION_RE.test(stripped);
}

/** Matches <@U123> and the labelled form <@U123|Name> that the Slack MCP returns. */
export function mentions(text: string, userId: string): boolean {
  if (!userId) return false;
  return new RegExp(`<@${userId}(\\|[^>]*)?>`).test(text);
}

/**
 * Untagged thread replies that triggerReason can't judge alone (it has no thread data). Pure:
 * - someone else replying in a thread the owner is part of → "thread" (answer model decides if it
 *   is really addressed to the owner, otherwise <skip/>)
 * - the owner replying right after the bot's own question in a bot thread → "followup"
 *   (otherwise the owner is talking to colleagues and the bot stays out of it)
 */
export function threadReason(o: {
  authorIsOwner: boolean;
  text: string;
  ts?: string;
  channel?: string;
  ownerInThread: boolean;
  botActiveInThread: boolean;
  previousIsBot: boolean;
}): TriggerReason | null {
  // Only his account posts ours; anyone else's text counts as ours only with the old marker (e.g. a quoted bot reply).
  if (o.authorIsOwner ? isOwnPost({ text: o.text, ts: o.ts, channel: o.channel }) : hasLegacyMarker(o.text)) return null;
  if (!o.authorIsOwner) return o.ownerInThread ? "thread" : null;
  return o.botActiveInThread && o.previousIsBot ? "followup" : null;
}

/**
 * The owner already answered this message himself: a later line of his in its thread or DM, in his own words (bot
 * replies carry the 🤖 prefix and don't count). The bot polls every few minutes, so without this it replies on top of
 * him; his reply stands instead.
 */
export function ownerAnsweredAfter(conv: { ts: string; user: string; text: string; channel?: string }[], messageTs: string, ownerId: string): boolean {
  return conv.some((x) => Number(x.ts) > Number(messageTs) && x.user === ownerId && !isOwnPost(x, ownerId));
}

export function triggerReason(m: IncomingMessage, p: TriggerPolicy): TriggerReason | null {
  if (m.channelType === "mpim") return null; // group DMs: never
  const dm = isDmChannel(m.channel, m.channelType);
  if (dm ? !p.allowDMs : !p.channels.includes(m.channel)) return null;
  if (m.botId) return null;
  if (!m.user || m.user === p.botUserId) return null;
  if (!ALLOWED_SUBTYPES.has(m.subtype)) return null;

  const text = m.text ?? "";
  if (mentions(text, p.botUserId)) return "bot-mention";

  // The bot posts AS the approver, so the approver's messages are ignored — except an explicit
  // self-mention outside DMs (how the owner invokes or tests the bot). Bot replies are excluded by
  // prefix so an approval prompt that @mentions the approver can never re-trigger (no loops).
  if (m.user === p.approverUserId) {
    if (isBotPost({ text, ts: m.ts, channel: m.channel, user: m.user }, p.approverUserId) || dm) return null;
    return mentions(text, p.approverUserId) ? "mention" : null;
  }
  if (isBotPost({ text, ts: m.ts, channel: m.channel, user: m.user }, p.approverUserId)) return null;

  // In a 1:1 DM everything is addressed to the approver; the scope gate decides whether to answer.
  if (dm) return text.replace(/<[^>]+>/g, " ").trim().length >= 2 ? "dm" : null;

  if (mentions(text, p.approverUserId)) return "mention";

  const isTopLevel = !m.threadTs || m.threadTs === m.ts;
  // A reply in a thread the bot is already part of (e.g. answering "which address?") continues it.
  if (!isTopLevel && p.activeThreads?.has(`${m.channel}:${m.threadTs}`)) return "followup";
  if (isTopLevel && p.questionChannels.includes(m.channel) && looksLikeQuestion(text)) return "question";

  return null;
}
