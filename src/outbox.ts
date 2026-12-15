import { createHash } from "node:crypto";
import { JsonStore } from "./state.ts";

/**
 * Every message the core decides to post is recorded here. In relay mode a PreToolUse hook
 * (src/hooks/send-guard.ts) lets slack_send_message through ONLY if channel, thread and text match an
 * unused entry exactly — so even a relay model fooled by text inside Slack cannot post anything else.
 */
export interface OutboxEntry {
  channel: string;
  threadTs: string;
  sha: string;
  createdAt: number;
  used: boolean;
}

const TTL_MS = 30 * 60_000;
export const outbox = new JsonStore<OutboxEntry[]>("outbox.json", () => []);

export const digest = (text: string) => createHash("sha256").update(text.trim()).digest("hex");

export function enqueue(channel: string, threadTs: string, text: string): void {
  outbox.update((list) => {
    const now = Date.now();
    const keep = list.filter((e) => !e.used && now - e.createdAt < TTL_MS);
    keep.push({ channel, threadTs, sha: digest(text), createdAt: now, used: false });
    return keep.slice(-200);
  });
}

/** Consumes a matching entry. Returns null if allowed, else the reason to block. */
export function consume(channel: string, threadTs: string | undefined, text: string): string | null {
  let verdict: string | null = "outbox에 없는 메시지입니다 (CLI가 만든 텍스트를 그대로, 같은 채널·스레드로만 보낼 수 있음)";
  outbox.update((list) => {
    const now = Date.now();
    const sha = digest(text);
    const hit = list.find(
      (e) => !e.used && now - e.createdAt < TTL_MS && e.channel === channel && e.threadTs === threadTs && e.sha === sha,
    );
    if (hit) {
      hit.used = true;
      verdict = null;
    }
  });
  return verdict;
}
