/**
 * The bot's own Slack posts, recognised without a visible marker (posts no longer start with the 🤖 prefix).
 *
 * Every post appends one line to state/posted.jsonl (O_APPEND: safe across the poll and review-worker processes): its
 * ts when the send returned one, and a fingerprint of its text for when it did not. Reads come back through a small
 * model that retypes the text (mcpfetch.ts), so an invisible marker would not survive; the fingerprint keeps letters
 * and digits only, which does. Posts from before the change still carry the old prefix and are recognised by it.
 *
 * This is the loop guard (never answer or learn from our own posts), so it errs towards "ours".
 */
import fs from "node:fs";
import path from "node:path";
import { STATE_DIR } from "./config.ts";
import { log } from "./state.ts";

const FILE = path.join(STATE_DIR, "posted.jsonl");
const KEEP_MS = 60 * 24 * 3600_000;
/** A text match counts only near the post's time: a week, or a day for short lines ("넵확인해볼게요"). The ts match
 *  has no such limit. */
const MIN_FP = 12;
const NEAR_MS = 24 * 3600_000;
const WEEK_MS = 7 * NEAR_MS;

type Entry = { at: number; channel: string; ts?: string; fp: string };

/** The marker every post used to carry. Quotes and formatting may prefix it, and :robot_face: may come back as 🤖. */
export function hasLegacyMarker(text: string): boolean {
  const head = text.replace(/^[\s>]+/, "").replace(/^[*_~]+/, "");
  return head.startsWith(":robot_face:") || head.startsWith("🤖") || text.slice(0, 200).includes("[ambient-cs 자동응답]");
}

/** Letters and digits only, lower-cased, from the start: survives links, mentions, emoji and markup being retyped. */
export function fingerprint(text: string): string {
  return text
    .replace(/^[\s>]*(:robot_face:|🤖)\s*/u, "")
    .replace(/<(?:https?|mailto):[^|>]*\|([^>]*)>/g, "$1")
    .replace(/<[@#!][^>]*>/g, " ")
    .replace(/:[a-z0-9_+'-]+:/g, " ")
    .normalize("NFC")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, "")
    .slice(0, 80);
}

/** ts by channel (a ts is unique only within its channel), ts alone for callers that don't know the channel. */
type Index = { stamp: string; ts: Set<string>; tsAny: Set<string>; fp: Map<string, number[]> };
let cache: Index | null = null;

function load(): Index {
  let st: fs.Stats;
  try {
    st = fs.statSync(FILE);
  } catch {
    return { stamp: "", ts: new Set(), tsAny: new Set(), fp: new Map() };
  }
  const stamp = `${st.mtimeMs}:${st.size}`;
  if (cache?.stamp === stamp) return cache;
  const cutoff = Date.now() - KEEP_MS;
  const ts = new Set<string>();
  const tsAny = new Set<string>();
  const fp = new Map<string, number[]>();
  for (const line of fs.readFileSync(FILE, "utf8").split("\n")) {
    if (!line) continue;
    try {
      const e = JSON.parse(line) as Entry;
      if (e.at < cutoff) continue;
      if (e.ts) {
        ts.add(`${e.channel}:${e.ts}`);
        tsAny.add(e.ts);
      }
      if (e.fp) {
        const key = `${e.channel}:${e.fp}`;
        fp.set(key, [...(fp.get(key) ?? []), e.at]);
      }
    } catch {
      /* a torn line: skip it */
    }
  }
  cache = { stamp, ts, tsAny, fp };
  return cache;
}

/** Called just BEFORE every send with no ts (a send can land on Slack yet fail to return its ts), and again after it
 *  with the ts when one came back. */
export function rememberPost(channel: string, ts: string | undefined, text: string): void {
  const e: Entry = { at: Date.now(), channel, ...(ts ? { ts } : {}), fp: fingerprint(text) };
  try {
    fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
    fs.appendFileSync(FILE, `${JSON.stringify(e)}\n`, { mode: 0o600 });
    compactSometimes();
  } catch (err) {
    // Never fail a send over this, but say so: without the record this post would look like the owner's own message.
    log("posted", `기록 실패 (${channel}): ${(err as Error).message.slice(0, 160)}`);
  }
}

/** One of THIS bot's own posts: from the owner's account (the bot posts as him), it carries the 🤖 marker, or its ts was
 *  recorded, or its text matches a post recorded in that channel around that time. A marked post from anyone else is
 *  another person's SlackMe (shared installs mark their posts): not ours — see isBotPost. */
export function isOwnPost(m: { text: string; ts?: string; channel?: string; user?: string }, ownerId?: string): boolean {
  if (hasLegacyMarker(m.text)) return !ownerId || !m.user || m.user === ownerId;
  if (ownerId && m.user && m.user !== ownerId) return false;
  const idx = load();
  if (m.ts && (m.channel ? idx.ts.has(`${m.channel}:${m.ts}`) : idx.tsAny.has(m.ts))) return true;
  if (!m.channel) return false;
  const f = fingerprint(m.text);
  if (!f) return false;
  const times = idx.fp.get(`${m.channel}:${f}`);
  if (!times) return false;
  const at = m.ts ? Number(m.ts) * 1000 : Date.now();
  const window = f.length >= MIN_FP ? WEEK_MS : NEAR_MS;
  return times.some((t) => Math.abs(t - at) < window);
}

/** Any SlackMe bot's post — ours, or a marked one from another person's install. Never answered, never team knowledge. */
export function isBotPost(m: { text: string; ts?: string; channel?: string; user?: string }, ownerId?: string): boolean {
  return hasLegacyMarker(m.text) || isOwnPost(m, ownerId);
}

/** Keeps the file small: past 1 MB, rewrite it with the last 60 days only. */
function compactSometimes(): void {
  const st = fs.statSync(FILE);
  if (st.size < 1_000_000) return;
  const cutoff = Date.now() - KEEP_MS;
  const keep = fs
    .readFileSync(FILE, "utf8")
    .split("\n")
    .filter((l) => {
      try {
        return l && (JSON.parse(l) as Entry).at >= cutoff;
      } catch {
        return false;
      }
    });
  const tmp = `${FILE}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, keep.length ? `${keep.join("\n")}\n` : "", { mode: 0o600 });
  fs.renameSync(tmp, FILE);
}
