/**
 * Shell commands for the Claude Code hooks the bot hands to its `claude` runs.
 *
 * Every part is an absolute, quoted path, so a hook still starts when the code sits in a folder with spaces (a shared
 * install lives inside an app bundle) and needs no `node` on PATH: the node running the bot runs the hook, with tsx
 * loaded by file URL. A guard (PreToolUse) fails CLOSED: Claude Code blocks a call only on exit 2, so any other exit —
 * a crash, a node that cannot start, a missing file — is turned into 2 by the shell. A hook that times out (or whose
 * shell is killed) never exits at all: Claude Code then lets the call through unless the hook entry says
 * `onFailure: "block"`, so every guard entry is built by guardHook() and carries it.
 *
 * selfCheckGuards() runs each guard the way Claude Code does at boot, and checks that the installed Claude Code knows
 * `onFailure`; poll.ts refuses to post (shadow) if a guard would let through what it must block, or block what it must
 * let through, or if the CLI is too old (or its version unreadable).
 */
import { spawnSync } from "node:child_process";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { ROOT } from "./config.ts";
import { sandboxEnv } from "./claude.ts";
import { connectorEnv } from "./connector-env.ts";

export const HOOKS = {
  send: path.join(ROOT, "src", "hooks", "send-guard.ts"),
  docs: path.join(ROOT, "src", "hooks", "docs-guard.ts"),
  site: path.join(ROOT, "src", "hooks", "site-guard.ts"),
  siteResult: path.join(ROOT, "src", "hooks", "site-result.ts"),
  reviewBash: path.join(ROOT, "src", "hooks", "review-bash-guard.ts"),
};

const TSX_LOADER = pathToFileURL(path.join(ROOT, "node_modules", "tsx", "dist", "loader.mjs")).href;

/** POSIX shell single quotes. */
export function shq(s: string): string {
  return `'${s.replace(/'/g, `'\\''`)}'`;
}

/** `node --import <tsx> <script> [args…]`, every part quoted; for hooks that cannot block (PostToolUse). */
export function nodeScript(script: string, args: string[] = []): string {
  return [process.execPath, "--import", TSX_LOADER, script, ...args].map(shq).join(" ");
}

/** A PreToolUse guard: the call goes through only if the guard itself exits 0. */
export function guardCommand(script: string, args: string[] = []): string {
  return `${nodeScript(script, args)} || exit 2`;
}

/** The settings entry for a PreToolUse guard. `onFailure: "block"`: a guard that times out or is killed blocks too. */
export function guardHook(script: string, args: string[] = []): { type: "command"; command: string; timeout: number; onFailure: "block" } {
  return { type: "command", command: guardCommand(script, args), timeout: 120, onFailure: "block" };
}

/** The first Claude Code release that honours `onFailure` on a hook entry. */
export const MIN_CLAUDE_VERSION: readonly [number, number, number] = [2, 1, 295];

/** "2.1.346 (Claude Code)" → [2, 1, 346]; null when the text has no x.y.z version. */
export function parseClaudeVersion(text: string | null | undefined): [number, number, number] | null {
  const m = /(\d+)\.(\d+)\.(\d+)/.exec(text ?? "");
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
}

/** Numeric compare, part by part: is `v` the same as or newer than `min`? */
export function versionAtLeast(v: readonly number[], min: readonly number[]): boolean {
  for (let i = 0; i < min.length; i++) if ((v[i] ?? 0) !== min[i]) return (v[i] ?? 0) > min[i];
  return true;
}

/** `claude --version`, resolved through PATH like every other `claude` run of the bot (prints the version, no API call). */
export function claudeVersionText(): string | null {
  const r = spawnSync("claude", ["--version"], { env: connectorEnv(), encoding: "utf8", timeout: 30_000, stdio: ["ignore", "pipe", "ignore"] });
  return r.status === 0 ? r.stdout : null;
}

/** Run a hook command as Claude Code does (a shell, the event JSON on stdin) → its exit code (-1: killed/timeout). */
export function runHook(command: string, event: unknown, env: NodeJS.ProcessEnv = connectorEnv(), timeoutMs = 30_000): number {
  const r = spawnSync("/bin/sh", ["-c", command], {
    input: JSON.stringify(event),
    env,
    timeout: timeoutMs,
    stdio: ["pipe", "ignore", "ignore"],
  });
  return r.status ?? -1;
}

/**
 * Each guard must block what it must block (exit 2) and pass what it must pass (exit 0), run from where it really
 * runs, and Claude Code must be new enough to honour `onFailure: "block"`. Side-effect free: the blocked send is
 * refused before the outbox is touched. Returns the problems (Korean). `claudeVersion` replaces the CLI call (tests).
 */
export function selfCheckGuards(o: { claudeVersion?: () => string | null } = {}): string[] {
  const problems: string[] = [];
  const expect = (what: string, got: number, want: number) => {
    if (got !== want) problems.push(`${what}: 종료 코드 ${got} (기대 ${want})`);
  };
  const send = guardCommand(HOOKS.send);
  expect("send-guard 읽기 허용", runHook(send, { tool_name: "mcp__claude_ai_Slack__slack_read_channel", tool_input: {} }), 0);
  expect(
    "send-guard 전송 차단",
    runHook(send, { tool_name: "mcp__claude_ai_Slack__slack_send_message", tool_input: { channel_id: "U000SELFCHECK", message: "self-check" } }),
    2,
  );
  const bash = guardCommand(HOOKS.reviewBash);
  const sandbox = sandboxEnv(); // the env the review run (and so its hook) really has
  expect("review-bash-guard 읽기 허용", runHook(bash, { tool_name: "Bash", tool_input: { command: "git log -1" } }, sandbox), 0);
  expect("review-bash-guard 차단", runHook(bash, { tool_name: "Bash", tool_input: { command: "rm -rf /" } }, sandbox), 2);
  expect("가드가 못 뜰 때 차단", runHook(`${shq(path.join(ROOT, "no such node"))} || exit 2`, {}), 2);
  const min = MIN_CLAUDE_VERSION.join(".");
  const v = parseClaudeVersion((o.claudeVersion ?? claudeVersionText)());
  if (!v) problems.push(`claude 버전을 읽지 못함 (가드의 onFailure:block에 ${min} 이상 필요)`);
  else if (!versionAtLeast(v, MIN_CLAUDE_VERSION)) problems.push(`claude ${v.join(".")}는 가드의 onFailure:block을 모름 (${min} 이상 필요)`);
  return problems;
}
