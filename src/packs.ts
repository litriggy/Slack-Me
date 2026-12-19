/**
 * Packs: install-specific extensions the core loads at startup when they are present (src/actions/pack.ts). A pack
 * adds what one organisation needs on top of the generic bot (its own <action> types, read-only lookup tools, prompt
 * wording, config blocks) without the core naming any of it. The core asks:
 *   slots, texts                  prompt overlays ({{>slot}} in persona.ts templates) and fixed texts (packText)
 *   flags                         extra persona flags for the pack's own {{#flag}} blocks
 *   checkConfig                   validates the config blocks the pack owns (the core keeps unknown blocks as they are)
 *   readOnlyPaths, riskyPaths     config paths the app may never change / must confirm (scripts/app-save.ts)
 *   mcp                           read-only MCP servers for answering runs (claude.ts)
 *   actionTypes, parseAction, describeAction, actionAmount, actionKey, actions
 *                                 <action> types beyond the core's own pr_review (core.ts runs the approval flow)
 *   approvalControls              approve/reject emoji and the approval deadline
 *   health                        health.json: config fields, the dashboard section's title and live lines
 *   cli                           extra `tsx src/cli.ts <command>`s
 *   stripEnv, secretFileEnvs      env vars connector runs must not inherit / files whose content is a secret
 *
 * Loaded once with top-level await, so every module importing this one (the prompt templates included) sees the packs
 * synchronously when it runs. A pack must never import this module, or any module that does (persona.ts, answer.ts,
 * claude.ts, core.ts, health.ts, …): its import would wait for itself and never finish. `import type` is fine.
 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { type ActionRecord, stableKey } from "./approvals.ts";
import { type Config, configChecks } from "./config.ts";

export type PackAction = ActionRecord;

/** What running one action came to. */
export interface ActionRun {
  status: "done" | "failed";
  /** Kept on the approval (e.g. a transaction hash); alreadyDone() gets it back. */
  result: string;
  /** The message to post. */
  text: string;
  /** Added to today's total (Approvals.addSpent), in the pack's own unit. */
  spent?: bigint;
  /** An activity-log line (none for a dry run). */
  activity?: { status: string; url?: string };
}

/** A pack's actions, bound to one config (Core makes it once, when it starts). */
export interface ActionHandler {
  /** Problems that stop the action, before the approval request and again right before it runs (empty = ok). */
  policy(a: PackAction, spentToday: bigint): string[];
  /** The message when this install cannot run the action at all (keys, endpoints…); null = ready. */
  notReady(a: PackAction): string | null;
  /** A dry check for the approval request: one line, never sends anything. */
  preflight(a: PackAction): Promise<string>;
  /** Run without waiting for the approver's reaction (the approver's own requests always run right away). */
  autoExecute(a: PackAction): boolean;
  approvalRequest(o: { id: string; requester: string; action: PackAction; preflight: string; dryRun: boolean }): string;
  /** The same action already ran (result: what execute() kept) or is running in this thread. */
  alreadyDone(id: string, result?: string): string;
  /** Re-checks and runs it (dryRun: check only). Throws with the reason to post when it cannot. */
  execute(a: PackAction, o: { id: string; dryRun: boolean; spentToday: bigint }): Promise<ActionRun>;
}

export interface ApprovalControls {
  approveEmoji: string;
  rejectEmoji: string;
  /** Minutes an approval request stays open. */
  ttlMin: number;
}

export interface StatusLine {
  label: string;
  value: string;
  warn?: boolean;
}

export interface PackHealth {
  cfg?: Record<string, unknown>;
  title?: string;
  status?: StatusLine[];
}

export interface Pack {
  name: string;
  slots?: Record<string, string>;
  texts?: Record<string, string>;
  /** Every flag the pack's slots use; all false without a config. A flag named `actions` turns on the core's too. */
  flags?(cfg: Config | null): Record<string, boolean>;
  checkConfig?(cfg: Config): void;
  readOnlyPaths?: string[][];
  riskyPaths?: [string, string[]][];
  mcp?(cfg: Config): { servers: Record<string, unknown>; allowedTools: string[] };
  actionTypes?: string[];
  parseAction?(obj: Record<string, unknown>): { ok: true; action: PackAction } | { ok: false; error: string };
  describeAction?(a: PackAction): string;
  /** What the action moves, display-ready (approval records). */
  actionAmount?(a: PackAction): string | undefined;
  /** Equal actions give equal keys (the same request twice in a thread runs once). */
  actionKey?(a: unknown): string;
  actions?(cfg: Config): ActionHandler;
  approvalControls?(cfg: Config): ApprovalControls;
  /**
   * health.json: `cfg` fields the pack's dashboard reads, the title of its dashboard section (`packTitle`) and its live
   * lines (`packStatus`). Asked at start and on every poll tick.
   */
  health?(cfg: Config): PackHealth;
  cli?: Record<string, { usage: string; run(cfg: Config, args: string[]): Promise<void> }>;
  stripEnv?: string[];
  secretFileEnvs?: string[];
  /**
   * Withheld env vars (SLACK_*, Claude/Anthropic auth) the pack needs after all: the pack host (pack-host.ts) gives
   * back only these, after the pack's import. Unused in-process.
   */
  needsEnv?: string[];
}

