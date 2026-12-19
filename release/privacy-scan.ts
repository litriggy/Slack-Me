/**
 * Release gate: nothing of the owner's may ship in the shared app.
 *
 * Scans every file of a staged release folder (the app — text and binaries — and the guide next to it) for the owner's
 * identifiers, which it reads from THIS install's config and .env in-process (it holds no list itself and is never
 * staged). Checks file contents, file names and symlink targets. Prints only the rule and the file, never the matched
 * value. Exit 1 on any finding; exit 2 if it could not load the identifiers it needs (a gate that knows nothing must
 * not pass).
 *
 *   node --import tsx release/privacy-scan.ts dist/SlackMe              (a release: the app + guide)
 *   node --import tsx release/privacy-scan.ts --public ~/Slack-Me        (the public source tree)
 *
 * --public is stricter: every file counts as our own (shapes apply everywhere), and organisation identifiers are denied
 * too — the local-only organisation denylist (required: $SLACKME_ORG_DENYLIST, else private/org-denylist.txt in the
 * install's data folder) plus
 * what this install knows: channel names, repos, people's names (knowledge buffer and decision log), the principal's
 * role and decision patterns, contract addresses in the install's wording file, skills and knowledge guides
 * (config/wording.json, workspace/.claude/skills/, workspace/knowledge/*.md). The repository being published is one of
 * the install's repos too: SLACKME_PUBLIC_REPO (its URL; release/pre-push.sh passes it) keeps its own name out of
 * the terms. Point SLACKME_DATA_ROOT at the install
 * whose data should be known. Findings carry line numbers so they can be fixed; values are never printed.
 */
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { privateTerms } from "../src/answer.ts";
import { CONFIG_FILE, DATA_ROOT, expandHome, KNOWLEDGE_DIR, loadConfig, STATE_DIR, WORKSPACE } from "../src/config.ts";
import { knownSecrets } from "../src/review.ts";

const args = process.argv.slice(2);
const PUBLIC = args.includes("--public");
const target = args.find((a) => !a.startsWith("--"));
const root = path.resolve(target ?? "");
if (!target || !fs.existsSync(root)) {
  console.error("usage: privacy-scan [--public] <release folder | source tree>");
  process.exit(2);
}

