/**
 * Parity vectors for scripts/app-save.ts → SlackMeKit/Save (slackme-save), agent F: every case runs the REAL TS script,
 * as the app runs it (one request on stdin, SLACKME_DATA_ROOT set, its own state dir), on a scratch data root of its own,
 * and records the reply line and everything it left in the data root (files with their text and mode, folders with
 * their mode, backups by name prefix and content). Swift replays each case in-process and must match byte for byte.
 *
 * Public run only, pack-less: src/ comes from this run's (pack-less) code root; app-save.ts, templates/ and the fixture
 * data root come from the checkout. The public stage carries none of them (export-parity.ts copies src/ and its own
 * scripts only), so the checkout is found through the stage's node_modules link, which points at <checkout>/node_modules
 * (read one level, never resolved further); a code root that has them is used directly.
 *
 * Placeholders, materialised by both sides: {data} the case's data root, {home} its HOME, {sha:<rel>} the sha256 of a
 * data-root file as the case wrote it ({sha:} = of nothing). Inputs never carry absolute paths.
 */
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";

type Files = Record<string, { text: string; mode?: number }>;
interface Case {
  name: string;
  /** Relative to the case dir; init cases use a nested path with spaces that does not exist yet. */
  data?: string;
  files?: Files;
  env?: Record<string, string>;
  op?: Json;
  raw?: string;
  lock?: "fresh" | "stale";
}

const sha = (b: string | Buffer) => createHash("sha256").update(b).digest("hex");

function checkoutOf(v: ParityContext): string {
  const has = (r: string) => fs.existsSync(path.join(r, "scripts", "app-save.ts")) && fs.existsSync(path.join(r, "templates", "config.json"));
  if (has(v.codeRoot)) return v.codeRoot;
  const link = path.join(v.codeRoot, "node_modules");
  if (fs.lstatSync(link).isSymbolicLink()) {
    const root = path.dirname(path.resolve(v.codeRoot, fs.readlinkSync(link)));
    if (has(root)) return root;
  }
  throw new Error("save-ops: cannot find scripts/app-save.ts and templates/ next to this run's code root");
}

/** Every folder and file under `dir` except the lock and backups (reported apart), sorted, placeholders put back. */
function listing(dir: string, norm: (s: string) => string): Json {
  const out: Json[] = [];
  const walk = (d: string, rel: string) => {
    for (const name of fs.readdirSync(d).sort()) {
      const r = rel ? `${rel}/${name}` : name;
      const p = path.join(d, name);
      const st = fs.lstatSync(p);
      const mode = (st.mode & 0o777).toString(8);
      if (st.isDirectory()) {
        out.push({ path: r, dir: true, mode });
        walk(p, r);
      } else if (!(r.startsWith("state/edits/") && (name === ".lock" || name.endsWith(".bak")))) {
        out.push({ path: r, mode, text: norm(fs.readFileSync(p, "utf8")) });
      }
    }
  };
  if (fs.existsSync(dir)) walk(dir, "");
  return out;
}

function backups(dir: string): Json {
  const edits = path.join(dir, "state", "edits");
  if (!fs.existsSync(edits)) return [];
  return fs
    .readdirSync(edits)
    .filter((f) => f.endsWith(".bak"))
    .sort()
    .map((f) => ({ name: f.replace(/-\d{8}T\d{6}-\d+\.bak$/, ""), mode: (fs.statSync(path.join(edits, f)).mode & 0o777).toString(8), text: fs.readFileSync(path.join(edits, f), "utf8") }));
}

