/**
 * The ONLY writer for the SlackMe app's editor and settings page: node --import tsx scripts/app-save.ts  (one JSON op on stdin)
 *
 *   {"kind":"config","mode":"patch","baseSha":"…","changes":[{"path":["review","maxQueue"],"value":6},{"path":["poll"],"delete":true}],"confirmedPaths":[]}
 *   {"kind":"config","mode":"replace","baseSha":"…","text":"{…}\n","confirmedPaths":["trigger.dms"]}
 *
 * A risky change is written only if the owner saw it: every changed path under RISKY, and every RISKY path whose value
 * a whole added or dropped block changes, must be covered by confirmedPaths (the same path or a parent). Anything
 * uncovered comes back as needsConfirm (with confirmGroups: each path's group) and nothing is written.
 * Packs add their own read-only and risky paths for the config blocks they own (packs.ts).
 *   {"kind":"doc","file":"agents"|"chat-decisions"|"decisions"|"profile:<basename>","baseSha":"…","text":"…"}
 *
 * First run (a shared install's setup screen), refused once a config exists (config/slackme.json):
 *   {"kind":"init","principal":{"name":"…","role":"…","pronoun":"he"|"she"|"they"},"slackUserId":"U…",
 *    "channels":[{"id":"C…","name":"…"}],"repos":["https://github.com/org/repo"],"postMode":"shadow","workspaceUrl":"https://x.slack.com"}
 *   {"kind":"secret","key":"CLAUDE_CODE_OAUTH_TOKEN"|"ANTHROPIC_API_KEY","value":"…"}   → .env (0600); the value is never echoed
 *
 * Prints ONE JSON line: {ok, sha?, changed?, warnings?, error?, conflict?, currentSha?, needsConfirm?, confirmGroups?}. Never echoes file
 * text, private terms or secrets. The bot's own rules apply: ConfigSchema via loadConfig, egressProblem with the bot's
 * PRIVATE_TERMS and known secrets. Writes are tmp + rename after a last baseSha check; the previous bytes go to
 * <STATE_DIR>/edits/<name>-<ts>.bak (0600, last 30 kept). Tests run it from a COPY of the repo (ROOT follows the file)
 * with SLACKME_TEST_STATE_DIR pointing at scratch.
 */
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { CONFIG_FILE, CONFIG_NAMES, DATA_ROOT, expandHome, KNOWLEDGE_DIR, loadConfig, PROFILE_DIR, ROOT, STATE_DIR, WORKSPACE } from "../src/config.ts";
import { privateTerms } from "../src/answer.ts";
import { egressProblem } from "../src/review-guard.ts";
import { knownSecrets } from "../src/review.ts";
import { packReadOnlyPaths, packRiskyPaths } from "../src/packs.ts";

type Change = { path: (string | number)[]; value?: unknown; delete?: boolean };
type Op =
  | { kind: "config"; mode: "patch"; baseSha: string; changes: Change[]; confirmedPaths?: string[] }
  | { kind: "config"; mode: "replace"; baseSha: string; text: string; confirmedPaths?: string[] }
  | { kind: "doc"; file: string; baseSha: string; text: string }
  | InitOp
  | SecretOp;
type InitOp = {
  kind: "init";
  principal: { name: string; role?: string; pronoun?: "he" | "she" | "they" };
  slackUserId: string;
  channels?: { id: string; name?: string }[];
  repos?: string[];
  postMode?: "live" | "shadow";
  workspaceUrl?: string;
};
type SecretOp = { kind: "secret"; key: string; value: string };
type Out = { ok: boolean; sha?: string; changed?: string[]; warnings?: string[]; error?: string; conflict?: boolean; currentSha?: string; needsConfirm?: string[]; confirmGroups?: Record<string, string> };