// This install's own data, if there is one. Without it (someone building from a fresh clone) only the shape checks run —
// except --public, the owner's publishing gate, which must know what to look for.
const hasInstall = fs.existsSync(CONFIG_FILE);
if (!hasInstall && PUBLIC) {
  console.error("privacy-scan: --public needs this install's config — refusing to pass");
  process.exit(2);
}
if (hasInstall) loadConfig(); // a broken config fails loudly here
// Read as plain JSON: blocks the TypeScript schema does not own (mcpServers, a pack's blocks, older keys) are kept there
// as they are, untyped.
// eslint-disable-next-line @typescript-eslint/no-explicit-any
const raw: any = hasInstall ? JSON.parse(fs.readFileSync(CONFIG_FILE, "utf8")) : {};
/** The config's MCP servers (mcpServers), as written. */
const mcpServers = Object.values((raw.mcpServers ?? {}) as Record<string, { args?: unknown; env?: unknown; secretEnv?: unknown }>).filter(
  (s) => s && typeof s === "object",
);
const slackIds = new Set<string>();
const collect = (v: unknown): void => {
  if (typeof v === "string") for (const m of v.matchAll(/\b[UCDGWT]0[A-Z0-9]{7,11}\b/g)) slackIds.add(m[0]);
  else if (v && typeof v === "object") for (const [k, x] of Object.entries(v)) (collect(k), collect(x));
};
collect(raw);
if (process.env.APPROVER_USER_ID) slackIds.add(process.env.APPROVER_USER_ID);
let fullName = "";
try {
  fullName = execFileSync("id", ["-F"], { encoding: "utf8" }).trim();
} catch {
  /* no full name */
}
const user = os.userInfo().username;
const host = (u?: string) => {
  try {
    return u ? new URL(u).host : "";
  } catch {
    return "";
  }
};
const strings = (v: unknown): string[] => (Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : []);
/** Where the MCP servers reach: the URL hosts in their args and env, and the value after a --host argument. */
const mcpPlaces: string[] = mcpServers.flatMap((s) => {
  const args = strings(s.args);
  const env = s.env && typeof s.env === "object" ? Object.values(s.env as Record<string, unknown>).map(String) : [];
  const after = args.flatMap((a, i) => (a === "--host" && i + 1 < args.length ? [args[i + 1]] : []));
  return [...after, ...[...args, ...env].flatMap((v) => [...v.matchAll(/https?:\/\/[^\s,"']+/g)].map((m) => host(m[0])))];
});
/**
 * The values behind the MCP servers' secretEnv names (.env, loaded by config.ts): a key file's content when the value
 * is a file path (as a pack's secretFileEnvs were read), else the value itself when it is long enough to be one (as
 * knownSecrets() takes env values).
 */
const mcpSecrets = (): string[] =>
  [...new Set(mcpServers.flatMap((s) => strings(s.secretEnv)))].flatMap((name) => {
    const v = process.env[name]?.trim();
    if (!v) return [];
    if (!/^(\/|~\/)/.test(v)) return v.length >= 16 ? [v] : [];
    try {
      return [fs.readFileSync(expandHome(v), "utf8").trim()];
    } catch {
      return []; // no key file on this Mac (yet)
    }
  });

/**
 * Anvil / Hardhat default dev accounts 0–9 are public (every local Ethereum dev chain prints them; viem ships them), so
 * they are not secrets. Kept as short sha256 prefixes, so no key-shaped text sits in this file.
 */
const PUBLIC_DEV_KEY_HASHES = new Set(["bc1a50966c9e6486", "8335c55334821eef", "b26ab6529d20ebeb", "64034b44c579b335", "4d3e46eec8244d1d", "0aedba9d586f34f9", "28e543d3753fc9d1", "f070994a85994785", "38e69fdd19aefeb4", "967f21586cdf1248"]);
const isPublicDevKey = (v: string) => PUBLIC_DEV_KEY_HASHES.has(createHash("sha256").update(v.replace(/^0x/, "").toLowerCase()).digest("hex").slice(0, 16));
const secrets = hasInstall ? [...knownSecrets(), ...mcpSecrets()] : [];
const publicKeys = secrets.filter(isPublicDevKey);
const terms = hasInstall ? privateTerms() : [];

const ascii = (s: string) => /^[\x20-\x7e]*$/.test(s);
/** ASCII terms need 4+ characters (shorter ones match everywhere); others (e.g. a Korean name) 2+. */
const usable = (t: string) => (ascii(t) ? t.length >= 4 : t.length >= 2);
let skippedShort = 0;
type Rule = { id: string; terms: string[]; caseless: boolean };
const rules: Rule[] = [
  { id: "owner-name", terms: hasInstall ? [raw.principal?.name ?? "", process.env.APPROVER_NAME ?? "", user, fullName] : [user, fullName], caseless: true },
  { id: "owner-home", terms: [os.homedir()], caseless: false },
  { id: "slack-id", terms: [...slackIds], caseless: false },
  { id: "slack-workspace", terms: [host(raw.slack?.workspaceUrl)], caseless: true },
  {
    id: "private-place",
    terms: [
      raw.ops?.host ?? "",
      host(raw.chain?.rpcUrl),
      host(raw.chain?.explorerUrl),
      ...mcpPlaces,
      raw.review?.site?.slug ?? "",
      raw.review?.site?.url ?? "",
      raw.review?.doc?.id ?? "",
      raw.review?.doc?.bodyId ?? "",
      raw.review?.doc?.url ?? "",
    ],
    caseless: true,
  },
  { id: "private-term", terms, caseless: true },
  { id: "secret-value", terms: secrets.filter((v) => !publicKeys.includes(v)), caseless: false },
].map((r) => {
  const all = [...new Set(r.terms.map((t) => t.trim()).filter(Boolean))];
  skippedShort += all.filter((t) => !usable(t)).length;
  // Non-ASCII terms in both Unicode forms (macOS file names and some tools write NFD).
  return { ...r, terms: [...new Set(all.filter(usable).flatMap((t) => (ascii(t) ? [t] : [t.normalize("NFC"), t.normalize("NFD")])))] };
});

// ---- public mode: organisation identifiers (never printed) ----
type Re = { id: string; re: RegExp };
const orgRes: Re[] = [];
if (PUBLIC) {
  // The organisation's own denylist is never part of this repository: SLACKME_ORG_DENYLIST names it, else it is
  // private/org-denylist.txt in the install's data folder (SLACKME_DATA_ROOT), with the rest of its private data.
  const denyFile = process.env.SLACKME_ORG_DENYLIST ? path.resolve(process.env.SLACKME_ORG_DENYLIST) : path.join(DATA_ROOT, "private", "org-denylist.txt");
  if (!fs.existsSync(denyFile)) {
    console.error("privacy-scan: no organisation denylist (SLACKME_ORG_DENYLIST, or private/org-denylist.txt in the data folder) — refusing to pass a public tree");
    process.exit(2);
  }
  const plain: string[] = [];
  for (const line of fs.readFileSync(denyFile, "utf8").split("\n").map((l) => l.trim())) {
    if (!line || line.startsWith("#")) continue;
    if (line.startsWith("re:")) orgRes.push({ id: "org-term", re: new RegExp(line.slice(3)) });
    else if (line.startsWith("rei:")) orgRes.push({ id: "org-term", re: new RegExp(line.slice(4), "i") });
    else plain.push(line);
  }
  const fromInstall: string[] = [];
  const readJson = (f: string) => {
    try {
      return JSON.parse(fs.readFileSync(f, "utf8"));
    } catch {
      return null;
    }
  };
  for (const n of Object.values((raw.trigger?.channelNames ?? {}) as Record<string, string>)) fromInstall.push(String(n));
  // The repository being published (SLACKME_PUBLIC_REPO: its origin URL) is not private, whatever lists it.
  const publicRepo = /github\.com[/:]([^/\s]+\/[^/\s]+?)(?:\.git)?\/?$/i.exec(process.env.SLACKME_PUBLIC_REPO ?? "")?.[1]?.toLowerCase();
  const isPublicRepo = (slug: string) => publicRepo !== undefined && slug.toLowerCase() === publicRepo;
  for (const r of (raw.repos ?? []) as { slug: string; name: string }[]) if (!isPublicRepo(r.slug)) fromInstall.push(r.slug, r.name, r.slug.split("/")[0]);
  for (const r of (raw.review?.repos ?? []) as string[]) if (!isPublicRepo(r.replace(/\/\*$/, ""))) fromInstall.push(r.replace(/\/\*$/, ""));
  for (const a of (raw.knowledge?.teamAuthors ?? []) as string[]) fromInstall.push(a);
  // The role identifies the owner; the decision patterns are generic phrases ("hunt adversarial paths") that legitimately
  // appear in prompts, so they are not matched one by one.
  fromInstall.push(raw.principal?.role ?? "", raw.principal?.roleShort ?? "");
  const reviews = readJson(path.join(STATE_DIR, "reviews.json"));
  for (const j of reviews?.jobs ?? []) {
    if (j.repo && !isPublicRepo(String(j.repo))) fromInstall.push(String(j.repo), String(j.repo).split("/")[0]);
  }
  const poll = readJson(path.join(STATE_DIR, "poll.json"));
  for (const list of Object.values((poll?.digestBuffer ?? {}) as Record<string, { author?: string }[]>)) for (const e of list) if (e.author) fromInstall.push(e.author);
  try {
    const dec = fs.readFileSync(path.join(KNOWLEDGE_DIR, "decisions.md"), "utf8");
    for (const m of dec.matchAll(/ — ([^·\n]{2,40}?) · #([\w-]{3,60})/g)) fromInstall.push(m[1], m[2]);
  } catch {
    /* no decision log */
  }
  // Contract addresses this install's wording, skills and knowledge guides name (placeholders such as 0x1111…1111 are
  // not identifiers).
  const walkFiles = (d: string): string[] =>
    !fs.existsSync(d) ? [] : fs.statSync(d).isFile() ? [d] : fs.readdirSync(d, { withFileTypes: true }).flatMap((e) => (e.isDirectory() || e.isFile() ? walkFiles(path.join(d, e.name)) : []));
  const knowledgeGuides = fs.existsSync(path.join(WORKSPACE, "knowledge"))
    ? fs.readdirSync(path.join(WORKSPACE, "knowledge"), { withFileTypes: true }).filter((e) => e.isFile() && e.name.endsWith(".md")).map((e) => path.join(WORKSPACE, "knowledge", e.name))
    : [];
  for (const f of [...walkFiles(path.join(path.dirname(CONFIG_FILE), "wording.json")), ...walkFiles(path.join(WORKSPACE, ".claude", "skills")), ...knowledgeGuides])
    for (const m of fs.readFileSync(f, "utf8").matchAll(/0x[0-9a-fA-F]{40}\b/g)) if (!/^0x(.)\1{39}$/i.test(m[0])) fromInstall.push(m[0]);
  // Short ASCII names as whole words (case-sensitive), everything else as substrings like the owner rules.
  const terms: string[] = [];
  for (const t of [...plain, ...fromInstall].map((x) => String(x ?? "").trim()).filter(Boolean)) {
    if (ascii(t) && t.length < 4) {
      if (t.length >= 2) orgRes.push({ id: "org-term", re: new RegExp(`\\b${t.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\b`) });
    } else terms.push(t);
  }
  rules.push({ id: "org-term", terms: [...new Set(terms.filter(usable).flatMap((t) => (ascii(t) ? [t] : [t.normalize("NFC"), t.normalize("NFD")])))], caseless: true });
  if (rules.at(-1)!.terms.length < 10) {
    console.error("privacy-scan: too few organisation terms loaded — refusing to pass a public tree");
    process.exit(2);
  }
}

// The gate must actually know what to look for: an empty .env (or a broken one) must not pass.
const count = (id: string) => rules.find((r) => r.id === id)!.terms.length;
const missing: string[] = [];
if (hasInstall) {
if (!process.env.APPROVER_USER_ID) missing.push("APPROVER_USER_ID");
if (!process.env.APPROVER_NAME && !raw.principal?.name) missing.push("owner name");
if (!count("slack-id")) missing.push("Slack ids");
if (process.env.PRIVATE_TERMS === undefined) missing.push("PRIVATE_TERMS");
else if (terms.length && !count("private-term")) missing.push("private terms (all too short to scan)");
if (!secrets.length) missing.push("secret values");
} else console.log("privacy-scan: no install data in this checkout — only the shape checks run");
if (missing.length) {
  console.error(`privacy-scan: could not load ${missing.join(", ")} from this install — refusing to pass`);
  process.exit(2);
}

// Shapes, only in our own files (node_modules has docs and fixtures full of look-alikes).
const PATTERNS: [string, RegExp][] = [
  ["email", /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/],
];
/** Id shapes; test fixtures use obviously fake ids (…FAKE…), which no real Slack id contains. */
const ID_SHAPES: [string, RegExp][] = [
  ["slack-id-shape", /\b[UW]0[A-Z0-9]{8,10}\b/g],
  ["slack-team-shape", /\bT0[A-Z0-9]{7,11}\b/g],
  ["token-shape", /xox[abprse]-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]{0,80}/g],
];
/** Placeholder domains, public no-reply addresses, git's SSH user (git@host:owner/repo) and fixtures (…fake…@). */
const PUBLIC_EMAIL = /@(example\.(com|org|net)|users\.noreply\.github\.com)$|^noreply@anthropic\.com$|^git@|^[^@]*fake[^@]*@/i;
/** Test fixtures' workspaces (example…, …fake…), placeholders like the …FAKE… ids. */
const FIXTURE_LABEL = /^example|fake/;
/** Slack's own hosts; any other <name>.slack.com in our files is somebody's workspace. */
const SLACK_HOSTS = new Set(["app", "api", "files", "hooks", "www", "status", "edgeapi", "slack-files", "slack-imgs", "a", "ca", "wss-primary", "wss-backup", "example", "x", "xxx", "team", "workspace"]);

const findings = new Map<string, Set<string>>();
const hit = (rule: string, rel: string) => {
  if (!findings.has(rule)) findings.set(rule, new Set());
  findings.get(rule)!.add(rel);
};
function scanBytes(buf: Buffer, rel: string, own: boolean, thirdParty: boolean): void {
  if (PUBLIC && orgRes.length && !buf.includes(0)) {
    const lines = buf.toString("utf8").split("\n");
    lines.forEach((l, i) => {
      for (const { id, re } of orgRes) if (re.test(l)) hit(id, `${rel}:${i + 1}`);
    });
  }
  const lower = Buffer.from(buf.toString("latin1").toLowerCase(), "latin1");
  const text = !buf.includes(0) ? buf.toString("utf8") : null;
  for (const r of rules)
    for (const t of r.terms) {
      const found = r.caseless && ascii(t) ? lower.indexOf(Buffer.from(t.toLowerCase())) >= 0 : buf.indexOf(Buffer.from(t, "utf8")) >= 0;
      if (!found) continue;
      // Public mode: point at the line (text files) so it can be fixed.
      const at = PUBLIC && text ? text.split("\n").findIndex((l) => (r.caseless && ascii(t) ? l.toLowerCase().includes(t.toLowerCase()) : l.includes(t))) : -1;
      hit(r.id, at >= 0 ? `${rel}:${at + 1}` : rel);
    }
  if (own) {
    const text = buf.toString("latin1");
    for (const [id, re] of PATTERNS) {
      if (thirdParty && id === "email") continue;
      // Placeholder and public no-reply addresses are not anyone's e-mail.
      if (id === "email" ? [...text.matchAll(new RegExp(re.source, "g"))].some((m) => !PUBLIC_EMAIL.test(m[0])) : re.test(text)) hit(id, rel);
    }
    // Enterprise Grid hosts put the org's label in front of "enterprise": there that label names the workspace.
    for (const m of text.matchAll(/\b(?:([a-z0-9-]+)\.)?([a-z0-9-]+)\.slack\.com\b/gi)) {
      const label = (m[2].toLowerCase() === "enterprise" && m[1] ? m[1] : m[2]).toLowerCase();
      if (!SLACK_HOSTS.has(label) && !FIXTURE_LABEL.test(label)) hit("slack-workspace-shape", rel);
    }
    for (const [id, re] of ID_SHAPES) for (const m of text.matchAll(re)) if (!m[0].includes("FAKE")) hit(id, rel);
  }
}

let files = 0;
const walk = (d: string) => {
  for (const e of fs.readdirSync(d, { withFileTypes: true })) {
    const p = path.join(d, e.name);
    const rel = path.relative(root, p);
    scanBytes(Buffer.from(e.name, "utf8"), `${rel} (file name)`, true, false);
    if (e.isSymbolicLink()) {
      const target = fs.readlinkSync(p);
      if (target.startsWith("/")) hit("absolute-symlink", rel);
      scanBytes(Buffer.from(target, "utf8"), `${rel} (link target)`, true, false);
    } else if (e.isDirectory()) walk(p);
    else {
      files++;
      // No file is skipped: the app carries no Node build any more (that one was checked by its signature instead).
      const own = PUBLIC || !rel.includes(`node_modules${path.sep}`);
      const thirdParty = rel.split(path.sep).includes("vendor");
      if (own && rel.endsWith(".map")) hit("source-map", rel);
      scanBytes(fs.readFileSync(p), rel, own, thirdParty);
    }
  }
};
walk(root);

const counts = `${rules.map((r) => `${r.id} ${r.terms.length}`).join(" · ")}${publicKeys.length ? ` (public dev keys skipped: ${publicKeys.length})` : ""}${skippedShort ? ` (too short to scan: ${skippedShort})` : ""}`;
console.log(`privacy-scan: ${files} files · terms: ${counts}`);
if (!findings.size) {
  console.log("privacy-scan: clean");
  process.exit(0);
}
for (const [rule, rels] of findings) for (const rel of [...rels].sort()) console.log(`  ${rule}\t${rel}`);
console.log(`privacy-scan: ${[...findings.values()].reduce((n, s) => n + s.size, 0)} finding(s) — not releasable`);
process.exit(1);
