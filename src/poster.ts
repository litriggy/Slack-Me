import { guardHook, HOOKS } from "./hookcmd.ts";
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { ROOT, STATE_DIR } from "./config.ts";
import { connectorEnv } from "./connector-env.ts";
import { enqueue } from "./outbox.ts";

/**
 * Posts a thread reply through the claude.ai Slack MCP (as the owner's account).
 *
 * The text is decided by Core before this runs. The posting model only shuttles it, and a
 * PreToolUse hook (send-guard) lets slack_send_message through only when channel, thread and text
 * match the outbox entry exactly. No other tool is allowed in this run.
 */

const SETTINGS = JSON.stringify({
  hooks: {
    PreToolUse: [
      { matcher: "mcp__claude_ai_Slack__.*", hooks: [guardHook(HOOKS.send)] },
    ],
  },
});

/** Only a real message permalink counts; a bare ts in prose could be the thread parent. */
export function linkToTs(s: string, threadTs?: string): string | undefined {
  const m = s.match(/\/archives\/[CDG][A-Z0-9]+\/p(\d{10})(\d{6})/);
  const ts = m ? `${m[1]}.${m[2]}` : undefined;
  return ts && ts !== threadTs ? ts : undefined;
}

export async function postViaMcp(
  channel: string,
  threadTs: string,
  text: string,
  model = "haiku",
  verifyOnly = false,
): Promise<string | undefined> {
  enqueue(channel, threadTs, text);
  const prompt = [
    "Call mcp__claude_ai_Slack__slack_send_message exactly once with these arguments and nothing else:",
    `channel_id: ${channel}`,
    threadTs ? `thread_ts: ${threadTs}` : "thread_ts: (do NOT set it — this is a top-level message in the conversation)",
    "message: the text between <<<MSG and MSG>>> below, byte for byte (no edits, no trimming of inner lines).",
    "Then output only the message link the tool returns.",
    "<<<MSG",
    text,
    "MSG>>>",
  ].join("\n");
  const args = [
    "-p",
    "--model",
    model,
    "--output-format",
    "json",
    "--permission-mode",
    "dontAsk",
    "--allowedTools",
    "mcp__claude_ai_Slack__slack_send_message",
    "--disallowedTools",
    "Bash",
    "Read",
    "Grep",
    "Glob",
    "LS",
    "Write",
    "Edit",
    "NotebookEdit",
    "WebFetch",
    "WebSearch",
    "Agent",
    "Task",
    "--settings",
    SETTINGS,
    "--setting-sources",
    "project",
    "--no-session-persistence",
  ];
  return new Promise((resolve, reject) => {
    // Runs with the owner's normal HOME: the claude.ai connector needs the logged-in account.
    // cwd is an EMPTY dir (state/mcp, as in mcpfetch.ts): no project files or instructions get picked up, and the
    // private state files (activity log with DM text, owner memory) are not under it. It used to be state/ itself,
    // where Grep/Glob — allowed by default for files under cwd — could have reached them.
    const env = connectorEnv(verifyOnly ? { SEND_GUARD_VERIFY: "1" } : {});
    const cwd = path.join(STATE_DIR, "mcp");
    fs.mkdirSync(cwd, { recursive: true, mode: 0o700 });
    const p = spawn("claude", args, { cwd, env });
    let out = "";
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (out += d));
    const t = setTimeout(() => p.kill("SIGTERM"), 120_000);
    p.on("close", () => {
      clearTimeout(t);
      try {
        const j = JSON.parse(out.trim().split("\n").at(-1) ?? "");
        if (j.is_error) return reject(new Error(String(j.result).slice(0, 300)));
        const ts = linkToTs(String(j.result ?? ""), threadTs);
        if (!ts) return reject(new Error(`전송 확인 불가: ${String(j.result ?? "").slice(0, 300)}`));
        resolve(ts);
      } catch {
        reject(new Error(`MCP 전송 실패: ${out.slice(0, 300)}`));
      }
    });
    p.stdin.end(prompt);
  });
}
