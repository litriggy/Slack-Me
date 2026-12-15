/**
 * Review write-ups go to ONE shared Claude Docs page (an artifact link). No tool can change who sees a
 * doc, so the owner shares that page once in claude.ai; every write-up added later inherits it.
 *
 * The docs connector is a claude.ai MCP, so it is reached through `claude -p` under the normal login.
 * That run is append-only: the only allowed tool is `update`, and the docs-guard hook lets through
 * exactly one insert of exactly the markdown the code produced, into the configured doc — so text
 * inside a PR (which ends up in the write-up) cannot make the writer touch any other doc.
 */
import { guardHook, HOOKS } from "./hookcmd.ts";
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { ROOT, STATE_DIR } from "./config.ts";
import { connectorEnv } from "./connector-env.ts";
import { type DocsExpectation, sha } from "./review-guard.ts";
import { log } from "./state.ts";

const DOCS = "mcp__claude_ai_Claude_Docs__";
const EXPECT = path.join(STATE_DIR, "docs-expect.json");

export interface DocRef {
  id: string;
  bodyId: string;
  anchorId?: string;
  url: string;
}

function runWriter(prompt: string, timeoutMs = 300_000): Promise<string> {
  const cwd = path.join(STATE_DIR, "docs-writer"); // empty dir: no project files or instructions
  fs.mkdirSync(cwd, { recursive: true });
  const settings = JSON.stringify({
    hooks: { PreToolUse: [{ matcher: `${DOCS}.*`, hooks: [guardHook(HOOKS.docs)] }] },
  });
  const args = [
    "-p", "--model", "sonnet", "--output-format", "json", "--permission-mode", "dontAsk",
    "--allowedTools", `${DOCS}update`, "ToolSearch",
    "--disallowedTools", "Bash", "Read", "Write", "Edit", "Grep", "Glob", "WebFetch", "WebSearch", "Agent", "Task",
    "--settings", settings, "--setting-sources", "project", "--no-session-persistence",
  ];
  return new Promise((resolve, reject) => {
    const p = spawn("claude", args, { cwd, env: connectorEnv({ DOCS_EXPECT_FILE: EXPECT }) });
    let out = "";
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (out += d));
    p.on("error", (e) => reject(e));
    const t = setTimeout(() => p.kill("SIGTERM"), timeoutMs);
    p.on("close", () => {
      clearTimeout(t);
      try {
        const j = JSON.parse(out.trim().split("\n").at(-1) ?? "");
        if (j.is_error) return reject(new Error(String(j.result).slice(0, 300)));
        resolve(String(j.result ?? ""));
      } catch {
        reject(new Error(`docs 호출 실패: ${out.slice(0, 300)}`));
      }
    });
    p.stdin.end(prompt);
  });
}

async function insertOnce(doc: DocRef, markdown: string, anchorId: string | undefined): Promise<boolean> {
  const content = markdown.trim();
  const exp: DocsExpectation = { docId: doc.id, bodyId: doc.bodyId, anchorId, sha: sha(content), createdAt: Date.now() };
  fs.writeFileSync(EXPECT, JSON.stringify(exp), { mode: 0o600 });
  const op = anchorId
    ? { op: "insert", target: { kind: "blocks", ids: [anchorId] }, side: "after", source: { from: { kind: "inline", content }, as: "markdown" } }
    : { op: "insert", target: { kind: "root" }, side: "end", source: { from: { kind: "inline", content }, as: "markdown" } };
  const args = { ref: { object: "node", id: doc.bodyId }, engine: "prose", container: { kind: "project", id: doc.id }, payload: { ops: [op] } };
  const r = await runWriter(
    [
      `Call ${DOCS}update exactly once, with exactly these arguments (JSON below; pass every value as is — the`,
      "content string must stay byte-for-byte identical, do not fix, reformat or translate anything in it):",
      JSON.stringify(args),
      'Then output ONLY {"ok":true} if the call succeeded, otherwise {"ok":false,"error":"<refusal code and message>"}.',
    ].join("\n"),
  );
  let used = false;
  try {
    used = Boolean((JSON.parse(fs.readFileSync(EXPECT, "utf8")) as DocsExpectation).used);
  } catch {
    used = false;
  }
  const ok = /"ok"\s*:\s*true/.test(r) && used;
  if (!ok) log("docs", `문서 추가 실패 (${anchorId ? "anchor" : "end"}): ${r.slice(0, 200)}`);
  return ok;
}

/** Newest first: insert right after the doc's lead paragraph; if that block is gone, at the end. */
export async function addToReviewDoc(doc: DocRef, markdown: string): Promise<boolean> {
  if (doc.anchorId && (await insertOnce(doc, markdown, doc.anchorId))) return true;
  return insertOnce(doc, markdown, undefined);
}
