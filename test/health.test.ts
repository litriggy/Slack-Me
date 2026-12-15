import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { z } from "zod";
import { classifyError, healthCfg, HealthWriter, pollCadence } from "../src/health.ts";

const cfg = {
  repoRefreshIntervalSec: 900,
  repoMaxAgeSec: 300,
  answer: { timeoutSec: 360 },
  knowledge: { intervalSec: 1800, chatDecisions: { intervalMin: 30, projects: ["~/x"] } },
  review: { approvalTtlHours: 24, autoApprove: true, timeoutMin: 25 },
};

function mk(now: { t: number }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "acs-health-"));
  const w = new HealthWriter({ pid: 4242, mode: "live", cfg: healthCfg(cfg) }, dir, () => now.t);
  const read = () => JSON.parse(fs.readFileSync(path.join(dir, "health.json"), "utf8"));
  return { dir, w, read };
}

test("health: private, atomic, no tmp left behind; poll cadence defaults match poll.ts", () => {
  const now = { t: 1_000 };
  const { dir, read } = mk(now);
  assert.equal(fs.statSync(path.join(dir, "health.json")).mode & 0o777, 0o600);
  assert.deepEqual(fs.readdirSync(dir), ["health.json"]);
  assert.deepEqual(read().cfg.poll, { daySec: 180, nightSec: 900, dayMaxSec: 300, dayStartHour: 8, dayEndHour: 23 });
  assert.deepEqual(read().packStatus, [], "pack status lines: none until the loop sets them");
  assert.equal(read().packTitle, undefined);
  assert.deepEqual(pollCadence({ ...cfg, poll: { daySec: 120, nightSec: 600, dayMaxSec: 240, dayStartHour: 9, dayEndHour: 22 } }).daySec, 120);
});

test("health: a failed tick stores the class only, never the message", () => {
  const now = { t: 10_000 };
  const { w, read } = mk(now);
  w.tickStart();
  now.t += 5_000;
  w.tickEnd({ ok: false, error: new Error(`MCP 호출 실패: {"result":"<@U0FAKEUSER1> 비밀 메시지 ${["xoxb", "1234567890", "abcdef"].join("-")}"}`) });
  w.next(now.t + 180_000, 180);
  const raw = JSON.stringify(read());
  assert.equal(read().tick.error, "mcp");
  assert.equal(read().tick.streak, 1);
  assert.deepEqual(read().failures, [15_000]);
  assert.ok(!raw.includes("비밀") && !raw.includes("xoxb"), "no error text in health.json");
  w.tickStart();
  now.t += 1_000;
  w.tickEnd({ ok: true, found: 12, fresh: 0 });
  w.next(now.t + 180_000, 180);
  assert.equal(read().tick.streak, 0);
  assert.equal(read().tick.okAt, 16_000);
  assert.equal(read().tick.error, undefined);
  assert.equal(read().busy, undefined);
});

test("health: busyWith nests inside a tick and restores after success and after a throw", async () => {
  const now = { t: 50_000 };
  const { w, read } = mk(now);
  w.tickStart();
  await w.busyWith("answer", "C1", async () => {
    assert.equal(read().busy.kind, "answer");
    assert.equal(read().busy.channel, "C1");
  });
  assert.equal(read().busy.kind, "tick");
  await assert.rejects(w.busyWith("answer", "D1", async () => { throw new Error("x"); }));
  assert.equal(read().busy.kind, "tick");
  now.t += 7_000;
  w.phase("digest");
  assert.equal(read().busy.phase, "digest");
  assert.equal(read().busy.phaseAt, 57_000);
  assert.equal(read().busy.since, 50_000, "the tick's start is kept");
  w.tickEnd({ ok: true, found: 0, fresh: 0 });
  await w.busyWith("answer", undefined, async () => undefined); // processExact path: outside a tick
  w.setPack({ title: "fake section", status: [{ label: "today", value: "1 / 10", warn: true }] });
  w.next(now.t, 180);
  assert.equal(read().busy, undefined);
  assert.equal(read().packTitle, "fake section");
  assert.deepEqual(read().packStatus, [{ label: "today", value: "1 / 10", warn: true }]);
});

test("health: failure ring is capped at 1000", () => {
  const now = { t: 0 };
  const { w, read } = mk(now);
  for (let i = 0; i < 1010; i++) {
    now.t += 1;
    w.tickStart();
    w.tickEnd({ ok: false, error: new Error("boom") });
  }
  w.next(0, 180);
  assert.equal(read().failures.length, 1000);
  assert.equal(read().tick.streak, 1010);
  assert.equal(read().tick.error, "other");
});

test("health: a restart keeps failure history and the last watcher signal, trimmed to 31 days", () => {
  const day = 86400_000;
  const now = { t: 100 * day };
  const { dir, w } = mk(now);
  for (const dt of [-40 * day, -2 * day, -1]) {
    now.t = 100 * day + dt;
    w.tickStart();
    w.tickEnd({ ok: false, error: new Error("x") });
  }
  w.signal();
  w.next(now.t, 180);
  now.t = 100 * day;
  const again = new HealthWriter({ pid: 4243, mode: "live", cfg: healthCfg(cfg) }, dir, () => now.t).snapshot();
  assert.deepEqual(again.failures, [98 * day, 100 * day - 1], "the 40-day-old failure is dropped");
  assert.equal(again.signals.count, 0, "count is per process");
  assert.equal(again.signals.lastAt, 100 * day - 1);
  assert.equal(again.tick.streak, 0);
  assert.equal(again.pid, 4243);
  fs.writeFileSync(path.join(dir, "health.json"), "{broken");
  assert.deepEqual(new HealthWriter({ pid: 1, mode: "live", cfg: healthCfg(cfg) }, dir, () => now.t).snapshot().failures, []);
});

test("classifyError: the failure shapes a tick can end with", () => {
  // a ZodError: its message is the issue array, so it starts with "["
  let zerr: unknown;
  try {
    z.object({ messages: z.array(z.object({ ts: z.string().regex(/^\d+\.\d+$/) })) }).parse({ messages: [{ ts: "bad" }] });
  } catch (e) {
    zerr = e;
  }
  assert.match((zerr as Error).message, /^\s*\[/);
  assert.equal(classifyError(zerr), "parse");
  assert.equal(classifyError(new SyntaxError("Bad escaped character in JSON at position 12 (line 1 column 13)")), "parse");
  assert.equal(classifyError(new Error("JSON 없음")), "parse");
  assert.equal(classifyError(new Error("claude timed out after 360s")), "timeout");
  assert.equal(classifyError(new Error("MCP 호출 실패: …")), "mcp");
  assert.equal(classifyError("weird"), "other");
});