const EDITS = path.join(STATE_DIR, "edits");
/** Never editable from the app: paths a pack pins (e.g. what a safety check compares against). */
const READ_ONLY: string[][] = packReadOnlyPaths();
/** Saved only when listed in confirmedPaths (the app shows each one, old → new, first). Packs add to the groups. */
const RISKY: [string, string[]][] = [
  ["말하기·승인", ["trigger.channels", "trigger.questionChannels", "trigger.dms", "trigger.postMode", "trigger.markPosts", "review.enabled", "review.autoApprove", "review.ownerAutoPost"]],
  ["신원", ["principal"]],
  ["공개", ["review.site", "review.doc"]],
  ["실행", ["review.agyBin", "review.repos", "repos"]],
  ["비공개 자료", ["knowledge.chatDecisions.projects", "knowledge.ownerNotesDirs", "knowledge.ownerProfileFiles", "knowledge.channels", "knowledge.teamAuthors", "review.agyFullCheckout"]],
  ["비용", ["answer.model", "answer.deepEffort", "answer.quickModel", "answer.quickEffort", "answer.routerModel", "trigger.posterModel", "review.claudeModel", "review.codeReviewLevel", "review.agyModel", "knowledge.model", "knowledge.chatDecisions.model"]],
];
/** Narrowing what goes out under the owner's name needs no confirm: practice mode on, the bot mark on. */
const isSafe = (p: string, v: unknown) => (p === "trigger.postMode" && v === "shadow") || (p === "trigger.markPosts" && v === true);
for (const [label, paths] of packRiskyPaths()) {
  const group = RISKY.find(([l]) => l === label);
  if (group) group[1].push(...paths);
  else RISKY.push([label, [...paths]]);
}

const sha = (s: string | Buffer) => createHash("sha256").update(s).digest("hex");
const get = (o: unknown, p: (string | number)[]): unknown => p.reduce<unknown>((a, k) => (a && typeof a === "object" ? (a as Record<string, unknown>)[k as string] : undefined), o);
const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);

function setPath(o: Record<string, unknown>, p: (string | number)[], c: Change): void {
  if (!p.length || p.some((k) => typeof k !== "string" && typeof k !== "number") || p.some((k) => ["__proto__", "constructor", "prototype"].includes(String(k))))
    throw new Error(`잘못된 경로: ${p.join(".")}`);
  let cur: Record<string, unknown> = o;
  for (const k of p.slice(0, -1)) {
    const next = cur[k as string];
    if (next === undefined && !c.delete) cur[k as string] = {};
    else if (!next || typeof next !== "object") throw new Error(`경로가 객체가 아님: ${p.join(".")}`);
    cur = cur[k as string] as Record<string, unknown>;
  }
  const last = p[p.length - 1] as string;
  if (c.delete) delete cur[last];
  else cur[last] = c.value; // an existing key keeps its position, so the file keeps its order and layout
}

/** Atomic write next to the target; keeps the file's mode. */
function writeAtomic(file: string, text: string, mode?: number): void {
  const tmp = `${file}.app-save.${process.pid}.tmp`;
  fs.writeFileSync(tmp, text, { mode: mode ?? 0o644 });
  if (mode !== undefined) fs.chmodSync(tmp, mode);
  fs.renameSync(tmp, file);
}

function backup(name: string, bytes: Buffer): void {
  fs.mkdirSync(EDITS, { recursive: true, mode: 0o700 });
  const ts = new Date().toISOString().replace(/[-:]/g, "").replace(/\..+/, "");
  fs.writeFileSync(path.join(EDITS, `${name}-${ts}-${process.pid}.bak`), bytes, { mode: 0o600 });
  const mine = fs.readdirSync(EDITS).filter((f) => f.startsWith(`${name}-`) && f.endsWith(".bak")).sort();
  for (const f of mine.slice(0, Math.max(0, mine.length - 30))) fs.rmSync(path.join(EDITS, f), { force: true });
}

/** One saver at a time (the app may be clicked twice). */
function withLock<T>(fn: () => T): T {
  fs.mkdirSync(EDITS, { recursive: true, mode: 0o700 });
  const lock = path.join(EDITS, ".lock");
  try {
    if (fs.existsSync(lock) && Date.now() - fs.statSync(lock).mtimeMs > 60_000) fs.rmSync(lock, { force: true }); // stale
    fs.closeSync(fs.openSync(lock, "wx", 0o600));
  } catch {
    throw Object.assign(new Error("다른 저장이 진행 중"), { busy: true });
  }
  try {
    return fn();
  } finally {
    fs.rmSync(lock, { force: true });
  }
}

