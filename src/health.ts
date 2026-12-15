/**
 * state/health.json — what the poll loop is doing right now, for the SlackMe dashboard (the macOS app).
 * Counts, times and an error CLASS only: never message text, never an error message (a failed search's message can
 * carry raw Slack/model output). Atomic (tmp + rename), mode 600, in the state dir the answering model cannot read.
 * Read by mac/viewer (Inputs.swift). Thresholds the dashboard judges against come from `cfg` here, so the app never
 * re-derives poll.ts's cadence.
 */
import fs from "node:fs";
import path from "node:path";
import { type Config, STATE_DIR } from "./config.ts";
import { packHealth, type StatusLine } from "./packs.ts";

/** The slice of the zod-resolved Config this needs (Config is structurally assignable to it). */
export interface CfgLike {
  poll?: { daySec: number; nightSec: number; dayMaxSec: number; dayStartHour: number; dayEndHour: number };
  repoRefreshIntervalSec: number;
  repoMaxAgeSec: number;
  answer: { timeoutSec: number };
  knowledge: { intervalSec: number; chatDecisions?: { intervalMin: number; projects: string[] } };
  review: { approvalTtlHours: number; autoApprove: boolean; timeoutMin: number };
}

export type ErrorClass = "parse" | "timeout" | "mcp" | "other";
export type BusyKind = "tick" | "answer";
/** Steps inside one tick; each has its own worst-case duration, so the dashboard judges "stuck" per phase. */
export type TickPhase = "search" | "answers" | "approvals" | "digest" | "distill";

export interface HealthCfg {
  poll: { daySec: number; nightSec: number; dayMaxSec: number; dayStartHour: number; dayEndHour: number };
  repoRefreshIntervalSec: number;
  repoMaxAgeSec: number;
  answerTimeoutSec: number;
  knowledgeIntervalSec: number;
  chatDecisionsIntervalMin: number | null; // null = not configured
  reviewApprovalTtlHours: number;
  reviewAutoApprove: boolean;
  reviewTimeoutMin: number;
  /** Fields a pack adds (packs.ts health). */
  [field: string]: unknown;
}

export interface Health {
  v: 1;
  pid: number;
  mode: "live" | "shadow";
  startedAt: number;
  updatedAt: number;
  cfg: HealthCfg;
  tick: { startedAt?: number; endedAt?: number; okAt?: number; ok?: boolean; error?: ErrorClass; streak: number; found?: number; fresh?: number; ms?: number };
  /** ms of recent failed ticks, oldest first, at most 50. */
  failures: number[];
  /** When the loop searches next and the cadence it chose (includes the fast-poll overrides). */
  next?: { at: number; sec: number };
  busy?: { kind: BusyKind; since: number; phase?: TickPhase; phaseAt?: number; channel?: string };
  signals: { count: number; lastAt?: number };
  /** The dashboard section a pack fills: its title, and its lines (label · value, warn = highlight), every tick. */
  packTitle?: string;
  packStatus: StatusLine[];
}

/** The cadence poll.ts uses — single source, so poll.ts's intervalSec() and the dashboard can never disagree. */
export function pollCadence(cfg: CfgLike): HealthCfg["poll"] {
  const p = cfg.poll;
  return { daySec: p?.daySec ?? 180, nightSec: p?.nightSec ?? 900, dayMaxSec: p?.dayMaxSec ?? 300, dayStartHour: p?.dayStartHour ?? 8, dayEndHour: p?.dayEndHour ?? 23 };
}

export function healthCfg(cfg: CfgLike): HealthCfg {
  const cd = cfg.knowledge.chatDecisions;
  return {
    poll: pollCadence(cfg),
    repoRefreshIntervalSec: cfg.repoRefreshIntervalSec,
    repoMaxAgeSec: cfg.repoMaxAgeSec,
    answerTimeoutSec: cfg.answer.timeoutSec,
    knowledgeIntervalSec: cfg.knowledge.intervalSec,
    chatDecisionsIntervalMin: cd && cd.projects.length ? cd.intervalMin : null,
    reviewApprovalTtlHours: cfg.review.approvalTtlHours,
    reviewAutoApprove: cfg.review.autoApprove,
    reviewTimeoutMin: cfg.review.timeoutMin,
    ...packHealth(cfg as Config).cfg,
  };
}

