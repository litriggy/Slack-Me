// Shadow and the pack (wave 2, lead decision L8, as the Swift bot): under shadow no pack execute at all — the owner's own
// request, a pack's autoExecute, ✅ and ❌ — and no approval status change; the would-be decision is recorded once per
// approval per process (activity `action` "shadow" + approvalText.shadowSkipped, which poll.ts's post() writes to
// state/shadow.log). Expiry runs as usual. DRY_RUN=1 in live mode keeps the dry-run execute.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import type { Config } from "../src/config.ts";

process.env.SLACKME_TEST_STATE_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "acs-shadow-approvals-"));
delete process.env.DRY_RUN;
const { loadConfig } = await import("../src/config.ts");
const P = await import("../src/packs.ts");
const { Core } = await import("../src/core.ts");
const { approvalText } = await import("../src/messages.ts");
const { ACTIVITY_FILE } = await import("../src/activity.ts");

const OWNER = "U0FAKEOWNER";
const COLL = "U0FAKECOLL1";
const calls: string[] = [];
const fake: import("../src/packs.ts").Pack = {
  name: "fake-shadow-pack",
  actionTypes: ["fake_ping"],
  parseAction: (obj) => ({ ok: true, action: { type: "fake_ping", n: obj.n } }),
  describeAction: (a) => `ping ${a.n}`,
  actionKey: (a) => `ping:${(a as { n: number }).n}`,
  actions: (_cfg: Config) => ({
    policy: () => [],
    notReady: () => null,
    preflight: async (a) => `preflight ${a.n}`,
    autoExecute: (a) => Number(a.n) >= 900, // "a network where nothing has real value"
    approvalRequest: (o) => `please approve #${o.id}${o.dryRun ? " [dry]" : ""}`,
    alreadyDone: (id) => `already #${id}`,
    async execute(a, o) {
      calls.push(`execute ${a.n} dryRun=${o.dryRun}`);
      return { status: "done", result: `r${a.n}`, text: `pinged ${a.n}`, spent: 1n, activity: { status: "success" } };
    },
  }),
};
P.packs.push(fake);

const cfg = loadConfig();
const shadowCore = new Core(cfg, OWNER, "Alex", "markdown", true);
type Proposal = { text: string; approvalId?: string };
const propose = (core: InstanceType<typeof Core>, requester: string, n: number, threadTs: string) =>
  (core as unknown as { proposal(i: unknown, a: unknown): Promise<Proposal> }).proposal(
    { channel: "C0FAKECHAN1", threadTs, messageTs: `${threadTs}9`, requester, reason: "mention", thread: [] },
    { type: "fake_ping", n },
  );
