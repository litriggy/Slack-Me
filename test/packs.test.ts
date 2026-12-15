// The pack seam with a fake pack: an <action> type the core does not know is parsed by its pack, and the core runs
// the approval flow around the pack's handler (dedupe, policy, readiness, the owner's own request, ✅ / ❌, results).
import assert from "node:assert/strict";
import test from "node:test";
import type { Config } from "../src/config.ts";

const { loadConfig } = await import("../src/config.ts");
const P = await import("../src/packs.ts");
const { parseAnswer } = await import("../src/answer.ts");
const { Core } = await import("../src/core.ts");
const { approvalText } = await import("../src/messages.ts");

const OWNER = "U0FAKEOWNER";
const calls: string[] = [];
let ready = true;

const fake: import("../src/packs.ts").Pack = {
  name: "fake-pack",
  actionTypes: ["fake_ping"],
  parseAction: (obj) => (typeof obj.n === "number" && obj.n > 0 ? { ok: true, action: { type: "fake_ping", n: obj.n } } : { ok: false, error: "n: must be a positive number" }),
  describeAction: (a) => `ping ${a.n}`,
  actionAmount: (a) => `${a.n} FAKE`,
  actionKey: (a) => `ping:${(a as { n: number }).n}`,
  actions: (cfg: Config) => ({
    policy: (a) => (Number(a.n) > 100 ? ["too many pings"] : []),
    notReady: () => (ready ? null : "fake pack is not set up here"),
    preflight: async (a) => `preflight ok for ${a.n}`,
    autoExecute: () => false,
    approvalRequest: (o) => `please approve #${o.id} (${o.preflight}) from <@${o.requester}>${o.dryRun ? " [dry]" : ""}`,
    alreadyDone: (id, result) => `already #${id} ${result ?? "running"}`,
    async execute(a, o) {
      calls.push(`execute ${a.n} ${o.id} ${cfg.principal.name}`);
      return { status: "done", result: `r${a.n}`, text: `pinged ${a.n} (#${o.id})`, spent: BigInt(Number(a.n)), activity: { status: "success", url: "https://example.invalid/r" } };
    },
  }),
  texts: { fakeText: "from the fake pack" },
  slots: {},
};
P.packs.push(fake);

const cfg = loadConfig();
const core = new Core(cfg, OWNER, "Alex", "markdown");
const input = (requester: string, threadTs = "1.1") => ({ channel: "C0FAKECHAN1", threadTs, messageTs: "1.2", requester, reason: "mention" as const, thread: [] });
const propose = (requester: string, n: number, threadTs?: string) =>
  (core as unknown as { proposal(i: unknown, a: unknown): Promise<{ text: string; approvalId?: string }> }).proposal(input(requester, threadTs), { type: "fake_ping", n });

test("packs: an unknown <action> type goes to the pack that declares it", () => {
  const p = parseAnswer('<reply>네</reply><action>{"type":"fake_ping","n":3}</action><action>{"type":"fake_ping","n":-1}</action>');
  assert.deepEqual(p.intents, [{ type: "fake_ping", n: 3 }]);
  assert.match(p.intentError ?? "", /n: must be a positive number/);
  assert.equal(P.describeAction({ type: "fake_ping", n: 3 }), "ping 3");
  assert.equal(P.actionAmount({ type: "fake_ping", n: 3 }), "3 FAKE");
  assert.equal(P.actionKey({ type: "fake_ping", n: 3 }), "ping:3");
  assert.equal(P.actionKey({ type: "nobody_FAKE", b: 1, a: 2 }), '{"a":2,"b":1,"type":"nobody_FAKE"}', "no pack: sorted JSON");
  assert.equal(P.describeAction({ type: "nobody_FAKE" }), '{"type":"nobody_FAKE"}');
  assert.equal(P.packText("fakeText", "default"), "from the fake pack");
  assert.equal(P.packText("noSuchText", "default"), "default");
});

test("packs: a colleague's request waits for the owner's ✅, then runs once", async () => {
  const req = await propose("U0FAKECOLL1", 2, "2.1");
  assert.ok(req.approvalId);
  assert.equal(req.text, `please approve #${req.approvalId} (preflight ok for 2) from <@U0FAKECOLL1>`);
  const rec = core.approvals.get(req.approvalId!);
  assert.equal(rec?.summary, "ping 2", "display-ready summary on the record");
  assert.equal(rec?.amount, "2 FAKE");
  assert.ok(core.bind(req.approvalId!, "2.5"));
  assert.equal(await core.decide(req.approvalId!, [{ name: "white_check_mark", users: ["U0FAKECOLL1"] }]), null, "only the owner's reaction counts");
  const done = await core.decide(req.approvalId!, [{ name: "white_check_mark", users: [OWNER] }]);
  assert.equal(done?.text, `pinged 2 (#${req.approvalId})`);
  assert.equal(await core.decide(req.approvalId!, [{ name: "white_check_mark", users: [OWNER] }]), null, "never twice");
  assert.equal(core.approvals.get(req.approvalId!)?.status, "done");
  assert.equal(core.approvals.get(req.approvalId!)?.result, "r2");
  assert.ok(calls.includes(`execute 2 ${req.approvalId} Alex`));
});

test("packs: ❌ cancels; the owner's own request runs right away; the same request twice runs once", async () => {
  const req = await propose("U0FAKECOLL1", 4, "3.1");
  core.bind(req.approvalId!, "3.5");
  const no = await core.decide(req.approvalId!, [{ name: "x", users: [OWNER] }]);
  assert.equal(no?.text, approvalText.rejected(req.approvalId!));
  const own = await propose(OWNER, 5, "4.1");
  assert.equal(own.approvalId, undefined);
  assert.match(own.text, /^pinged 5 \(#\w+\)$/);
  const again = await propose(OWNER, 5, "4.1");
  assert.match(again.text, /^already #\w+ r5$/, "same thread, same action: not run again");
  assert.equal(core.approvals.spentToday(new Date().toISOString().slice(0, 10)) >= 5n, true, "the pack's spend is counted");
});

test("packs: policy problems and an unready pack are said, nothing runs", async () => {
  const before = calls.length;
  assert.equal((await propose(OWNER, 500, "5.1")).text, approvalText.policyBlocked(["too many pings"]));
  ready = false;
  assert.equal((await propose(OWNER, 6, "5.2")).text, "fake pack is not set up here");
  ready = true;
  assert.equal(calls.length, before);
});

test("packs: approval controls and the core's own config checks", () => {
  const c = P.approvalControls(cfg);
  assert.equal(c.approveEmoji, "white_check_mark");
  assert.equal(c.rejectEmoji, "x");
  assert.ok(c.ttlMin > 0);
  assert.ok(P.packFlags(null) && typeof P.packFlags(null) === "object");
  const h = P.packHealth(cfg);
  assert.ok(Array.isArray(h.status) && h.status.every((l) => typeof l.label === "string" && typeof l.value === "string"));
  assert.equal(typeof h.cfg, "object");
});