export default async function saveVectors(v: ParityContext): Promise<void> {
  if (v.mode !== "public") return; // pack-less only: a pack's paths and checks are tested against the fake pack in Swift
  const checkout = checkoutOf(v);
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "slackme-save-ops-"));
  const oldMask = process.umask(0o022);
  try {
    // A pack-less code tree for the script: this run's src/, the checkout's app-save.ts and templates/.
    const tree = path.join(scratch, "code");
    fs.cpSync(path.join(v.codeRoot, "src"), path.join(tree, "src"), { recursive: true });
    if (fs.existsSync(path.join(tree, "src", "actions"))) throw new Error("save-ops: the public tree must be pack-less");
    fs.mkdirSync(path.join(tree, "scripts"));
    fs.copyFileSync(path.join(checkout, "scripts", "app-save.ts"), path.join(tree, "scripts", "app-save.ts"));
    fs.cpSync(path.join(checkout, "templates"), path.join(tree, "templates"), { recursive: true });
    fs.copyFileSync(path.join(v.codeRoot, "package.json"), path.join(tree, "package.json"));
    fs.symlinkSync(path.join(v.codeRoot, "node_modules"), path.join(tree, "node_modules"));
    const fixture = path.join(checkout, "test", "fixtures", "data-root");
    const CONFIG = fs.readFileSync(path.join(fixture, "config", "slackme.json"), "utf8");
    const AGENTS = fs.readFileSync(path.join(fixture, "workspace", "AGENTS.md"), "utf8");
    const base: Files = { "config/slackme.json": { text: CONFIG }, "workspace/AGENTS.md": { text: AGENTS } };
    const cfg = JSON.parse(CONFIG);
    const withCfg = (patch: Record<string, unknown>): Files => ({ ...base, "config/slackme.json": { text: `${JSON.stringify({ ...cfg, ...patch }, null, 2)}\n` } });
    const patch = (changes: Json, extra: Record<string, Json> = {}): Json => ({ kind: "config", mode: "patch", baseSha: "{sha:config/slackme.json}", changes, ...extra });
    const doc = (file: Json, text: Json, baseSha = "{sha:workspace/AGENTS.md}"): Json => ({ kind: "doc", file, baseSha, text });
    const FAKE_TOKEN = `${["sk", "ant", "oat01"].join("-")}-FAKEFAKEFAKEFAKEFAKEFAKE_test`;
    const initOp = {
      kind: "init", principal: { name: "민준", role: "백엔드 엔지니어", pronoun: "they" }, slackUserId: "U0FAKEUSER1",
      channels: [{ id: "C0FAKECHAN1", name: "#dev" }], repos: ["https://github.com/example-org/example-repo"], postMode: "shadow", workspaceUrl: "https://example.slack.com/",
    };
    const fresh = "Application Support/SlackMe";
    const initWith = (o: Record<string, Json>): Json => ({ ...initOp, ...o });

    const cases: Case[] = [
      // config: patch
      { name: "config: stale base", files: base, op: { kind: "config", mode: "patch", baseSha: "stale", changes: [] } },
      { name: "config: an ordinary setting, a block created", files: base, op: patch([{ path: ["answer", "timeoutSec"], value: 400 }]) },
      { name: "config: a risky path unconfirmed", files: base, op: patch([{ path: ["review", "repos"], value: ["example-org/*", "example-org/x"] }]) },
      { name: "config: a risky path confirmed by its parent", files: base, op: patch([{ path: ["review", "repos"], value: ["example-org/x"] }], { confirmedPaths: ["review"] }) },
      { name: "config: channels outside the allowlist are said", files: base, op: patch([{ path: ["trigger", "questionChannels"], value: ["C0FAKECHAN2", "C0FAKECHAN9"] }, { path: ["knowledge", "channels"], value: ["C0FAKECHAN7"] }], { confirmedPaths: ["trigger.questionChannels", "knowledge.channels"] }) },
      { name: "config: a whole block deleted", files: base, op: patch([{ path: ["review"], delete: true }]) },
      { name: "config: a block added whole asks for its risky leaf", files: withCfg({ review: undefined }), op: patch([{ path: ["review", "autoApprove"], value: true }]) },
      { name: "config: practice mode off needs a confirm", files: base, op: patch([{ path: ["trigger", "postMode"], value: "live" }]) },
      { name: "config: practice mode on needs none", files: withCfg({ trigger: { ...cfg.trigger, postMode: "live" } }), op: patch([{ path: ["trigger", "postMode"], value: "shadow" }]) },
      { name: "config: the bot mark on needs none", files: base, op: patch([{ path: ["trigger", "markPosts"], value: true }]) },
      { name: "config: team authors and the poster model need a confirm", files: base, op: patch([{ path: ["knowledge", "teamAuthors"], value: ["a"] }, { path: ["trigger", "posterModel"], value: "opus" }]) },
      { name: "config: nothing changes", files: base, op: patch([{ path: ["trigger", "dms"], value: true }]) },
      { name: "config: an invalid value", files: base, op: patch([{ path: ["answer", "timeoutSec"], value: -5 }]) },
      { name: "config: a token-shaped value", files: base, op: patch([{ path: ["slack", "workspaceUrl"], value: "xoxb-FAKE0123456789-FAKE" }]) },
      { name: "config: a known secret from .env", files: { ...base, ".env": { text: "MY_API_KEY=FAKEsecretvalue1234567890\n", mode: 0o600 } }, op: patch([{ path: ["principal", "role"], value: "FAKEsecretvalue1234567890" }]) },
      { name: "config: a forbidden path", files: base, op: patch([{ path: ["__proto__", "x"], value: 1 }]) },
      { name: "config: an empty path", files: base, op: patch([{ path: [], value: 1 }]) },
      { name: "config: a path through a value", files: base, op: patch([{ path: ["slack", "workspaceUrl", "x"], value: 1 }]) },
      { name: "config: a path through an inherited name", files: base, op: patch([{ path: ["trigger", "toString", "x"], value: 1 }]) },
      { name: "config: a path that is not a list", files: base, op: patch([{ path: "trigger", value: 1 }]) },
      { name: "config: an array element, unconfirmed", files: base, op: patch([{ path: ["repos", 0, "branch"], value: "dev" }]) },
      { name: "config: an array element, confirmed", files: base, op: patch([{ path: ["repos", "0", "branch"], value: "dev" }], { confirmedPaths: ["repos"] }) },
      { name: "config: an array grown past its end", files: base, op: patch([{ path: ["trigger", "channels", 3], value: "C0FAKECHAN3" }], { confirmedPaths: ["trigger.channels"] }) },
      { name: "config: an array element deleted", files: base, op: patch([{ path: ["review", "repos", 0], delete: true }], { confirmedPaths: ["review.repos"] }) },
      { name: "config: an array's length", files: base, op: patch([{ path: ["trigger", "channels", "length"], value: 1 }], { confirmedPaths: ["trigger.channels"] }) },
      { name: "config: a change without a value", files: base, op: patch([{ path: ["watcher", "enabled"] }]) },
      { name: "config: two changes to one path", files: base, op: patch([{ path: ["answer", "model"], value: "opus" }, { path: ["answer", "model"], value: "haiku" }, { path: ["answer", "quickModel"], value: "opus" }], { confirmedPaths: ["answer"] }) },
      { name: "config: changes that are not a list", files: base, op: patch({ a: 1 }) },
      { name: "config: confirmedPaths that are not a list", files: base, op: patch([{ path: ["review", "enabled"], value: false }], { confirmedPaths: "review" }) },
      { name: "config: a change that is null", files: base, op: patch([null]) },
      // config: replace
      { name: "config: replace with broken JSON", files: base, op: { kind: "config", mode: "replace", baseSha: "{sha:config/slackme.json}", text: '{"a": }' } },
      { name: "config: replace without a final newline", files: base, op: { kind: "config", mode: "replace", baseSha: "{sha:config/slackme.json}", text: JSON.stringify({ ...cfg, persona: { learnVoice: false } }), confirmedPaths: [] } },
      { name: "config: replace with text that is not a string", files: base, op: { kind: "config", mode: "replace", baseSha: "{sha:config/slackme.json}", text: 5 } },
      { name: "config: replace with no text", files: base, op: { kind: "config", baseSha: "{sha:config/slackme.json}" } },
      // config: files
      { name: "config: no config file", files: {}, op: { kind: "config", mode: "patch", baseSha: "{sha:}", changes: [] } },
      { name: "config: a broken config file", files: { "config/slackme.json": { text: "{ nope" } }, op: { kind: "config", mode: "patch", baseSha: "{sha:config/slackme.json}", changes: [] } },
      { name: "config: the file's mode is kept", files: { ...base, "config/slackme.json": { text: CONFIG, mode: 0o640 } }, op: patch([{ path: ["persona", "learnVoice"], value: false }]) },
      { name: "config: another save holds the lock", files: base, lock: "fresh", op: patch([{ path: ["persona", "learnVoice"], value: false }]) },
      { name: "config: a stale lock is taken over", files: base, lock: "stale", op: patch([{ path: ["persona", "learnVoice"], value: false }]) },
      // doc
      { name: "doc: AGENTS.md", files: base, op: doc("agents", "새 규칙\n") },
      { name: "doc: decisions, not made yet", files: base, op: doc("decisions", "# 결정\n", "{sha:}") },
      { name: "doc: chat-decisions", files: { ...base, "workspace/knowledge/owner-chat-decisions.md": { text: "old\n", mode: 0o600 } }, op: doc("chat-decisions", "new\n", "{sha:workspace/knowledge/owner-chat-decisions.md}") },
      { name: "doc: a private term", files: base, env: { PRIVATE_TERMS: " FakeProjectX ,ab" }, op: doc("agents", "about fakeprojectx\n") },
      { name: "doc: a token", files: base, op: doc("agents", "ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234\n") },
      { name: "doc: a private key", files: base, op: doc("agents", "-----BEGIN FAKE PRIVATE KEY-----\n") },
      { name: "doc: unchanged", files: base, op: doc("agents", AGENTS) },
      { name: "doc: changed meanwhile", files: base, op: doc("agents", "x\n", "stale") },
      { name: "doc: profile files by name", files: withCfg({ knowledge: { ...cfg.knowledge, ownerProfileFiles: ["{data}/profile/me.md", "~/notes/style.md"] } }), op: doc("profile:style.md", "my style\n", "{sha:}") },
      { name: "doc: a profile file not listed", files: base, op: doc("profile:nobody.md", "x\n", "{sha:}") },
      { name: "doc: not an editable file", files: base, op: doc("secrets", "x\n") },
      { name: "doc: a file key that is not a string", files: base, op: doc(5, "x\n") },
      { name: "doc: no text", files: base, op: doc("agents", null) },
      { name: "doc: a profile with a broken config", files: withCfg({ trigger: { ...cfg.trigger, postMode: "loud" } }), op: doc("profile:me.md", "x\n", "{sha:}") },
      // init
      { name: "init: a new install", data: fresh, op: initOp },
      { name: "init: refused when a config exists", files: base, op: initOp },
      { name: "init: a name with a quote", data: fresh, op: initWith({ principal: { name: 'Al"ex' } }) },
      { name: "init: no principal", data: fresh, op: { kind: "init", slackUserId: "U0FAKEUSER1" } },
      { name: "init: a member id that is not one", data: fresh, op: initWith({ slackUserId: "C0FAKECHAN1" }) },
      { name: "init: a role of two lines", data: fresh, op: initWith({ principal: { name: "민준", role: "a\nb" } }) },
      { name: "init: a channel id that is not one", data: fresh, op: initWith({ channels: [{ id: "c0fake", name: "x" }] }) },
      { name: "init: a repo that is not GitHub", data: fresh, op: initWith({ repos: ["https://gitlab.com/example-org/x"] }) },
      { name: "init: a workspace that is not Slack's", data: fresh, op: initWith({ workspaceUrl: "https://example.org" }) },
      { name: "init: repos deduped, names kept apart; channel names trimmed; live; an enterprise workspace", data: fresh, op: initWith({ principal: { name: " Alex ", role: " SRE ", pronoun: "she" }, repos: ["https://github.com/example-org/x", "https://github.com/other-org/x.git", "https://github.com/example-org/x/"], channels: [{ id: " C0FAKECHAN1 ", name: `#${"긴".repeat(90)}` }, { id: "G0FAKEGRP01" }, { id: "C0FAKECHAN1", name: "again" }], postMode: "live", workspaceUrl: " https://example.enterprise.slack.com// " }) },
      { name: "init: an .env that is there already", data: fresh, files: { ".env": { text: "export APPROVER_NAME=old\nOTHER=1\r\nAPPROVER_NAME=older\n\n\n", mode: 0o644 } }, op: initOp },
      { name: "init: channels that are not a list", data: fresh, op: initWith({ channels: "C0FAKECHAN1" }) },
      { name: "init: repos that are a number", data: fresh, op: initWith({ repos: 5 }) },
      { name: "init: repos that are a string", data: fresh, op: initWith({ repos: "https://github.com/a/b" }) },
      // secret
      { name: "secret: a token", files: base, op: { kind: "secret", key: "CLAUDE_CODE_OAUTH_TOKEN", value: ` ${FAKE_TOKEN} ` } },
      { name: "secret: a key not allowed", files: base, op: { kind: "secret", key: "OTHER_KEY_FILE", value: "/tmp/key-file-path-xx" } },
      { name: "secret: a value of the wrong shape", files: base, op: { kind: "secret", key: "ANTHROPIC_API_KEY", value: "short\nINJECT=1" } },
      { name: "secret: duplicates collapse, other lines kept", files: { ...base, ".env": { text: "A=1\nCLAUDE_CODE_OAUTH_TOKEN=old-value-one-xxxxxxxxxxxxxxxx\r\n  export CLAUDE_CODE_OAUTH_TOKEN = old-two\n#CLAUDE_CODE_OAUTH_TOKEN=c\n", mode: 0o644 } }, op: { kind: "secret", key: "CLAUDE_CODE_OAUTH_TOKEN", value: FAKE_TOKEN } },
      { name: "secret: a data root that is not there yet", data: fresh, op: { kind: "secret", key: "ANTHROPIC_API_KEY", value: FAKE_TOKEN } },
      // the request itself
      { name: "request: not JSON", files: base, raw: `{"kind":"secret","value":"${FAKE_TOKEN}` },
      { name: "request: null", files: base, raw: "null" },
      { name: "request: an unknown kind", files: base, op: { kind: "nope" } },
      { name: "request: a list", files: base, op: [1, 2] },
    ];

    for (const [i, c] of cases.entries()) {
      const dir = path.join(scratch, `case-${i}`);
      const data = path.join(dir, c.data ?? "data");
      const home = path.join(dir, "home");
      fs.mkdirSync(home, { recursive: true });
      if (c.files && Object.keys(c.files).length) fs.mkdirSync(data, { recursive: true });
      else if (!c.data) fs.mkdirSync(data, { recursive: true });
      const fill = (s: string) => s.split("{data}").join(data).split("{home}").join(home);
      for (const [rel, f] of Object.entries(c.files ?? {})) {
        fs.mkdirSync(path.dirname(path.join(data, rel)), { recursive: true });
        fs.writeFileSync(path.join(data, rel), fill(f.text));
        fs.chmodSync(path.join(data, rel), f.mode ?? 0o644);
      }
      if (c.lock) {
        const lock = path.join(data, "state", "edits", ".lock");
        fs.mkdirSync(path.dirname(lock), { recursive: true, mode: 0o700 });
        fs.writeFileSync(lock, "", { mode: 0o600 });
        if (c.lock === "stale") fs.utimesSync(lock, new Date(Date.now() - 120_000), new Date(Date.now() - 120_000));
      }
      const shaOf = (rel: string) => (rel ? sha(fs.readFileSync(path.join(data, rel))) : sha(""));
      const request = c.raw ?? fill(JSON.stringify(c.op)).replace(/\{sha:([^}]*)\}/g, (_m, rel: string) => shaOf(rel));
      const env = { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TZ: "UTC", LANG: "en_US.UTF-8", SLACKME_DATA_ROOT: data, ...(c.env ?? {}) };
      const r = spawnSync(process.execPath, ["--import", "tsx", "scripts/app-save.ts"], { cwd: tree, env, input: request, encoding: "utf8" });
      if (r.status !== 0) throw new Error(`save-ops: app-save exited ${r.status} on "${c.name}": ${r.stderr}`);
      const norm = (s: string) => s.split(data).join("{data}").split(home).join("{home}");
      v.add("save-ops", "appSave", { name: c.name, data: c.data ?? "data", files: (c.files ?? {}) as unknown as Json, env: c.env ?? {}, op: c.op ?? null, raw: c.raw ?? null, lock: c.lock ?? null }, {
        reply: norm(r.stdout),
        files: listing(data, norm),
        home: listing(home, norm),
        backups: backups(data),
      });
    }
  } finally {
    process.umask(oldMask);
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}
