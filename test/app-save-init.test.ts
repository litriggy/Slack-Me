// A shared install's first run: scripts/app-save.ts init + secret, run the way the app runs it (code root = this repo,
// data root = SLACKME_DATA_ROOT, here a folder with spaces). Nothing but what the setup screen sent may appear in it.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const data = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "acs init ")), "Application Support", "SlackMe");
const envFor = (root: string) => {
  const e: Record<string, string | undefined> = { ...process.env, SLACKME_DATA_ROOT: root };
  delete e.SLACKME_TEST_STATE_DIR; // the install's own state/ dir
  return e as NodeJS.ProcessEnv;
};
const env = envFor(data);
// Token-shaped values are built at run time, so no secret scanner mistakes this file for a leak.
const FAKE = `${["sk", "ant", "oat01"].join("-")}-FAKEFAKEFAKEFAKEFAKEFAKE_test`;

function save(op: unknown, e = env): { ok: boolean; changed?: string[]; error?: string; needsConfirm?: string[]; raw: string } {
  const r = spawnSync(process.execPath, ["--import", "tsx", "scripts/app-save.ts"], { cwd: repo, env: e, input: JSON.stringify(op), encoding: "utf8" });
  const raw = `${r.stdout}${r.stderr}`;
  return { ...JSON.parse(r.stdout.trim().split("\n").pop() || "{}"), raw };
}
const mode = (p: string) => (fs.statSync(path.join(data, p)).mode & 0o777).toString(8);
const sha = (f: string) => createHash("sha256").update(fs.readFileSync(f)).digest("hex");

test("app-save init: a new install from templates, private permissions, config last", () => {
  const r = save({
    kind: "init",
    principal: { name: "민준", role: "백엔드 엔지니어", pronoun: "they" },
    slackUserId: "U0FAKEUSER1",
    channels: [{ id: "C0FAKECHAN1", name: "#dev" }],
    repos: ["https://github.com/example-org/example-repo"],
    postMode: "shadow",
    workspaceUrl: "https://example.slack.com/",
  });
  assert.equal(r.ok, true, r.error);
  assert.ok(r.changed?.includes("config/slackme.json"));
  for (const f of ["config/slackme.json", ".env", "workspace/AGENTS.md", "profile/owner-preferences.md"]) assert.ok(fs.existsSync(path.join(data, f)), f);
  assert.ok(!fs.existsSync(path.join(data, "config/ambient-cs.json")), "new installs get the new name only");
  assert.equal(mode(".env"), "600");
  assert.equal(mode("config/slackme.json"), "600");
  assert.equal(mode("state"), "700");
  assert.equal(mode(".claude-home"), "700");
  const cfg = JSON.parse(fs.readFileSync(path.join(data, "config/slackme.json"), "utf8"));
  assert.equal(cfg.principal.name, "민준");
  assert.equal(cfg.trigger.postMode, "shadow");
  assert.equal(cfg.trigger.markPosts, true);
  assert.equal(cfg.review.enabled, false);
  assert.deepEqual(cfg.repos, [{ name: "example-repo", slug: "example-org/example-repo", branch: "main" }]);
  assert.deepEqual(cfg.trigger.channels, ["C0FAKECHAN1"]);
  assert.deepEqual(cfg.knowledge.channels, ["C0FAKECHAN1"]);
  assert.equal(cfg.slack.workspaceUrl, "https://example.slack.com");
  const envText = fs.readFileSync(path.join(data, ".env"), "utf8");
  assert.match(envText, /^APPROVER_USER_ID=U0FAKEUSER1$/m);
  assert.match(envText, /^APPROVER_NAME="?민준"?$/m);
  // The template carries nobody's data: only what the setup screen sent ends up in the config.
  const text = fs.readFileSync(path.join(data, "config/slackme.json"), "utf8");
  for (const id of text.match(/\b[UCGDT]0[A-Z0-9]{6,}\b/g) ?? []) assert.ok(["U0FAKEUSER1", "C0FAKECHAN1"].includes(id), id);
  assert.equal(save({ kind: "init", principal: { name: "x" }, slackUserId: "U0FAKEUSER1" }).ok, false, "never overwrites a config");
});

test("app-save init: an install set up before the rename (config/ambient-cs.json) is never set up again", () => {
  const old = fs.mkdtempSync(path.join(os.tmpdir(), "acs old "));
  fs.mkdirSync(path.join(old, "config"));
  fs.writeFileSync(path.join(old, "config", "ambient-cs.json"), "{}\n", { mode: 0o600 });
  const r = save({ kind: "init", principal: { name: "민준" }, slackUserId: "U0FAKEUSER1" }, envFor(old));
  assert.equal(r.ok, false);
  assert.ok(!fs.existsSync(path.join(old, "config", "slackme.json")));
  assert.deepEqual(fs.readdirSync(path.join(old, "config")), ["ambient-cs.json"], "no second config");
  for (const f of [".env", "workspace", "profile"]) assert.ok(!fs.existsSync(path.join(old, f)), `${f} not created`);
});