const ENTRY = path.join(path.dirname(fileURLToPath(import.meta.url)), "actions", "pack.ts");

async function load(): Promise<Pack[]> {
  if (!fs.existsSync(ENTRY)) return []; // a public checkout: no pack
  const m = (await import(pathToFileURL(ENTRY).href)) as { default?: Pack | Pack[] };
  return [m.default ?? []].flat();
}

/** The loaded packs, in load order. Tests may push a fake one. */
export const packs: Pack[] = await load();

// A pack's config check runs inside loadConfig(): a bad block fails the load like any core field.
configChecks.push((cfg) => {
  for (const p of packs) p.checkConfig?.(cfg);
});

export const DEFAULT_CONTROLS: ApprovalControls = { approveEmoji: "white_check_mark", rejectEmoji: "x", ttlMin: 30 };

export const packSlots = (): Record<string, string> => Object.assign({}, ...packs.map((p) => p.slots ?? {}));

export function packText(key: string, fallback: string): string {
  for (const p of [...packs].reverse()) if (p.texts?.[key] !== undefined) return p.texts[key];
  return fallback;
}

export const packFlags = (cfg: Config | null): Record<string, boolean> => Object.assign({}, ...packs.map((p) => p.flags?.(cfg) ?? {}));

export function packMcp(cfg: Config): { servers: Record<string, unknown>; allowedTools: string[] } {
  const out = { servers: {} as Record<string, unknown>, allowedTools: [] as string[] };
  for (const p of packs) {
    const m = p.mcp?.(cfg);
    if (!m) continue;
    Object.assign(out.servers, m.servers);
    out.allowedTools.push(...m.allowedTools);
  }
  return out;
}

/** The pack that handles an action type. */
export const actionPack = (type: unknown): Pack | undefined => packs.find((p) => p.actionTypes?.includes(String(type)));

/** One <action> object the core does not handle itself: a pack's, or an error. */
export function parsePackAction(obj: Record<string, unknown>): { ok: true; action: PackAction } | { ok: false; error: string } {
  const p = actionPack(obj?.type);
  if (p?.parseAction) return p.parseAction(obj);
  const known = packs.flatMap((x) => x.actionTypes ?? []);
  return { ok: false, error: known.length ? `type: Invalid discriminator value. Expected ${known.map((t) => `'${t}'`).join(" | ")}` : `type: 지원하지 않는 action (${String(obj?.type)})` };
}

export const describeAction = (a: PackAction): string => actionPack(a.type)?.describeAction?.(a) ?? JSON.stringify(a);
export const actionAmount = (a: PackAction): string | undefined => actionPack(a.type)?.actionAmount?.(a);
export const actionKey = (a: unknown): string =>
  actionPack((a as { type?: unknown } | null)?.type)?.actionKey?.(a) ?? stableKey(a);

/** Approve/reject controls: the first pack that sets them, else ✅ / ❌ and 30 minutes. */
export function approvalControls(cfg: Config): ApprovalControls {
  for (const p of packs) {
    const c = p.approvalControls?.(cfg);
    if (c) return c;
  }
  return DEFAULT_CONTROLS;
}

/** Every pack's health.json part: cfg fields merged, the first title, all status lines. Best effort: never throws. */
export function packHealth(cfg: Config): { cfg: Record<string, unknown>; title?: string; status: StatusLine[] } {
  const out: { cfg: Record<string, unknown>; title?: string; status: StatusLine[] } = { cfg: {}, status: [] };
  for (const p of packs) {
    try {
      const h = p.health?.(cfg);
      if (!h) continue;
      Object.assign(out.cfg, h.cfg ?? {});
      out.title ??= h.title;
      out.status.push(...(h.status ?? []));
    } catch {
      /* a dashboard field must never break the bot */
    }
  }
  return out;
}

export const packCli = (): NonNullable<Pack["cli"]> => Object.assign({}, ...packs.map((p) => p.cli ?? {}));
export const packStripEnv = (): string[] => packs.flatMap((p) => p.stripEnv ?? []);
export const packSecretFileEnvs = (): string[] => packs.flatMap((p) => p.secretFileEnvs ?? []);
export const packReadOnlyPaths = (): string[][] => packs.flatMap((p) => p.readOnlyPaths ?? []);
export const packRiskyPaths = (): [string, string[]][] => packs.flatMap((p) => p.riskyPaths ?? []);
