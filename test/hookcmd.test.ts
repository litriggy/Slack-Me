// Hooks must start from a path with spaces (a shared install sits inside an app bundle) and a guard must block on ANY
// failure: Claude Code lets a PreToolUse call through on every exit code except 2.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { guardCommand, guardHook, HOOKS, nodeScript, parseClaudeVersion, runHook, selfCheckGuards, shq, versionAtLeast } from "../src/hookcmd.ts";

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "acs hook 's test-"));
const script = path.join(dir, "exit with arg.mjs");
fs.writeFileSync(script, "process.exit(Number(process.argv[2]));\n");

test("hookcmd: quoted paths with spaces and quotes run", () => {
  assert.equal(runHook(nodeScript(script, ["0"]), {}), 0);
  assert.equal(runHook(nodeScript(script, ["3"]), {}), 3, "a PostToolUse hook keeps its own exit code");
  assert.equal(shq("a'b"), `'a'\\''b'`);
});

test("hookcmd: a guard passes only on 0 and blocks on everything else", () => {
  assert.equal(runHook(guardCommand(script, ["0"]), {}), 0);
  assert.equal(runHook(guardCommand(script, ["2"]), {}), 2);
  assert.equal(runHook(guardCommand(script, ["1"]), {}), 2, "a crash blocks");
  assert.equal(runHook(guardCommand(path.join(dir, "missing guard.ts")), {}), 2, "a missing guard blocks");
});

// The CLI is never run from the tests: the version text is passed in.
const CURRENT = () => "2.1.346 (Claude Code)";

test("hookcmd: the real guards pass their boot self-check", () => {
  assert.deepEqual(selfCheckGuards({ claudeVersion: CURRENT }), []);
});

test("hookcmd: a guard entry blocks on a timeout or a killed hook too (onFailure)", () => {
  const h = guardHook(script, ["0"]);
  assert.deepEqual(h, { type: "command", command: guardCommand(script, ["0"]), timeout: 120, onFailure: "block" });
});

test("hookcmd: every PreToolUse guard the bot hands to claude carries onFailure block", async () => {
  const { codeReviewArgs } = await import("../src/review.ts");
  const args = codeReviewArgs({ review: { claudeModel: "opus" } } as never, "/code-review high x");
  const settings = JSON.parse(args[args.indexOf("--settings") + 1]);
  const entries = settings.hooks.PreToolUse.flatMap((m: { hooks: unknown[] }) => m.hooks);
  assert.ok(entries.length > 0);
  for (const e of entries) assert.equal((e as { onFailure?: string }).onFailure, "block");
  assert.ok(String((entries[0] as { command: string }).command).includes(HOOKS.reviewBash));
});

test("claude version: parsed from the CLI's text, compared part by part", () => {
  assert.deepEqual(parseClaudeVersion("2.1.346 (Claude Code)\n"), [2, 1, 346]);
  assert.deepEqual(parseClaudeVersion("claude 10.0.3"), [10, 0, 3]);
  assert.equal(parseClaudeVersion("Claude Code"), null);
  assert.equal(parseClaudeVersion(null), null);
  assert.ok(versionAtLeast([2, 1, 295], [2, 1, 295]), "the minimum itself");
  assert.ok(versionAtLeast([2, 1, 346], [2, 1, 295]));
  assert.ok(versionAtLeast([2, 2, 0], [2, 1, 295]));
  assert.ok(versionAtLeast([3, 0, 0], [2, 1, 295]));
  assert.ok(!versionAtLeast([2, 1, 294], [2, 1, 295]));
  assert.ok(!versionAtLeast([2, 0, 999], [2, 1, 295]));
  assert.ok(!versionAtLeast([1, 9, 999], [2, 1, 295]));
});

test("hookcmd: an old or unreadable claude fails the self-check (the bot then stays in shadow)", () => {
  const old = selfCheckGuards({ claudeVersion: () => "2.1.294 (Claude Code)" });
  assert.equal(old.length, 1);
  assert.match(old[0], /2\.1\.294.*2\.1\.295/);
  const none = selfCheckGuards({ claudeVersion: () => null });
  assert.equal(none.length, 1);
  assert.match(none[0], /2\.1\.295/);
  assert.equal(selfCheckGuards({ claudeVersion: () => "garbage" }).length, 1);
});