const OK = [{ name: "white_check_mark", users: [OWNER] }];
const NO = [{ name: "x", users: [OWNER] }];
const shadowLines = () =>
  fs.existsSync(ACTIVITY_FILE)
    ? fs.readFileSync(ACTIVITY_FILE, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((e) => e.kind === "action")
    : [];

test("shadowSkipped is the Swift bot's text", () => {
  assert.equal(approvalText.shadowSkipped("a1b2c3d4"), "`#a1b2c3d4` shadow 모드라 실행 안 했어요");
});

test("shadow: ✅ on a colleague's request never runs the pack; it stays pending; logged once", async () => {
  const req = await propose(shadowCore, COLL, 1, "10.1");
  assert.ok(req.approvalId);
  assert.equal(req.text, `please approve #${req.approvalId} [dry]`, "the request itself still goes (to shadow.log), marked dry");
  assert.ok(shadowCore.bind(req.approvalId!, "10.5"));
  const first = await shadowCore.decide(req.approvalId!, OK);
  assert.equal(first?.text, approvalText.shadowSkipped(req.approvalId!));
  assert.equal(await shadowCore.decide(req.approvalId!, OK), null, "once per approval per process, not every tick");
  assert.equal(await shadowCore.decide(req.approvalId!, OK), null);
  assert.deepEqual(calls, [], "no execute, not even a dry run");
  const rec = shadowCore.approvals.get(req.approvalId!);
  assert.equal(rec?.status, "pending", "the live bot can still act on it");
  assert.equal(rec?.result, undefined);
  assert.equal(shadowCore.approvals.pending().length, 1);
  const lines = shadowLines().filter((e) => e.text === "ping 1");
  assert.equal(lines.length, 1);
  assert.equal(lines[0].status, "shadow");
  assert.equal(lines[0].note, "승인(✅)");
  assert.equal(lines[0].requester, COLL);
});

test("shadow: ❌ is not applied either — still pending, logged once", async () => {
  const req = await propose(shadowCore, COLL, 2, "11.1");
  shadowCore.bind(req.approvalId!, "11.5");
  assert.equal((await shadowCore.decide(req.approvalId!, NO))?.text, approvalText.shadowSkipped(req.approvalId!));
  assert.equal(await shadowCore.decide(req.approvalId!, NO), null);
  assert.equal(shadowCore.approvals.get(req.approvalId!)?.status, "pending");
  assert.equal(shadowLines().filter((e) => e.text === "ping 2" && e.note === "거절(❌)").length, 1);
});

test("shadow: the owner's own request and a pack's autoExecute never reach execute", async () => {
  const own = await propose(shadowCore, OWNER, 3, "12.1");
  assert.equal(own.approvalId, undefined);
  assert.match(own.text, /^`#\w+` shadow 모드라 실행 안 했어요$/);
  const auto = await propose(shadowCore, COLL, 900, "13.1");
  assert.match(auto.text, /^`#\w+` shadow 모드라 실행 안 했어요$/);
  assert.deepEqual(calls, []);
  const today = new Date().toISOString().slice(0, 10);
  assert.equal(shadowCore.approvals.spentToday(today), 0n, "nothing spent");
  for (const id of [own.text, auto.text].map((t) => /#(\w+)/.exec(t)![1])) {
    const rec = shadowCore.approvals.get(id);
    assert.equal(rec?.status, "pending", "record left as created");
    assert.equal(rec?.approvalMsgTs, "", "never listed as pending, nothing to react to");
  }
  assert.equal(shadowLines().filter((e) => e.note === "바로 실행(주인 요청·자동)").length, 2);
});

test("shadow: expiry runs as usual", async () => {
  const req = await propose(shadowCore, COLL, 4, "14.1");
  shadowCore.bind(req.approvalId!, "14.5");
  const file = path.join(process.env.SLACKME_TEST_STATE_DIR!, "approvals.json");
  const data = JSON.parse(fs.readFileSync(file, "utf8"));
  for (const a of data.approvals) if (a.id === req.approvalId) a.createdAt -= 365 * 86400_000;
  fs.writeFileSync(file, JSON.stringify(data, null, 2));
  assert.equal((await shadowCore.decide(req.approvalId!, []))?.text, approvalText.expired(req.approvalId!));
  assert.equal(shadowCore.approvals.get(req.approvalId!)?.status, "expired");
  assert.deepEqual(calls, []);
});

test("live with DRY_RUN=1 (not shadow): ✅ still runs the pack's execute as a dry run", async () => {
  process.env.DRY_RUN = "1";
  try {
    const live = new Core(cfg, OWNER, "Alex", "markdown");
    const req = await propose(live, COLL, 5, "15.1");
    assert.equal(req.text, `please approve #${req.approvalId} [dry]`);
    live.bind(req.approvalId!, "15.5");
    assert.equal((await live.decide(req.approvalId!, OK))?.text, "pinged 5");
    assert.deepEqual(calls, ["execute 5 dryRun=true"]);
    assert.equal(live.approvals.get(req.approvalId!)?.status, "done");
  } finally {
    delete process.env.DRY_RUN;
  }
});

test("live (no DRY_RUN): unchanged — ✅ runs, ❌ rejects", async () => {
  calls.length = 0;
  const live = new Core(cfg, OWNER, "Alex", "markdown");
  const a = await propose(live, COLL, 6, "16.1");
  live.bind(a.approvalId!, "16.5");
  assert.equal((await live.decide(a.approvalId!, OK))?.text, "pinged 6");
  assert.deepEqual(calls, ["execute 6 dryRun=false"]);
  const b = await propose(live, COLL, 7, "17.1");
  live.bind(b.approvalId!, "17.5");
  assert.equal((await live.decide(b.approvalId!, NO))?.text, approvalText.rejected(b.approvalId!));
  assert.equal(live.approvals.get(b.approvalId!)?.status, "rejected");
});
