import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

process.env.SLACKME_TEST_STATE_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "acs-chat-"));
const C = await import("../src/chat-decisions.ts");

const ROOTS = ["~/work/example-repo", "~/work/example-app", "~/tmp/example-scratch"];
const H = "/Users/x";

test("work projects only, labelled like the existing entries", () => {
  assert.equal(C.workProject("/Users/x/work/example-repo", ROOTS.map((r) => r.replace("~", H)), H), "work-example-repo");
  assert.equal(C.workProject("/Users/x/work/example-repo/.claude/worktrees/abc", ROOTS.map((r) => r.replace("~", H)), H), "work-example-repo");
  assert.equal(C.workProject("/Users/x/tmp/example-scratch/src", ROOTS.map((r) => r.replace("~", H)), H), "tmp-example-scratch");
  assert.equal(C.workProject("/Users/x/work/example-repo-side", ROOTS.map((r) => r.replace("~", H)), H), null);
  assert.equal(C.workProject("/Users/x/zzfakeside-rn", ROOTS.map((r) => r.replace("~", H)), H), null);
  assert.equal(C.workProject("/Users/x", ROOTS.map((r) => r.replace("~", H)), H), null);
});

const L = (o: unknown, end = 0) => ({ text: JSON.stringify(o), end });

test("owner turns: typed text only, with the assistant's preceding text as context", () => {
  const lines = [
    L({ type: "assistant", message: { content: [{ type: "text", text: "옵션 A: 캐시 유지 / 옵션 B: 매번 조회" }] } }, 10),
    L({ type: "user", origin: { kind: "human" }, timestamp: "2026-01-02T03:04:05Z", message: { content: "B로 가자. 대신 통합 테스트 추가" } }, 20),
    L({ type: "user", origin: { kind: "task-notification" }, message: { content: "<task-notification>x</task-notification>" } }, 30),
    L({ type: "user", isMeta: true, message: { content: "<command-name>/clear</command-name>" } }, 40),
    L({ type: "user", message: { content: [{ type: "tool_result", content: "secret file" }] } }, 50),
    L({ type: "user", isSidechain: true, origin: { kind: "human" }, message: { content: "subagent prompt" } }, 60),
    L({ type: "user", origin: { kind: "human" }, message: { content: '<pasted_content id="a">long log</pasted_content>' } }, 70),
    L({ type: "user", message: { content: "legacy typed (no origin field)" } }, 80),
    { text: "{not json", end: 90 },
  ];
  const { turns } = C.ownerTurns(lines);
  assert.deepEqual(turns.map((t) => t.text), ["B로 가자. 대신 통합 테스트 추가", "legacy typed (no origin field)"]);
  assert.match(turns[0].context, /옵션 B: 매번 조회/);
  assert.equal(turns[0].end, 20);
  assert.equal(C.cleanOwnerText('봐줘 <pasted_content id="1">x</pasted_content>'), "봐줘 [붙여넣은 내용]");
  assert.equal(C.cleanOwnerText("<system-reminder>r</system-reminder>"), "");
});

test("readNewLines: only complete lines, offsets, restart on truncation", () => {
  const f = path.join(process.env.SLACKME_TEST_STATE_DIR!, "t.jsonl");
  fs.writeFileSync(f, '{"a":1}\n{"b":2}\n{"c":');
  const r1 = C.readNewLines(f, 0);
  assert.deepEqual(r1.lines.map((l) => l.text), ['{"a":1}', '{"b":2}']);
  assert.equal(r1.end, 16);
  fs.appendFileSync(f, "3}\n");
  const r2 = C.readNewLines(f, r1.end);
  assert.deepEqual(r2.lines.map((l) => l.text), ['{"c":3}']);
  assert.equal(C.readNewLines(f, 10_000).lines.length, 3); // offset beyond size → file was replaced
});

test("acceptLines: format, no duplicates, no private terms or secrets", () => {
  const existing = "- (2026-01-01 · work-example-repo) 기존 → 유지\n";
  const raw = [
    "Here are the decisions:",
    "- (2026-01-02 · work-example-repo) 캐시 → 매번 조회로 대체 — 통합 테스트 추가 조건",
    "- (2026-01-01 · work-example-repo) 기존 → 유지",
    "- (2026-01-02 · work-example-repo) zzfakeside 앱 → 출시",
    `- (2026-01-02 · work-example-repo) 키 → ${["sk", "ant"].join("-")}-abcdefghijklmnopqrstuvwx 사용`,
    "- 형식 안 맞음 → x",
    "NONE",
  ].join("\n");
  assert.deepEqual(C.acceptLines(raw, existing, [], ["zzfakeside"]), ["- (2026-01-02 · work-example-repo) 캐시 → 매번 조회로 대체 — 통합 테스트 추가 조건"]);
});

test("seedQueue: queues only allowlisted sessions written since the cutoff", async () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "acs-proj-"));
  const mk = (dir: string, name: string, cwd: string, ageMs: number) => {
    fs.mkdirSync(path.join(root, dir), { recursive: true });
    const f = path.join(root, dir, name);
    fs.writeFileSync(f, `${JSON.stringify({ type: "mode" })}\n${JSON.stringify({ type: "user", cwd, message: { content: "hi" } })}\n`);
    const t = new Date(Date.now() - ageMs);
    fs.utimesSync(f, t, t);
    return f;
  };
  // The cutoff is the bulk extraction: the decisions file's last write (here 5 days ago).
  const { KNOWLEDGE_DIR } = await import("../src/config.ts");
  const decisions = path.join(KNOWLEDGE_DIR, "owner-chat-decisions.md");
  fs.mkdirSync(KNOWLEDGE_DIR, { recursive: true });
  fs.writeFileSync(decisions, "- (2026-01-01 · work-example-repo) 기존 → 유지\n");
  const cutoff = new Date(Date.now() - 5 * 86400_000);
  fs.utimesSync(decisions, cutoff, cutoff);
  const work = mk("-w-example-repo", "a.jsonl", "/w/example-repo", 1000);
  mk("-w-zzfakeside", "b.jsonl", "/w/zzfakeside-rn", 1000);
  mk("-w-example-repo", "old.jsonl", "/w/example-repo", 10 * 86400_000);
  const cfg = { knowledge: { chatDecisions: { projects: ["/w/example-repo"], intervalMin: 30, model: "sonnet" } } } as never;
  const n = C.seedQueue(cfg, root);
  assert.equal(n, 1);
  const q = fs.readFileSync(C.QUEUE_FILE, "utf8");
  assert.ok(q.includes(work) && !q.includes("zzfakeside") && !q.includes("old.jsonl"));
});
