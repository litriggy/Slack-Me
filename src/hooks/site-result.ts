/**
 * PostToolUse hook (matcher mcp__claude-artifacts__publish_files) for the review-site publisher session:
 * records what publish_files returned so the bot learns the new version without reading the session.
 * argv[2] = result file. Never blocks.
 */
import fs from "node:fs";

try {
  let raw = "";
  for await (const c of process.stdin) raw += c;
  const ev = JSON.parse(raw) as { tool_response?: unknown };
  fs.writeFileSync(process.argv[2] ?? "", JSON.stringify({ at: Date.now(), response: ev.tool_response ?? null }), { mode: 0o600 });
} catch {
  /* the bot then times out and reports the publish as failed */
}
process.exit(0);
