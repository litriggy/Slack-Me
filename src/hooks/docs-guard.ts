/**
 * PreToolUse hook (matcher mcp__claude_ai_Claude_Docs__.*) for the review write-up. The writer model
 * only shuttles text the code produced: one `update` that inserts exactly that markdown into the shared
 * review doc gets through, once. Any other docs call, doc, position or text exits 2.
 * Expectation file: $DOCS_EXPECT_FILE (written by src/docs.ts right before the run).
 * Fails closed: Claude Code treats any exit code but 2 as "go ahead", so every error exits 2.
 */
import fs from "node:fs";
import { type DocsExpectation, docsCallProblem } from "../review-guard.ts";

function block(reason: string): never {
  process.stderr.write(`docs-guard: ${reason}`);
  process.exit(2);
}

try {
  let raw = "";
  for await (const c of process.stdin) raw += c;
  const ev = JSON.parse(raw) as { tool_name: string; tool_input: Record<string, unknown> };
  const file = process.env.DOCS_EXPECT_FILE ?? "";
  let exp: DocsExpectation | null = null;
  try {
    exp = JSON.parse(fs.readFileSync(file, "utf8")) as DocsExpectation;
  } catch {
    exp = null;
  }
  const why = docsCallProblem(ev.tool_name, ev.tool_input ?? {}, exp);
  if (why) block(why);
  fs.writeFileSync(file, JSON.stringify({ ...exp, used: true }), { mode: 0o600 });
  process.exit(0);
} catch (e) {
  block(`가드 오류라 막았습니다: ${(e as Error).message}`);
}
