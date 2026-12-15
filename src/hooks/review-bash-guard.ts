/**
 * PreToolUse hook (matcher "Bash") for the /code-review stage of a PR review. The PR is untrusted
 * input, so only read-only git commands inside the PR checkout get through; anything else exits 2.
 * Fails closed: Claude Code treats any exit code but 2 as "go ahead", so every error exits 2.
 */
import { reviewBashProblem } from "../review-guard.ts";

function block(reason: string): never {
  process.stderr.write(`review-bash-guard: ${reason}`);
  process.exit(2);
}

try {
  let raw = "";
  for await (const c of process.stdin) raw += c;
  const ev = JSON.parse(raw) as { tool_name?: string; tool_input?: { command?: string } };
  if (ev.tool_name !== "Bash") block(`${String(ev.tool_name)} 은(는) 이 가드의 대상이 아닙니다.`);
  const why = reviewBashProblem(String(ev.tool_input?.command ?? ""));
  if (why) block(why);
  process.exit(0);
} catch (e) {
  block(`가드 오류라 막았습니다: ${(e as Error).message}`);
}
