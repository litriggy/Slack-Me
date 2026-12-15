/**
 * state/activity.jsonl — what the bot did, one JSON object per line, for the SlackMe menu bar app (macOS).
 *   post    — every Slack message it sent (text included: it is already in Slack)
 *   answer  — every message it handled and the outcome (the question text only when it answered or refused it;
 *             a skipped message, e.g. two people talking in a DM, leaves metadata only)
 *   review  — PR review milestones (queued, finished, posted to GitHub …)
 *   action  — pack actions run through the approval flow (core.ts)
 *   boot    — the poller started (carries the owner's id + name, so the viewer can show <@owner> as a name)
 * Local only (mode 600, in the 700 state dir), rotated at ~4 MB.
 */
import fs from "node:fs";
import path from "node:path";
import { STATE_DIR } from "./config.ts";

export const ACTIVITY_FILE = path.join(STATE_DIR, "activity.jsonl");
const MAX_BYTES = 4 * 1024 * 1024;

export type ActivityKind = "post" | "answer" | "review" | "action" | "boot";

export interface ActivityEvent {
  kind: ActivityKind;
  channel?: string;
  threadTs?: string;
  ts?: string; // the posted message's ts (post) or the handled message's ts (answer)
  status?: string;
  reason?: string; // trigger reason (answer)
  route?: string; // quick | deep (answer)
  model?: string;
  requester?: string; // display name of who asked
  user?: string; // their Slack user id (lets the viewer turn <@U…> mentions into names)
  text?: string; // what was sent (post) / what was asked (answer, only when answered or refused)
  note?: string;
  repo?: string;
  number?: number;
  url?: string;
  shadow?: boolean;
  /** answer: ms from the question's Slack ts to this answer's first post / to all posts sent. */
  firstMs?: number;
  doneMs?: number;
  /** answer: what the answering `claude -p` reported (notional under an OAuth token; gemini not included). */
  costUsd?: number;
}

export function activity(e: ActivityEvent): void {
  try {
    fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
    if (fs.existsSync(ACTIVITY_FILE) && fs.statSync(ACTIVITY_FILE).size > MAX_BYTES)
      fs.renameSync(ACTIVITY_FILE, path.join(STATE_DIR, "activity.1.jsonl"));
    // A top-level post has threadTs "": store it as absent, so links never get an empty thread_ts.
    const line = JSON.stringify({
      t: new Date().toISOString(),
      ...e,
      threadTs: e.threadTs || undefined,
      ts: e.ts || undefined,
      text: e.text?.slice(0, 4000),
    });
    fs.appendFileSync(ACTIVITY_FILE, `${line}\n`, { mode: 0o600 });
  } catch {
    /* the activity log is best effort: never break the bot over it */
  }
}
