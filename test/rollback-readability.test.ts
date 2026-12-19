import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

// Rollback (Swift → TS): the frozen TS bot must read what the Swift bot wrote. test/fixtures/swift-state holds files the
// Swift code itself produced (swift/Tests/SlackMeCoreTests/RollbackFixtureTests.swift pins them, invented data):
// approvals.json with the Swift-only `key`, reviews.json from the Swift review store, and a config slackme-save wrote
// with the Swift-only blocks (backends, importers, sessionMemory).
const repo = path.resolve(import.meta.dirname, "..");
const FIX = path.join(repo, "test", "fixtures", "swift-state");
const stateDir = fs.mkdtempSync(path.join(os.tmpdir(), "acs-rollback-state-"));
for (const f of ["approvals.json", "reviews.json"]) fs.copyFileSync(path.join(FIX, f), path.join(stateDir, f));
process.env.SLACKME_TEST_STATE_DIR = stateDir;
const { Approvals, utcDay } = await import("../src/approvals.ts");
const R = await import("../src/review.ts");
const { loadConfig } = await import("../src/config.ts");

const swiftBlocks = { backends: { slack: "webapi" }, importers: { claude: { enabled: true } }, sessionMemory: { enabled: true, audience: "owner" } };
const sha = (f: string) => createHash("sha256").update(fs.readFileSync(f)).digest("hex");

test("rollback: TS loadConfig reads a config slackme-save wrote with the Swift-only blocks", () => {
  const cfg = loadConfig(path.join(FIX, "config.json")) as unknown as Record<string, unknown> & { trigger: { channels: string[] } };
  assert.deepEqual(cfg.trigger.channels, ["C0FAKECHAN1", "C0FAKECHAN2"]);
  for (const [k, v] of Object.entries(swiftBlocks)) assert.deepEqual(cfg[k], v, `${k} passes through untouched`);
});

test("rollback: scripts/app-save.ts patches that config and keeps the Swift-only blocks as they were", () => {
  // A pack-less code root (no install's pack is loaded here), the app's way: node --import tsx scripts/app-save.ts.
  const code = fs.mkdtempSync(path.join(os.tmpdir(), "acs-rollback-code-"));
  fs.cpSync(path.join(repo, "src"), path.join(code, "src"), {
    recursive: true,
    filter: (p) => !/\/src\/(actions|legacy)(\/|$)/.test(p.slice(repo.length)),
  });
  fs.mkdirSync(path.join(code, "scripts"));
  fs.copyFileSync(path.join(repo, "scripts", "app-save.ts"), path.join(code, "scripts", "app-save.ts"));
  for (const f of ["package.json", "tsconfig.json"]) fs.copyFileSync(path.join(repo, f), path.join(code, f));
  fs.symlinkSync(path.join(repo, "node_modules"), path.join(code, "node_modules"));
  fs.cpSync(path.join(repo, "templates"), path.join(code, "templates"), { recursive: true });
  const data = fs.mkdtempSync(path.join(os.tmpdir(), "acs-rollback-data-"));
  fs.mkdirSync(path.join(data, "config"));
  const file = path.join(data, "config", "slackme.json");
  fs.copyFileSync(path.join(FIX, "config.json"), file);
  const before = JSON.parse(fs.readFileSync(file, "utf8"));
  const env: NodeJS.ProcessEnv = { ...process.env, SLACKME_DATA_ROOT: data };
  delete env.SLACKME_TEST_STATE_DIR;
  const op = { kind: "config", mode: "patch", baseSha: sha(file), changes: [{ path: ["answer", "timeoutSec"], value: 400 }] };
  const r = spawnSync(process.execPath, ["--import", "tsx", "scripts/app-save.ts"], { cwd: code, env, input: JSON.stringify(op), encoding: "utf8" });
  const reply = JSON.parse(r.stdout.trim().split("\n").pop() || "{}");
  assert.equal(reply.ok, true, `${r.stdout}${r.stderr}`);
  const after = JSON.parse(fs.readFileSync(file, "utf8"));
  assert.equal(after.answer.timeoutSec, 400);
  for (const k of Object.keys(swiftBlocks)) assert.deepEqual(after[k], before[k], `${k} kept`);
  assert.ok(!fs.existsSync(path.join(code, "src", "actions")), "no pack in the staged code root");
  fs.rmSync(code, { recursive: true, force: true });
  fs.rmSync(data, { recursive: true, force: true });
});

