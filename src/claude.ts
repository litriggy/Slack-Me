import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { type Config, loadConfig, SANDBOX_HOME, WORKSPACE } from "./config.ts";
import { packMcp } from "./packs.ts";

export interface ClaudeRunOptions {
  prompt: string; // sent on stdin
  systemPrompt: string; // appended to the default system prompt
  model: string;
  timeoutSec: number;
  cwd?: string;
  /** Read-only code tools; empty = no tools at all (pure text task). */
  tools: ("Read" | "Grep" | "Glob")[];
  /** Also give the read-only MCP servers the loaded packs provide for answering runs (pinned to the config). */
  packTools?: boolean;
  /** Reasoning effort (claude --effort). Omitted = the CLI default. */
  effort?: "low" | "medium" | "high" | "xhigh" | "max";
}

export interface ClaudeResult {
  text: string;
  costUsd?: number;
  durationMs?: number;
}

/**
 * Tools that must never be available to a Slack-triggered run. Slack text is written by other
 * people, so the model is treated as untrusted-input-driven: no shell, no writes, no network,
 * no MCP (no Slack/Gmail send), no sub-agents.
 */
const DENIED_TOOLS = [
  "Bash",
  "Edit",
  "Write",
  "MultiEdit",
  "NotebookEdit",
  "WebFetch",
  "WebSearch",
  "Agent",
  "Task",
  "Skill",
  "TodoWrite",
];

/** Secrets inside the working dir that Read/Grep must not touch even though they sit under cwd. */
const SETTINGS = JSON.stringify({
  permissions: {
    deny: [
      "Read(./.env)",
      "Read(./.env.*)",
      "Read(./state/**)",
      "Read(**/*.key)",
      "Read(**/.env)",
      "Grep(./state/**)",
    ],
  },
});

/**
 * Empty HOME for the child: no shell rc, no auto-memory, no personal files from $HOME. (The owner's
 * global CLAUDE.md still loads via cwd walk-up — intended, see WORKSPACE in config.ts.)
 */
export { SANDBOX_HOME };

/**
 * Minimal allow-listed environment. Nothing from the owner's shell (tokens, paths, names) is
 * inherited; auth comes only from ANTHROPIC_API_KEY or CLAUDE_CODE_OAUTH_TOKEN (`claude setup-token`).
 */
export function sandboxEnv(): NodeJS.ProcessEnv {
  return childEnv();
}

function childEnv(): NodeJS.ProcessEnv {
  fs.mkdirSync(path.join(SANDBOX_HOME, ".claude"), { recursive: true, mode: 0o700 });
  const e: NodeJS.ProcessEnv = {
    HOME: SANDBOX_HOME,
    CLAUDE_CONFIG_DIR: path.join(SANDBOX_HOME, ".claude"),
    PATH: process.env.PATH,
    LANG: process.env.LANG ?? "en_US.UTF-8",
    TMPDIR: path.join(SANDBOX_HOME, "tmp"),
    DISABLE_AUTOUPDATER: "1",
    DISABLE_TELEMETRY: "1",
    CLAUDE_CODE_DISABLE_AUTO_MEMORY: "1",
  };
  fs.mkdirSync(e.TMPDIR!, { recursive: true });
  for (const k of ["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_BASE_URL"]) {
    if (process.env[k]) e[k] = process.env[k];
  }
  return e;
}

/** The only paths the answering model may read: the work repos, team records and its guide. */
const READ_SCOPES = ["./repos/**", "./knowledge/**", "./AGENTS.md"];

/**
 * `cfg` (tests) replaces the config file for the pack servers. Only our own read-only servers are ever given: the
 * packs fix every endpoint from config, never from the model.
 */
export function buildClaudeArgs(o: Omit<ClaudeRunOptions, "prompt">, cfg?: Config): string[] {
  const mcp = o.packTools ? packMcp(cfg ?? loadConfig()) : undefined;
  const args = [
    "-p",
    "--output-format",
    "json",
    "--model",
    o.model,
    ...(o.effort ? ["--effort", o.effort] : []),
    "--append-system-prompt",
    o.systemPrompt,
    "--permission-mode",
    "dontAsk",
    "--strict-mcp-config",
    "--mcp-config",
    mcp ? JSON.stringify({ mcpServers: mcp.servers }) : '{"mcpServers":{}}',
    "--settings",
    SETTINGS,
    "--no-session-persistence",
    "--disallowedTools",
    ...DENIED_TOOLS,
    // Pure text tasks (scope gate, digest) get no file tools at all.
    ...(o.tools.length ? [] : ["Read", "Grep", "Glob", "LS"]),
  ];
  // Path-scoped allow rules: a bare "Read" would allow any absolute path on the machine.
  // Under dontAsk, anything not allowed here is denied.
  const allowed = o.tools.flatMap((t) => READ_SCOPES.map((s) => `${t}(${s})`));
  if (mcp) allowed.push(...mcp.allowedTools);
  if (allowed.length) args.push("--allowedTools", ...allowed);
  // --bare skips hooks/plugins/CLAUDE.md discovery but requires API-key auth.
  if (process.env.ANTHROPIC_API_KEY) args.push("--bare");
  else args.push("--setting-sources", "project");
  return args;
}

export function runClaude(o: ClaudeRunOptions): Promise<ClaudeResult> {
  const args = buildClaudeArgs(o);
  return new Promise((resolve, reject) => {
    // Code tasks run inside workspace/ (repos, knowledge, AGENTS.md only); text tasks in an empty dir.
    const cwd = o.cwd ?? (o.tools.length ? WORKSPACE : path.join(SANDBOX_HOME, "empty"));
    fs.mkdirSync(cwd, { recursive: true });
    const proc = spawn("claude", args, { cwd, env: childEnv(), stdio: ["pipe", "pipe", "pipe"] });
    let out = "";
    let err = "";
    const timer = setTimeout(() => {
      proc.kill("SIGTERM");
      reject(new Error(`claude timed out after ${o.timeoutSec}s`));
    }, o.timeoutSec * 1000);
    proc.stdout.on("data", (d) => (out += d));
    proc.stderr.on("data", (d) => (err += d));
    proc.on("error", (e) => {
      clearTimeout(timer);
      reject(e);
    });
    proc.on("close", (code) => {
      clearTimeout(timer);
      // Hooks can make the CLI exit non-zero after a valid result; trust the JSON if present.
      try {
        const j = JSON.parse(out.trim().split("\n").filter(Boolean).at(-1) ?? "");
        if (j.is_error) return reject(new Error(`claude error: ${String(j.result ?? j.subtype).slice(0, 500)}`));
        return resolve({ text: String(j.result ?? ""), costUsd: j.total_cost_usd, durationMs: j.duration_ms });
      } catch {
        reject(new Error(`claude exited ${code}: ${(err || out).slice(0, 800)}`));
      }
    });
    proc.stdin.end(o.prompt);
  });
}
