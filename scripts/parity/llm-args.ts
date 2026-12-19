/**
 * Agent A (SlackMeLLM): claude.ts buildClaudeArgs — every option it reads, both auth tails (--bare with an API key,
 * --setting-sources project without) and the pack MCP branch through a fake pack pushed onto `packs` for the run.
 * The Swift side gets everything it needs in the input (system prompt, model, effort, tools, the MCP bundle, the key).
 * Public only: the pack's own servers would be owner data.
 */
import type { ParityContext } from "../export-parity.ts";

type Tool = "Read" | "Grep" | "Glob";

export default async (v: ParityContext) => {
  if (v.mode !== "public") return;
  const { buildClaudeArgs } = await import("../../src/claude.ts");
  const { loadConfig } = await import("../../src/config.ts");
  const { packs } = await import("../../src/packs.ts");
  const cfg = loadConfig();

  // Nested objects, arrays, numbers, unicode and a key order that is not sorted: what JSON.stringify must keep.
  const fakeMcp = {
    servers: {
      "zeta-tools": { command: "/opt/example/bin/node", args: ["/opt/example/server.mjs", "--flag", "https://api.example.invalid/v1?a=1&b=2", "--level", "8453"], env: { LOG: "0" } },
      "alpha-notes": { type: "stdio", command: "notes", args: [], timeoutMs: 1500.5, flags: [true, null, 3], note: "한국어 \"quoted\" </tag>" },
    },
    allowedTools: ["mcp__zeta-tools__read_item", "mcp__zeta-tools__list_items", "mcp__alpha-notes__status"],
  };
  const systems = ["s", "You are Alex — a backend engineer — replying.\n\nRules:\n- \"quote\" 'single' `tick` $HOME \\ backslash\n- 한국어 줄"];
  const shapes: { model: string; effort?: string; tools: Tool[]; packTools?: boolean }[] = [
    { model: "sonnet", tools: ["Read", "Grep", "Glob"] },
    { model: "opus", effort: "high", tools: ["Read", "Grep", "Glob"], packTools: true },
    { model: "sonnet", effort: "low", tools: ["Read", "Grep", "Glob"], packTools: false },
    { model: "haiku", tools: ["Read"], packTools: true },
    { model: "claude-sonnet-4-5", effort: "max", tools: ["Grep", "Read"] },
    { model: "sonnet", tools: [] },
    { model: "sonnet", effort: "medium", tools: [], packTools: true },
    { model: "opus", effort: "xhigh", tools: [] },
  ];

  const key = process.env.ANTHROPIC_API_KEY;
  const fake = { name: "fake-mcp", mcp: () => fakeMcp };
  try {
    for (const apiKey of [null, "", "sk-ant-api03-FAKE"]) {
      if (apiKey === null) delete process.env.ANTHROPIC_API_KEY;
      else process.env.ANTHROPIC_API_KEY = apiKey;
      for (const withPack of [false, true]) {
        if (withPack) packs.push(fake as never);
        try {
          for (const [i, sh] of shapes.entries()) {
            // The fake pack only matters where packTools asks for it.
            if (withPack && !sh.packTools) continue;
            const systemPrompt = systems[i % systems.length];
            const o = { systemPrompt, model: sh.model, timeoutSec: 60, tools: sh.tools, ...(sh.effort ? { effort: sh.effort as "low" } : {}), ...(sh.packTools !== undefined ? { packTools: sh.packTools } : {}) };
            // What the Swift side is handed instead of the pack: describe's mcp bundle (only when packTools asks).
            const mcp = sh.packTools ? (withPack ? fakeMcp : { servers: {}, allowedTools: [] }) : null;
            v.add("llm-args", "buildClaudeArgs", { system: systemPrompt, model: sh.model, effort: sh.effort ?? null, tools: sh.tools, mcp, apiKey }, v.normalizeArgv(buildClaudeArgs(o, cfg)));
          }
        } finally {
          if (withPack) packs.pop();
        }
      }
    }
  } finally {
    if (key === undefined) delete process.env.ANTHROPIC_API_KEY;
    else process.env.ANTHROPIC_API_KEY = key;
  }
};