test("rollback: TS reads Swift-written approvals.json (with key): pending, spent, recentSame, claim and finish", () => {
  const T = 1_700_000_000_000;
  const ap = new Approvals(30 * 60_000, "approvals.json", stateDir);
  assert.deepEqual(ap.pending().map((a) => a.id), ["a1b2c3d4"], "the bound pending one; never the one still executing");
  assert.equal(ap.get("b2c3d4e5")?.status, "done");
  assert.equal(ap.get("c3d4e5f6")?.status, "failed");
  assert.equal(ap.get("d4e5f6a7")?.status, "executing");
  assert.equal(ap.spentToday(utcDay(T)), 2_000_000_000_000_000_000n);
  assert.equal(ap.recentSame({ type: "fake_ping", n: 2 }, "1700000001.000100", 30 * 60_000, T + 5000)?.id, "b2c3d4e5", "TS's own key for a Swift record");
  const claimed = ap.claimForExecution("a1b2c3d4", T + 10_000);
  assert.ok(claimed && claimed !== "expired" && claimed.status === "executing");
  ap.finish("a1b2c3d4", "done", "ok");
  const file = JSON.parse(fs.readFileSync(path.join(stateDir, "approvals.json"), "utf8"));
  assert.equal(file.approvals.find((a: { id: string }) => a.id === "a1b2c3d4").status, "done");
  assert.ok(file.approvals.every((a: { key?: string }) => typeof a.key === "string"), "TS keeps the Swift `key` on every record it rewrites");
  const late = file.approvals.find((a: { id: string }) => a.id === "c3d4e5f6");
  assert.equal(late.status, "failed");
  assert.deepEqual(late.late, { at: T + 9000, ok: true, spent: "3", text: "pinged 3 after all" }, "the Swift late-reply note survives a TS write");
});

test("rollback: TS reads Swift-written reviews.json: jobs, results, the GitHub plan and the write-up", () => {
  const job = R.getJob("f2a3b4c5");
  assert.ok(job?.result);
  assert.equal(job.status, "awaiting_approval");
  assert.equal(job.result.findings[0].path, "src/retry.ts");
  const plan = R.githubReviewPlan(job.result);
  assert.ok("event" in plan && plan.event === "COMMENT" && plan.comments[0].path === "src/retry.ts" && plan.comments[0].line === 42);
  const doc = R.renderDocSection(job, job.result);
  assert.ok(doc.includes("Fix the retry loop") || doc.includes("재시도"), doc.slice(0, 200));
  assert.equal(R.getJob("a3b4c5d6")?.githubUrl, "https://github.com/example-org/example-repo/pull/5#pullrequestreview-1");
  R.updateJob("e1f2a3b4", (j) => void (j.status = "running"));
  const raw = JSON.parse(fs.readFileSync(path.join(stateDir, "reviews.json"), "utf8"));
  assert.equal(raw.jobs.find((j: { id: string }) => j.id === "e1f2a3b4").status, "running");
  assert.deepEqual(raw.jobs.find((j: { id: string }) => j.id === "f2a3b4c5").result.stats.minutes, 4.5, "the rest is written back as read");
  const shadowJob = raw.jobs.find((j: { id: string }) => j.id === "b4c5d6e7");
  assert.ok(R.getJob("b4c5d6e7")?.status === "not_posted" && shadowJob.shadow === true, "a shadow job stays terminal and marked");
});

test.after(() => fs.rmSync(stateDir, { recursive: true, force: true }));
