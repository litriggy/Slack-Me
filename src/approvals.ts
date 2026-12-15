import { randomUUID } from "node:crypto";
import { JsonStore } from "./state.ts";

/**
 * Approval-gated actions (state/approvals.json). The approver's reaction on the bot's request message runs an action,
 * the reject reaction or the deadline cancels it. Generic: the action itself belongs to a pack (packs.ts); this store
 * only records, claims, finishes and expires. The dashboard reads the records: `summary` and `amount` are its
 * display-ready text, so it never needs to know what a pack's action looks like.
 */

export type ApprovalStatus = "pending" | "executing" | "done" | "failed" | "rejected" | "expired";

/** An action a pack parsed from an answer: `type` names it; every other field is the pack's. */
export type ActionRecord = { type: string } & Record<string, unknown>;

export interface Approval {
  id: string;
  /** The action as its pack parsed it (the field keeps its old name so earlier records still read). */
  intent: ActionRecord;
  /** One display-ready line for the action, written when the approval is created (absent on older records). */
  summary?: string;
  /** What the action moves, when it moves something (e.g. "30 TOKEN"), display-ready. */
  amount?: string;
  channel: string;
  threadTs: string;
  requestMsgTs: string; // the requester's message
  approvalMsgTs: string; // the bot's approval prompt; reactions on THIS message count
  requester: string;
  createdAt: number;
  /** When the request lapses (createdAt + the store's ttl), epoch ms; absent on older records. */
  expiresAt?: number;
  status: ApprovalStatus;
  result?: string;
}

interface Data {
  approvals: Approval[];
  spent: Record<string, string>; // UTC day -> amount spent that day, in the pack's smallest unit (string bigint)
}

export class Approvals {
  private store: JsonStore<Data>;
  /** `key` makes equal actions equal (see recentSame); packs pass their own normalisation. */
  constructor(
    private readonly ttlMs: number,
    name = "approvals.json",
    dir?: string,
    private readonly key: (action: unknown) => string = stableKey,
  ) {
    this.store = new JsonStore<Data>(name, () => ({ approvals: [], spent: {} }), dir);
  }

  create(a: Omit<Approval, "id" | "createdAt" | "expiresAt" | "status">): Approval {
    const createdAt = Date.now();
    const rec: Approval = { ...a, id: randomUUID().slice(0, 8), createdAt, expiresAt: createdAt + this.ttlMs, status: "pending" };
    this.store.update((d) => {
      d.approvals.push(rec);
      d.approvals = d.approvals.slice(-500);
    });
    return rec;
  }

  bindMessage(id: string, approvalMsgTs: string): boolean {
    let ok = false;
    this.store.update((d) => {
      const a = d.approvals.find((x) => x.id === id);
      if (a && a.status === "pending" && !a.approvalMsgTs) {
        a.approvalMsgTs = approvalMsgTs;
        ok = true;
      }
    });
    return ok;
  }

  pending(): Approval[] {
    return this.store.read().approvals.filter((a) => a.status === "pending" && a.approvalMsgTs);
  }

  get(id: string): Approval | undefined {
    return this.store.read().approvals.find((a) => a.id === id);
  }

  byApprovalMsg(channel: string, ts: string): Approval | undefined {
    return this.store.read().approvals.find((a) => a.channel === channel && a.approvalMsgTs === ts);
  }

  /**
   * Atomically moves pending -> executing. Returns the record only if this caller won the claim,
   * so a duplicated reaction event can never run twice. Expired approvals are marked and refused.
   */
  claimForExecution(id: string, now = Date.now()): Approval | "expired" | null {
    let out: Approval | "expired" | null = null;
    this.store.update((d) => {
      const a = d.approvals.find((x) => x.id === id);
      if (!a || a.status !== "pending") return;
      if (now - a.createdAt > this.ttlMs) {
        a.status = "expired";
        out = "expired";
        return;
      }
      a.status = "executing";
      out = { ...a };
    });
    return out;
  }

  reject(id: string): boolean {
    let ok = false;
    this.store.update((d) => {
      const a = d.approvals.find((x) => x.id === id);
      if (a && a.status === "pending") {
        a.status = "rejected";
        ok = true;
      }
    });
    return ok;
  }

  /**
   * The same action already done or running in this thread within `withinMs` (two answers in one thread both asking
   * for it). Compared through `key`, so key order (and whatever the pack normalises) does not matter.
   */
  recentSame(intent: ActionRecord, threadTs: string, withinMs = 30 * 60_000, now = Date.now()): Approval | undefined {
    const key = this.key(intent);
    return this.store
      .read()
      .approvals.filter((a) => a.threadTs === threadTs && now - a.createdAt < withinMs && (a.status === "done" || a.status === "executing"))
      .find((a) => this.key(a.intent) === key);
  }

  finish(id: string, status: "done" | "failed", result: string): void {
    this.store.update((d) => {
      const a = d.approvals.find((x) => x.id === id);
      if (a) {
        a.status = status;
        a.result = result;
      }
    });
  }

  spentToday(day: string): bigint {
    return BigInt(this.store.read().spent[day] ?? "0");
  }

  addSpent(day: string, amount: bigint): void {
    this.store.update((d) => {
      d.spent[day] = (BigInt(d.spent[day] ?? "0") + amount).toString();
    });
  }
}

/** JSON with sorted keys: equal objects give equal keys whatever their key order. */
export function stableKey(v: unknown): string {
  const norm = (x: unknown): unknown => {
    if (Array.isArray(x)) return x.map(norm);
    if (x && typeof x === "object") return Object.fromEntries(Object.keys(x).sort().map((k) => [k, norm((x as Record<string, unknown>)[k])]));
    return x;
  };
  return JSON.stringify(norm(v));
}

/** The day a daily cap counts in (UTC). */
export function utcDay(ms = Date.now()): string {
  return new Date(ms).toISOString().slice(0, 10);
}
