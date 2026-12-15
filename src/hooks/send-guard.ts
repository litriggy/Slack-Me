/**
 * PreToolUse hook for the relay session. Blocks (exit 2) any Slack write that the core did not
 * produce. Matcher: mcp__claude_ai_Slack__.* (all Slack tools); reads are allowed through.
 * Fails closed: Claude Code treats any exit code but 2 as "go ahead", so every error exits 2.
 */
import { loadConfig } from "../config.ts";
import { consume } from "../outbox.ts";

const READS = new Set([
  "slack_search_public_and_private",
  "slack_search_public",
  "slack_read_thread",
  "slack_read_channel",
  "slack_get_reactions",
]);

function block(reason: string): never {
  process.stderr.write(`send-guard: ${reason}`);
  process.exit(2);
}

try {
  let raw = "";
  for await (const c of process.stdin) raw += c;
  const ev = JSON.parse(raw) as { tool_name: string; tool_input: Record<string, unknown> };
  const name = ev.tool_name.replace(/^mcp__claude_ai_Slack__/, "");

  if (READS.has(name)) process.exit(0);
  if (name !== "slack_send_message") block(`${name}은(는) relay에서 허용되지 않습니다`);

  const i = ev.tool_input;
  const channel = String(i.channel_id ?? "");
  const cfg = loadConfig();
  const isDm = /^D[A-Z0-9]{6,}$/.test(channel); // 1:1 DM conversation id (a bare U… user id is refused)
  if (isDm) {
    if (!cfg.trigger.dms) block("DM 응답이 꺼져 있습니다 (config trigger.dms)");
  } else {
    if (!/^[CG]/.test(channel)) block("채널(C…/G…) 또는 DM(D…)이 아닌 곳으로는 보내지 않습니다");
    if (!cfg.trigger.channels.includes(channel)) block(`허용 목록에 없는 채널입니다: ${channel}`);
    if (!i.thread_ts) block("채널에는 스레드 답글(thread_ts)만 허용됩니다");
  }
  if (i.reply_broadcast) block("reply_broadcast는 허용되지 않습니다");
  if (i.draft_id) block("draft_id는 허용되지 않습니다");
  const threadTs = i.thread_ts ? String(i.thread_ts) : "";
  if (process.env.SEND_GUARD_VERIFY === "1") {
    // Dry verification: report whether the text matched, consume nothing, never let it through.
    const { outbox, digest } = await import("../outbox.ts");
    const fs = await import("node:fs");
    const path = await import("node:path");
    const { STATE_DIR } = await import("../config.ts");
    const sha = digest(String(i.message ?? ""));
    const ok = outbox.read().some((e) => !e.used && e.channel === channel && e.threadTs === threadTs && e.sha === sha);
    fs.appendFileSync(path.join(STATE_DIR, "guard-verify.log"), `${new Date().toISOString()} ${ok ? "MATCH" : "MISMATCH"} len=${String(i.message ?? "").length}\n`);
    block(`verify mode (${ok ? "MATCH" : "MISMATCH"}) — not sent`);
  }
  const why = consume(channel, threadTs, String(i.message ?? ""));
  if (why) block(why);
  process.exit(0);
} catch (e) {
  block(`가드 오류라 막았습니다: ${(e as Error).message}`);
}