test("app-save secret: token into .env 0600, never echoed; bad keys and shapes refused", () => {
  const r = save({ kind: "secret", key: "CLAUDE_CODE_OAUTH_TOKEN", value: FAKE });
  assert.equal(r.ok, true, r.error);
  assert.deepEqual(r.changed, ["CLAUDE_CODE_OAUTH_TOKEN"]);
  assert.ok(!r.raw.includes(FAKE), "the value never comes back");
  assert.match(fs.readFileSync(path.join(data, ".env"), "utf8"), new RegExp(`^CLAUDE_CODE_OAUTH_TOKEN=${FAKE}$`, "m"));
  assert.match(fs.readFileSync(path.join(data, ".env"), "utf8"), /^APPROVER_USER_ID=U0FAKEUSER1$/m, "other keys kept");
  assert.equal(mode(".env"), "600");
  const bad = save({ kind: "secret", key: "CLAUDE_CODE_OAUTH_TOKEN", value: "short\nINJECT=1" });
  assert.equal(bad.ok, false);
  assert.ok(!bad.raw.includes("INJECT"));
  assert.equal(save({ kind: "secret", key: "SIGNER_KEY_FILE", value: "/tmp/key-file-path-xx" }).ok, false);
});

test("a new install renders its own persona and its guards pass the self-check", () => {
  const r = spawnSync(
    process.execPath,
    ["--import", "tsx", "-e", `const a = await import(${JSON.stringify(path.join(repo, "src/answer.ts"))}); const h = await import(${JSON.stringify(path.join(repo, "src/hookcmd.ts"))}); console.log(JSON.stringify({ head: a.ANSWER_SYSTEM_PROMPT.slice(0, 60), actions: a.ANSWER_SYSTEM_PROMPT.includes("Optionally, after the reply"), placeholders: a.ANSWER_SYSTEM_PROMPT.includes("{{"), guards: h.selfCheckGuards({ claudeVersion: () => "2.1.346 (Claude Code)" }) }));`],
    { cwd: repo, env, encoding: "utf8" }, // the app starts node in the code root (tsx resolves from there)
  );
  const out = JSON.parse(r.stdout.trim().split("\n").pop() || "{}");
  assert.ok(String(out.head).startsWith("You are 민준 — 백엔드 엔지니어 — replying in Slack"), out.head);
  assert.equal(out.actions, false, "review off, no pack actions configured");
  assert.equal(out.placeholders, false);
  assert.deepEqual(out.guards, []);
});

test("app-save config: risky paths need a confirmation; blocks the core does not know are kept", () => {
  const file = path.join(data, "config/slackme.json");
  const cfg = JSON.parse(fs.readFileSync(file, "utf8"));
  cfg.zzFakePack = { anything: [1, 2], nested: { kept: true } };
  fs.writeFileSync(file, `${JSON.stringify(cfg, null, 2)}\n`);
  const unconfirmed = save({ kind: "config", mode: "patch", baseSha: sha(file), changes: [{ path: ["review", "repos"], value: ["example-org/*"] }] });
  assert.deepEqual(unconfirmed.needsConfirm, ["review.repos"]);
  const ok = save({ kind: "config", mode: "patch", baseSha: sha(file), changes: [{ path: ["review", "repos"], value: ["example-org/*"] }], confirmedPaths: ["review.repos"] });
  assert.equal(ok.ok, true, ok.error);
  const after = JSON.parse(fs.readFileSync(file, "utf8"));
  assert.deepEqual(after.review.repos, ["example-org/*"]);
  assert.deepEqual(after.zzFakePack, { anything: [1, 2], nested: { kept: true } });
  const plain = save({ kind: "config", mode: "patch", baseSha: sha(file), changes: [{ path: ["answer", "timeoutSec"], value: 400 }] });
  assert.equal(plain.ok, true, "an ordinary setting needs no confirmation");
  assert.equal(save({ kind: "config", mode: "patch", baseSha: "stale", changes: [{ path: ["answer", "timeoutSec"], value: 401 }] }).ok, false, "a stale base never writes");
});

test("app-save: duplicate .env keys collapse to one; a malformed request never echoes its input", () => {
  fs.appendFileSync(path.join(data, ".env"), `CLAUDE_CODE_OAUTH_TOKEN=old-value-one-xxxxxxxxxxxxxxxx\nCLAUDE_CODE_OAUTH_TOKEN=old-value-two-xxxxxxxxxxxxxxxx\n`);
  assert.equal(save({ kind: "secret", key: "CLAUDE_CODE_OAUTH_TOKEN", value: FAKE }).ok, true);
  const lines = fs.readFileSync(path.join(data, ".env"), "utf8").split("\n").filter((l) => l.startsWith("CLAUDE_CODE_OAUTH_TOKEN="));
  assert.deepEqual(lines, [`CLAUDE_CODE_OAUTH_TOKEN=${FAKE}`]);
  const r = spawnSync(process.execPath, ["--import", "tsx", "scripts/app-save.ts"], { cwd: repo, env, input: `{"kind":"secret","value":"${FAKE}`, encoding: "utf8" });
  assert.ok(!`${r.stdout}${r.stderr}`.includes("FAKEFAKE"), "parse errors never quote the input");
  assert.match(r.stdout, /요청을 읽지 못했어요/);
});
