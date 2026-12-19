// Agent C (core) parity vectors: state/approvals.json as approvals.ts writes it (key order, formatting, `spent` as
// decimal strings), after a fixed sequence of store operations, and utcDay. The random 8-hex ids are replaced by
// <a>, <b>, <c> (the Swift test normalises its own ids the same way). Swift records also carry `key`; the Swift test
// compares with that field removed. Public run only (no pack involved: the default stableKey).
import fs from "node:fs";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;
  const { Approvals, utcDay } = await import("../../src/approvals.ts");

  for (const ms of [0, Date.UTC(2026, 0, 2, 23, 59), Date.UTC(2026, 0, 15, 3, 4, 5, 678), Date.UTC(2026, 11, 31, 23, 59, 59, 999)]) {
    v.add("core-approvals", "utcDay", { ms }, utcDay(ms));
  }

  const dir = fs.mkdtempSync(path.join(v.stateDir, "approvals-"));
  const T0 = v.now;
  const ttl = 60 * 60_000;
  v.setNow(T0);
  const ap = new Approvals(ttl, "approvals.json", dir);
  const base = { channel: "C0FAKECHAN1", threadTs: "1700000000.000100", requestMsgTs: "1700000000.000200", approvalMsgTs: "", requester: "U0FAKECOLL1" };
  const a = ap.create({ intent: { type: "fake_ping", n: 1 }, summary: "ping 1", amount: "1 FAKE", ...base });
  v.setNow(T0 + 1000);
  const b = ap.create({ intent: { type: "fake_ping", to: "x", n: 2 }, summary: "ping 2", ...base });
  const ops: Record<string, Json> = {};
  ops.bindA = ap.bindMessage(a.id, "1700000000.000300");
  ops.bindAAgain = ap.bindMessage(a.id, "1700000000.000400");
  ops.pending = ap.pending().map((x) => x.id);
  ops.byMsg = ap.byApprovalMsg("C0FAKECHAN1", "1700000000.000300")?.id ?? null;
  const claimed = ap.claimForExecution(a.id);
  ops.claimA = claimed === null ? null : claimed === "expired" ? "expired" : claimed.status;
  ops.claimAAgain = ap.claimForExecution(a.id) as Json;
  ap.finish(a.id, "done", "r1");
  ops.recentSameInside = ap.recentSame({ n: 1, type: "fake_ping" }, base.threadTs, 30 * 60_000, T0 + 29 * 60_000)?.id ?? null;
  ops.recentSameOutside = ap.recentSame({ n: 1, type: "fake_ping" }, base.threadTs, 30 * 60_000, T0 + 31 * 60_000)?.id ?? null;
  ops.recentSameOtherThread = ap.recentSame({ n: 1, type: "fake_ping" }, "1.1", 30 * 60_000, T0)?.id ?? null;
  v.setNow(T0 + 61 * 60_000 + 1000);
  ops.claimBExpired = ap.claimForExecution(b.id) as Json;
  const c = ap.create({ intent: { type: "fake_ping", n: 3 }, summary: "ping 3", amount: "3 FAKE", ...base, approvalMsgTs: "1700000000.000500" });
  ops.rejectC = ap.reject(c.id);
  ops.rejectCAgain = ap.reject(c.id);
  ap.addSpent("2026-01-15", 5n);
  ap.addSpent("2026-01-15", 7n);
  ap.addSpent("2026-01-16", 123456789012345678901234567890n);
  ops.spent15 = ap.spentToday("2026-01-15").toString();
  ops.spent17 = ap.spentToday("2026-01-17").toString();
  ap.finish("nope0000", "failed", "x");

  const ids: [string, string][] = [[a.id, "<a>"], [b.id, "<b>"], [c.id, "<c>"]];
  const norm = (s: string) => ids.reduce((x, [id, tag]) => x.split(id).join(tag), s);
  const file = fs.readFileSync(path.join(dir, "approvals.json"), "utf8");
  v.add("core-approvals", "sequence", { T0, ttl, base: base as Json }, { ops: JSON.parse(norm(JSON.stringify(ops))) as Json, file: norm(file) });
  v.setNow(v.now);
};