/** Error class only. ZodError messages start with "[" (an issue array); JSON.parse errors can quote input text. */
export function classifyError(e: unknown): ErrorClass {
  const msg = e instanceof Error ? e.message : String(e);
  if (/timed out|ETIMEDOUT|SIGTERM/i.test(msg)) return "timeout";
  if (/^MCP 호출 실패/.test(msg)) return "mcp";
  if (/^\s*\[/.test(msg) || /JSON/.test(msg) || (e instanceof Error && e.name === "ZodError")) return "parse";
  return "other";
}

/** Failed-tick history survives restarts (the bot can be restarted many times a day) and covers the dashboard's 30-day window. */
const MAX_FAILURES = 1000;
const KEEP_MS = 31 * 86400_000;

export class HealthWriter {
  private h: Health;
  private readonly file: string;
  constructor(
    init: { pid: number; mode: "live" | "shadow"; cfg: HealthCfg },
    private readonly dir: string = STATE_DIR,
    private readonly now: () => number = Date.now,
  ) {
    this.file = path.join(dir, "health.json");
    const t = now();
    let prev: Partial<Health> = {};
    try {
      prev = JSON.parse(fs.readFileSync(this.file, "utf8")) as Partial<Health>;
    } catch {
      /* first run or a damaged file: start empty */
    }
    const failures = (Array.isArray(prev.failures) ? prev.failures : []).filter((x) => typeof x === "number" && x >= t - KEEP_MS).slice(-MAX_FAILURES);
    const lastSignal = typeof prev.signals?.lastAt === "number" ? prev.signals.lastAt : undefined;
    this.h = {
      v: 1,
      pid: init.pid,
      mode: init.mode,
      startedAt: t,
      updatedAt: t,
      cfg: init.cfg,
      tick: { streak: 0 },
      failures,
      signals: { count: 0, ...(lastSignal ? { lastAt: lastSignal } : {}) },
      packStatus: [],
    };
    this.flush();
  }

  /** A pack's dashboard section (packs.ts packHealth). Not flushed on its own: the loop calls next() right after. */
  setPack(p: { title?: string; status: StatusLine[] }): void {
    this.h.packTitle = p.title;
    this.h.packStatus = p.status;
  }

  tickStart(): void {
    const t = this.now();
    this.h.tick.startedAt = t;
    this.h.busy = { kind: "tick", since: t, phase: "search", phaseAt: t };
    this.flush();
  }

  /** Heartbeat at each step of a tick (one line per call site in tick()). */
  phase(p: TickPhase): void {
    if (this.h.busy?.kind !== "tick") return;
    this.h.busy = { ...this.h.busy, phase: p, phaseAt: this.now() };
    this.flush();
  }

  /** Not flushed on its own: the loop calls next() right after, which writes both. */
  tickEnd(r: { ok: true; found: number; fresh: number } | { ok: false; error: unknown }): void {
    const t = this.now();
    const k = this.h.tick;
    k.endedAt = t;
    k.ms = k.startedAt ? t - k.startedAt : undefined;
    k.ok = r.ok;
    if (r.ok) {
      Object.assign(k, { okAt: t, streak: 0, error: undefined, found: r.found, fresh: r.fresh });
    } else {
      k.streak += 1;
      k.error = classifyError(r.error);
      this.h.failures = [...this.h.failures, t].slice(-MAX_FAILURES);
    }
    this.h.busy = undefined;
  }

  next(atMs: number, sec: number): void {
    this.h.next = { at: atMs, sec };
    this.flush();
  }

  /** Marks the loop busy with `kind` while fn runs; restores what it was doing before (nested inside a tick or not). */
  async busyWith<T>(kind: BusyKind, channel: string | undefined, fn: () => Promise<T>): Promise<T> {
    const prev = this.h.busy;
    this.h.busy = { kind, since: this.now(), ...(channel ? { channel } : {}) };
    this.flush();
    try {
      return await fn();
    } finally {
      this.h.busy = prev;
      this.flush();
    }
  }

  signal(): void {
    this.h.signals.count += 1;
    this.h.signals.lastAt = this.now();
    this.flush();
  }

  snapshot(): Health {
    return structuredClone(this.h);
  }

  private flush(): void {
    this.h.updatedAt = this.now();
    try {
      fs.mkdirSync(this.dir, { recursive: true, mode: 0o700 });
      const tmp = `${this.file}.${process.pid}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify(this.h), { mode: 0o600 });
      fs.renameSync(tmp, this.file);
    } catch {
      /* best effort: the dashboard file must never break the bot */
    }
  }
}
