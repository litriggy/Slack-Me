/**
 * Environment for `claude -p` runs that need the claude.ai Slack connector (mcpfetch, poster).
 *
 * The connector is only available under the machine's normal Claude Code login. If
 * CLAUDE_CODE_OAUTH_TOKEN (setup-token, inference-only) or ANTHROPIC_API_KEY is present, the CLI
 * authenticates with that instead and the Slack tools silently vanish (verified: the same search
 * fails with the token in env and succeeds without). Those keys are for the sandboxed answering model
 * only (claude.ts), so strip them here — along with every other secret .env loads (packs add theirs).
 */
import { packStripEnv } from "./packs.ts";

const STRIP = new RegExp(`^(${["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "SLACK_", "SIGNER_", "PRIVATE_TERMS", ...packStripEnv()].join("|")})`);

export function connectorEnv(extra: Record<string, string> = {}): NodeJS.ProcessEnv {
  const e: NodeJS.ProcessEnv = {};
  for (const [k, v] of Object.entries(process.env)) if (!STRIP.test(k)) e[k] = v;
  return { ...e, ...extra };
}