function saveConfig(op: Extract<Op, { kind: "config" }>): Out {
  const raw = fs.readFileSync(CONFIG_FILE);
  if (sha(raw) !== op.baseSha) return { ok: false, conflict: true, currentSha: sha(raw), error: "다른 곳에서 바뀜 · 다시 불러오기" };
  const before = JSON.parse(raw.toString("utf8"));
  let text: string;
  let after: Record<string, unknown>;
  if (op.mode === "patch") {
    after = JSON.parse(raw.toString("utf8"));
    for (const c of op.changes) setPath(after, c.path, c);
    text = `${JSON.stringify(after, null, 2)}\n`;
  } else {
    try {
      after = JSON.parse(op.text);
    } catch (e) {
      return { ok: false, error: `JSON 형식 오류: ${(e as Error).message.slice(0, 120)}` };
    }
    text = op.text.endsWith("\n") ? op.text : `${op.text}\n`;
  }
  for (const p of READ_ONLY) if (!same(get(before, p), get(after, p))) return { ok: false, error: `바꿀 수 없는 값: ${p.join(".")}` };
  const secret = egressProblem(text, knownSecrets(), []);
  if (secret) return { ok: false, error: `설정에 비밀값으로 보이는 문자열 (${secret}) · 비밀은 .env에` };
  const changed = diffPaths(before, after);
  if (!changed.length) return { ok: true, sha: sha(raw), changed: [] };
  const under = (c: string, p: string) => c === p || c.startsWith(`${p}.`);
  const seen = op.confirmedPaths ?? [];
  const asked: [string, string][] = [];
  const ask = (p: string, g: string) => { if (!asked.some(([q]) => q === p)) asked.push([p, g]); };
  for (const c of changed) for (const [g, ps] of RISKY) for (const p of ps) {
    if (under(c, p)) { if (!isSafe(c, get(after, c.split(".")))) ask(c, g); }
    else if (under(p, c) && !same(get(before, p.split(".")), get(after, p.split("."))) && !isSafe(p, get(after, p.split(".")))) ask(p, g);
  }
  const unconfirmed = asked.filter(([p]) => !seen.some((k) => under(p, k)));
  if (unconfirmed.length) return { ok: false, needsConfirm: unconfirmed.map(([p]) => p), confirmGroups: Object.fromEntries(unconfirmed), error: "확인이 필요한 항목" };
  // Validate with the bot's own loader on a temp copy (zod defaults, enums, regexes, allowlist filtering).
  const tmp = `${CONFIG_FILE}.app-save.${process.pid}.check.json`;
  fs.writeFileSync(tmp, text, { mode: 0o600 });
  let cfg;
  try {
    cfg = loadConfig(tmp);
  } catch (e) {
    const issues = (e as { issues?: { path: (string | number)[]; message: string }[] }).issues;
    return { ok: false, error: issues ? issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ").slice(0, 400) : (e as Error).message.slice(0, 200) };
  } finally {
    fs.rmSync(tmp, { force: true });
  }
  const warnings: string[] = [];
  const allow = new Set(get(after, ["trigger", "channels"]) as string[]);
  for (const k of [["trigger", "questionChannels"], ["knowledge", "channels"]]) {
    const dropped = ((get(after, k) as string[]) ?? []).filter((c) => !allow.has(c));
    if (dropped.length) warnings.push(`${k.join(".")}: 허용 채널 밖이라 무시됨 ${dropped.length}개`);
  }
  void cfg;
  if (sha(fs.readFileSync(CONFIG_FILE)) !== op.baseSha) return { ok: false, conflict: true, currentSha: sha(fs.readFileSync(CONFIG_FILE)), error: "저장 직전에 바뀜" };
  backup("config", raw);
  writeAtomic(CONFIG_FILE, text, fs.statSync(CONFIG_FILE).mode & 0o777);
  return { ok: true, sha: sha(text), changed, warnings };
}

/** Leaf paths that differ (arrays compared whole). */
function diffPaths(a: unknown, b: unknown, p: string[] = []): string[] {
  if (a && b && typeof a === "object" && typeof b === "object" && !Array.isArray(a) && !Array.isArray(b)) {
    const keys = new Set([...Object.keys(a as object), ...Object.keys(b as object)]);
    return [...keys].flatMap((k) => diffPaths((a as Record<string, unknown>)[k], (b as Record<string, unknown>)[k], [...p, k]));
  }
  return same(a, b) ? [] : [p.join(".")];
}

/** Editable docs. Everything else (reviews.md, owner-voice.md, owner-learned.md, owner-notes/, owner-profile/) is generated. */
function docTarget(key: string): { file: string; warn?: string } | null {
  if (key === "agents") return { file: path.join(WORKSPACE, "AGENTS.md") };
  if (key === "chat-decisions") return { file: path.join(KNOWLEDGE_DIR, "owner-chat-decisions.md"), warn: "봇이 30분마다 덧붙이는 파일" };
  if (key === "decisions") return { file: path.join(KNOWLEDGE_DIR, "decisions.md"), warn: "채널 정리 중에 저장하면 덮어써질 수 있음" };
  if (key.startsWith("profile:")) {
    // The sources of knowledge/owner-profile/ (synced verbatim, unfiltered, every 15 min): same gate as workspace/.
    const files = (loadConfig(CONFIG_FILE).knowledge.ownerProfileFiles ?? []).map(expandHome);
    const f = files.find((x) => path.basename(x) === key.slice("profile:".length));
    return f ? { file: f } : null;
  }
  return null;
}

function saveDoc(op: Extract<Op, { kind: "doc" }>): Out {
  const t = docTarget(op.file);
  if (!t) return { ok: false, error: `편집할 수 없는 파일: ${op.file}` };
  const exists = fs.existsSync(t.file);
  const raw = exists ? fs.readFileSync(t.file) : Buffer.from("");
  if (sha(raw) !== op.baseSha) return { ok: false, conflict: true, currentSha: sha(raw), error: "다른 곳에서 바뀜 · 다시 불러오기" };
  // Every editable doc ends up readable by the answering model: the bot's own last gate, reason class only.
  const problem = egressProblem(op.text, knownSecrets(), privateTerms());
  if (problem) return { ok: false, error: `저장 안 함 · ${problem === "private-term" ? "비공개 단어 포함" : `비밀값으로 보이는 문자열 (${problem})`}` };
  if (raw.toString("utf8") === op.text) return { ok: true, sha: sha(raw), changed: [] };
  if (sha(exists ? fs.readFileSync(t.file) : Buffer.from("")) !== op.baseSha) return { ok: false, conflict: true, error: "저장 직전에 바뀜" };
  if (exists) backup(op.file.replace(/[^A-Za-z0-9._-]/g, "_"), raw);
  else fs.mkdirSync(path.dirname(t.file), { recursive: true }); // a doc a new install has not made yet
  writeAtomic(t.file, op.text, exists ? fs.statSync(t.file).mode & 0o777 : 0o644);
  return { ok: true, sha: sha(op.text), changed: [op.file], warnings: t.warn ? [t.warn] : [] };
}

// ---------------------------------------------------------------- first run

/** The only .env keys the app writes, each with the one shape it accepts. Values are never echoed, not even a length. */
const ENV_KEYS: Record<string, RegExp> = {
  APPROVER_USER_ID: /^[UW][A-Z0-9]{6,20}$/,
  APPROVER_NAME: /^[^\r\n"'\\#=$`]{1,60}$/,
  CLAUDE_CODE_OAUTH_TOKEN: /^[A-Za-z0-9._~+/=-]{20,512}$/,
  ANTHROPIC_API_KEY: /^[A-Za-z0-9._~+/=-]{20,512}$/,
};
const SECRET_KEYS = new Set(["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY"]);
const envValue = (v: string) => (/^[A-Za-z0-9._~+/=:-]+$/.test(v) ? v : `"${v}"`);

/** Set keys in DATA_ROOT/.env (0600, tmp + rename), every other line kept. Callers validated the values. */
function upsertEnv(values: Record<string, string>): void {
  const file = path.join(DATA_ROOT, ".env");
  const lines = fs.existsSync(file) ? fs.readFileSync(file, "utf8").split("\n") : [];
  const left = new Map(Object.entries(values));
  // The first line of a key gets the new value; any later duplicate goes (dotenv would let the last one win).
  const out = lines.flatMap((l) => {
    const k = /^\s*(?:export\s+)?([A-Z0-9_]+)\s*=/.exec(l)?.[1];
    if (!k || !(k in values)) return [l];
    if (!left.has(k)) return [];
    const v = left.get(k)!;
    left.delete(k);
    return [`${k}=${envValue(v)}`];
  });
  while (out.length && out[out.length - 1] === "") out.pop();
  for (const [k, v] of left) out.push(`${k}=${envValue(v)}`);
  writeAtomic(file, `${out.join("\n")}\n`, 0o600);
  fs.chmodSync(file, 0o600);
}

/** A new install's data root from templates/: folders 0700, .env 0600, and the config LAST (its presence = set up). */
function initInstall(op: InitOp): Out {
  if (CONFIG_NAMES.some((n) => fs.existsSync(path.join(DATA_ROOT, "config", n)))) return { ok: false, error: "이미 설정이 있어요 · 설정 페이지에서 바꿔 주세요" };
  const configFile = path.join(DATA_ROOT, "config", CONFIG_NAMES[0]);
  const name = String(op.principal?.name ?? "").trim();
  if (!ENV_KEYS.APPROVER_NAME.test(name)) return { ok: false, error: "이름을 확인해 주세요 (1–60자, 따옴표·# 없이)" };
  const id = String(op.slackUserId ?? "").trim();
  if (!ENV_KEYS.APPROVER_USER_ID.test(id)) return { ok: false, error: "Slack 멤버 ID 형식이 아니에요 (U로 시작)" };
  const role = String(op.principal?.role ?? "").trim();
  if (role.length > 120 || /[\r\n]/.test(role)) return { ok: false, error: "역할은 한 줄, 120자 안으로 적어 주세요" };
  const pronoun = op.principal?.pronoun === "he" || op.principal?.pronoun === "she" ? op.principal.pronoun : "they";
  const channels = (op.channels ?? []).map((c) => ({ id: String(c?.id ?? "").trim(), name: String(c?.name ?? "").trim().replace(/^#/, "").slice(0, 80) }));
  const badChannel = channels.find((c) => !/^[CG][A-Z0-9]{6,20}$/.test(c.id));
  if (badChannel) return { ok: false, error: `채널 ID 형식이 아니에요: ${badChannel.id.slice(0, 24)}` };
  const repos: { name: string; slug: string; branch: string }[] = [];
  for (const raw of op.repos ?? []) {
    const m = /^https:\/\/github\.com\/([A-Za-z0-9._-]+)\/([A-Za-z0-9._-]+?)(?:\.git)?\/?$/.exec(String(raw).trim());
    if (!m) return { ok: false, error: `GitHub 레포 주소가 아니에요: ${String(raw).slice(0, 80)}` };
    const slug = `${m[1]}/${m[2]}`;
    if (repos.some((r) => r.slug === slug)) continue;
    repos.push({ name: repos.some((r) => r.name === m[2]) ? `${m[1]}-${m[2]}` : m[2], slug, branch: "main" });
  }
  const workspaceUrl = String(op.workspaceUrl ?? "").trim().replace(/\/+$/, "");
  if (workspaceUrl && !/^https:\/\/[a-z0-9-]+(?:\.enterprise)?\.slack\.com$/.test(workspaceUrl)) return { ok: false, error: "Slack 주소 형식이 아니에요" };

  const cfg = JSON.parse(fs.readFileSync(path.join(ROOT, "templates", "config.json"), "utf8"));
  cfg.principal = { ...cfg.principal, name, role, roleShort: role, pronoun };
  cfg.slack.workspaceUrl = workspaceUrl;
  cfg.repos = repos;
  cfg.trigger.channels = channels.map((c) => c.id);
  cfg.trigger.channelNames = Object.fromEntries(channels.filter((c) => c.name).map((c) => [c.id, c.name]));
  cfg.trigger.postMode = op.postMode === "live" ? "live" : "shadow";
  cfg.knowledge.channels = channels.map((c) => c.id);
  cfg.knowledge.ownerProfileFiles = [path.join(PROFILE_DIR, "owner-preferences.md")];
  const text = `${JSON.stringify(cfg, null, 2)}\n`;
  // The bot's own schema decides, on a scratch copy, before anything is written.
  const scratch = path.join(os.tmpdir(), `acs-init-${process.pid}-${Date.now()}.json`);
  fs.writeFileSync(scratch, text, { mode: 0o600 });
  try {
    loadConfig(scratch);
  } catch (e) {
    return { ok: false, error: `설정 검사 실패: ${(e as Error).message.slice(0, 160)}` };
  } finally {
    fs.rmSync(scratch, { force: true });
  }

  const created: string[] = [];
  for (const rel of ["config", "state", "workspace/knowledge", "profile", "review", ".claude-home"]) {
    const p = path.join(DATA_ROOT, rel);
    if (fs.existsSync(p)) continue;
    fs.mkdirSync(p, { recursive: true, mode: 0o700 });
    created.push(`${rel}/`);
  }
  const put = (rel: string, tpl: string, mode: number) => {
    const p = path.join(DATA_ROOT, rel);
    if (fs.existsSync(p)) return;
    writeAtomic(p, fs.readFileSync(path.join(ROOT, "templates", tpl), "utf8"), mode);
    created.push(rel);
  };
  put("workspace/AGENTS.md", "AGENTS.md", 0o644);
  put("profile/owner-preferences.md", "owner-preferences.md", 0o600);
  upsertEnv({ APPROVER_USER_ID: id, APPROVER_NAME: name });
  created.push(".env");
  // Whole file or nothing: written beside it, then linked into place (fails if a config appeared meanwhile).
  const tmp = `${configFile}.init-${process.pid}`;
  fs.writeFileSync(tmp, text, { mode: 0o600 });
  try {
    fs.linkSync(tmp, configFile);
  } finally {
    fs.rmSync(tmp, { force: true });
  }
  created.push(`config/${CONFIG_NAMES[0]}`);
  return { ok: true, changed: created };
}

/** The Claude token for sandboxed answer runs → DATA_ROOT/.env. */
function saveSecret(op: SecretOp): Out {
  const key = String(op.key ?? "");
  if (!SECRET_KEYS.has(key)) return { ok: false, error: "저장할 수 없는 항목이에요" };
  const value = String(op.value ?? "").trim();
  if (!ENV_KEYS[key].test(value)) return { ok: false, error: "토큰 형식이 아니에요 · claude setup-token이 준 값을 그대로 붙여 넣어 주세요" };
  fs.mkdirSync(DATA_ROOT, { recursive: true, mode: 0o700 });
  upsertEnv({ [key]: value });
  return { ok: true, changed: [key] };
}

async function main(): Promise<void> {
  let input = "";
  for await (const chunk of process.stdin) input += chunk;
  let out: Out;
  let op: Op;
  try {
    op = JSON.parse(input) as Op;
  } catch {
    // Never echo a parse error: it quotes the input, and the input may be a token.
    process.stdout.write(`${JSON.stringify({ ok: false, error: "요청을 읽지 못했어요" })}\n`);
    return;
  }
  try {
    out = withLock(() =>
      op.kind === "config" ? saveConfig(op)
      : op.kind === "doc" ? saveDoc(op)
      : op.kind === "init" ? initInstall(op)
      : op.kind === "secret" ? saveSecret(op)
      : { ok: false, error: "알 수 없는 요청" },
    );
  } catch (e) {
    out = { ok: false, error: (e as { busy?: boolean }).busy ? "다른 저장이 진행 중" : `실패: ${(e as Error).message.slice(0, 200)}` };
  }
  process.stdout.write(`${JSON.stringify(out)}\n`);
}
await main();
