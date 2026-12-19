/**
 * Parity vectors for the Swift port (swift/): JSONL lines {"fn","input","output"} computed by the TS code itself, so
 * the Swift code can be checked byte for byte against what TS does today.
 *
 *   npx tsx scripts/export-parity.ts           regenerate the vectors and the generated Swift prompt source
 *   npx tsx scripts/export-parity.ts --check   regenerate into a scratch dir and diff against what is checked in
 *
 * Outputs:
 *   swift/Tests/Vectors/*.jsonl + MANIFEST.json                    from a pack-less staged copy of src/, the fixture
 *                                                                  principal
 *   swift/Sources/SlackMeKit/Persona/PromptTemplates.generated.swift  the TS prompt templates + their SHA-256
 *
 * Every run imports pure functions only, from a child process with a scratch copy of test/fixtures/data-root, a scratch
 * state dir, TZ=UTC, a fixed Date.now(), an empty HOME and a PATH whose claude/codex/agy are stubs that exit 99.
 * The child refuses to run unless SLACKME_DATA_ROOT and SLACKME_TEST_STATE_DIR point outside the code (so it can never
 * load an install's .env or write its state). MANIFEST.json pins the inputs: Node and package versions and the SHA-256 of
 * every source file the run could import. Vectors change only when TS behaviour does: regenerate after a TS change, from
 * a tree whose tests pass, and commit the vectors with it.
 *
 * Extending (wave-1 agents): put a module in scripts/parity/<area>.ts whose default export is
 * `async (v: ParityContext) => void`; it is loaded after the built-in sections, in file-name order. See ParityContext.
 */
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

export type Json = null | boolean | number | string | Json[] | { [k: string]: Json };

/** What a scripts/parity/<area>.ts module gets. */
export interface ParityContext {
  /** Always "public": every vector comes from the pack-less staged tree. */
  mode: "public";
  /** Adds one vector line to <file>.jsonl. */
  add(file: string, fn: string, input: Json, output: Json): void;
  /** The fixed Date.now() every run uses (2026-01-15T03:04:05.678Z). */
  now: number;
  /** Sets Date.now() (restore with ctx.setNow(ctx.now)). */
  setNow(ms: number): void;
  /** The scratch state dir (SLACKME_TEST_STATE_DIR). */
  stateDir: string;
  /** The output of a call, or {error: message} when it throws. */
  attempt(f: () => Json): Json;
  /** The scratch data root (SLACKME_DATA_ROOT) and this run's code root. */
  dataRoot: string;
  codeRoot: string;
  /**
   * The argv vector convention (mirrored by Vectors.normalizeArgv in SlackMeTesting): the value after --settings is
   * parsed, each hook command becomes "<hook:SUB>" (HOOKS.<x> → its slackme-guard sub name), re-stringified; then
   * stateDir, dataRoot, codeRoot become <state>, <data>, <code> in every argument, in that order.
   */
  normalizeArgv(args: string[]): string[];
}

const FIXED_NOW = Date.UTC(2026, 0, 15, 3, 4, 5, 678);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const CODE_ROOT = path.resolve(HERE, "..");
const sha256 = (b: string | Buffer) => createHash("sha256").update(b).digest("hex");

// ---------------------------------------------------------------- orchestrator

function copyTree(from: string, to: string, keep: (rel: string) => boolean, rel = ""): void {
  fs.mkdirSync(to, { recursive: true });
  for (const e of fs.readdirSync(from, { withFileTypes: true })) {
    const r = rel ? `${rel}/${e.name}` : e.name;
    if (!keep(r)) continue;
    if (e.isDirectory()) copyTree(path.join(from, e.name), path.join(to, e.name), keep, r);
    else if (e.isFile()) fs.copyFileSync(path.join(from, e.name), path.join(to, e.name));
  }
}

function runChild(codeRoot: string, out: string, scratch: string, bin: string): void {
  const mode = "public";
  const data = path.join(scratch, `data-${mode}`);
  fs.cpSync(path.join(CODE_ROOT, "test", "fixtures", "data-root"), data, { recursive: true });
  const state = path.join(scratch, `state-${mode}`);
  const home = path.join(scratch, `home-${mode}`);
  fs.mkdirSync(state, { mode: 0o700 });
  fs.mkdirSync(home);
  const env = {
    PATH: `${bin}:/usr/bin:/bin:/usr/sbin:/sbin`,
    HOME: home,
    TZ: "UTC",
    LANG: "en_US.UTF-8",
    SLACKME_DATA_ROOT: data,
    SLACKME_TEST_STATE_DIR: state,
  };
  const script = path.join(codeRoot, "scripts", "export-parity.ts");
  const r = spawnSync(process.execPath, ["--import", "tsx", script, "--emit", mode, "--out", out], { cwd: codeRoot, env, stdio: ["ignore", "inherit", "inherit"] });
  if (r.status !== 0) throw new Error(`export-parity --emit ${mode} failed (${r.status ?? r.signal})`);
}

/** Files in `dir` (non-recursive) with their bytes. */
function listing(dir: string): Map<string, Buffer> {
  const m = new Map<string, Buffer>();
  if (!fs.existsSync(dir)) return m;
  for (const f of fs.readdirSync(dir).sort()) if (f.endsWith(".jsonl") || f === "MANIFEST.json") m.set(f, fs.readFileSync(path.join(dir, f)));
  return m;
}

function orchestrate(check: boolean): number {
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "slackme-parity-"));
  try {
    const bin = path.join(scratch, "bin");
    fs.mkdirSync(bin);
    for (const cli of ["claude", "codex", "agy"]) fs.writeFileSync(path.join(bin, cli), "#!/bin/sh\nexit 99\n", { mode: 0o755 });

    // Pack-less stage: src/ without a pack folder (the core loads a pack it finds there), the old socket mode, dotfiles
    // and tests; this script; extensions.
    const stage = path.join(scratch, "stage");
    copyTree(path.join(CODE_ROOT, "src"), path.join(stage, "src"), (r) => !/^(actions|legacy)(\/|$)/.test(r) && !path.basename(r).startsWith(".") && !r.endsWith(".test.ts"));
    copyTree(path.join(CODE_ROOT, "scripts"), path.join(stage, "scripts"), (r) => r === "export-parity.ts" || r === "parity" || /^parity\/[^/]+\.ts$/.test(r));
    for (const f of ["package.json", "tsconfig.json"]) fs.copyFileSync(path.join(CODE_ROOT, f), path.join(stage, f));
    fs.symlinkSync(path.join(CODE_ROOT, "node_modules"), path.join(stage, "node_modules"));

    const outPublic = path.join(scratch, "out-public");
    runChild(stage, outPublic, scratch, bin);

    const generated = path.join(CODE_ROOT, "swift", "Sources", "SlackMeKit", "Persona", "PromptTemplates.generated.swift");
    const vectors = path.join(CODE_ROOT, "swift", "Tests", "Vectors");
    const genNew = fs.readFileSync(path.join(outPublic, "PromptTemplates.generated.swift"));

    if (check) {
      const diffs: string[] = [];
      const a = listing(outPublic);
      const b = listing(vectors);
      for (const f of new Set([...a.keys(), ...b.keys()])) if (!a.get(f)?.equals(b.get(f) ?? Buffer.alloc(0)) || !b.has(f)) diffs.push(path.relative(CODE_ROOT, path.join(vectors, f)));
      if (!fs.existsSync(generated) || !genNew.equals(fs.readFileSync(generated))) diffs.push(path.relative(CODE_ROOT, generated));
      if (diffs.length) {
        console.error(`out of date (regenerate with npx tsx scripts/export-parity.ts):\n  ${diffs.join("\n  ")}`);
        return 1;
      }
      console.log("vectors up to date");
      return 0;
    }
    fs.mkdirSync(vectors, { recursive: true, mode: 0o755 });
    for (const f of listing(vectors).keys()) fs.rmSync(path.join(vectors, f));
    for (const [f, bytes] of listing(outPublic)) fs.writeFileSync(path.join(vectors, f), bytes, { mode: 0o644 });
    console.log(`wrote ${listing(outPublic).size} files → ${path.relative(CODE_ROOT, vectors)}`);
    fs.writeFileSync(generated, genNew);
    console.log(`wrote ${path.relative(CODE_ROOT, generated)}`);
    return 0;
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }
}

// ---------------------------------------------------------------- child: guard

function guard(): { dataRoot: string; stateDir: string } {
  const dataRoot = process.env.SLACKME_DATA_ROOT ?? "";
  const stateDir = process.env.SLACKME_TEST_STATE_DIR ?? "";
  const root = fs.realpathSync(CODE_ROOT);
  const inside = (p: string) => {
    const r = fs.realpathSync(p);
    return r === root || r.startsWith(`${root}${path.sep}`);
  };
  const ok =
    path.isAbsolute(dataRoot) && path.isAbsolute(stateDir) && fs.existsSync(dataRoot) && fs.existsSync(stateDir) && !inside(dataRoot) && !inside(stateDir) && !fs.existsSync(path.join(dataRoot, ".env"));
  if (!ok) {
    console.error("export-parity: refusing to run without a scratch data root and state dir outside the code (run it without --emit)");
    process.exit(2);
  }
  return { dataRoot, stateDir };
}

// ---------------------------------------------------------------- child: vectors

/** ParityContext.normalizeArgv for this run (TS hook commands are `node --import tsx <HOOKS.x> …`). */
async function argvNormalizer(stateDir: string, dataRoot: string): Promise<(args: string[]) => string[]> {
  const { HOOKS } = await import("../src/hookcmd.ts");
  const subs: [string, string][] = [[HOOKS.send, "send"], [HOOKS.docs, "docs"], [HOOKS.site, "site"], [HOOKS.siteResult, "site-result"], [HOOKS.reviewBash, "review-bash"]];
  const hookSub = (cmd: string) => subs.find(([script]) => cmd.includes(script))?.[1];
  type Settings = { hooks?: Record<string, { hooks?: { command?: unknown }[] }[]> };
  return (args) => {
    const out = [...args];
    for (let i = 0; i + 1 < out.length; i++) {
      if (out[i] !== "--settings") continue;
      let s: Settings;
      try {
        s = JSON.parse(out[i + 1]) as Settings;
      } catch {
        continue;
      }
      if (s && typeof s === "object" && s.hooks && typeof s.hooks === "object")
        for (const groups of Object.values(s.hooks))
          for (const g of Array.isArray(groups) ? groups : [])
            for (const h of Array.isArray(g?.hooks) ? g.hooks : []) {
              const sub = typeof h?.command === "string" ? hookSub(h.command) : undefined;
              if (sub) h.command = `<hook:${sub}>`;
            }
      out[i + 1] = JSON.stringify(s);
      i++;
    }
    const tags: [string, string][] = [[stateDir, "<state>"], [dataRoot, "<data>"], [CODE_ROOT, "<code>"]];
    return out.map((a) => tags.reduce((x, [dir, tag]) => (dir ? x.split(dir).join(tag) : x), a));
  };
}

async function emit(mode: "public", out: string): Promise<void> {
  const { stateDir } = guard();
  Date.now = () => FIXED_NOW;
  const files = new Map<string, string[]>();
  const add = (file: string, fn: string, input: Json, output: Json) => {
    const lines = files.get(file) ?? [];
    lines.push(JSON.stringify({ fn, input, output }));
    files.set(file, lines);
  };
  const attempt = (f: () => Json): Json => {
    try {
      return f();
    } catch (e) {
      return { error: (e as Error).message };
    }
  };
  const dataRoot = path.resolve(process.env.SLACKME_DATA_ROOT ?? "");
  const normalizeArgv = await argvNormalizer(stateDir, dataRoot);
  const ctx: ParityContext = { mode, add, now: FIXED_NOW, setNow: (ms) => (Date.now = () => ms), stateDir, attempt, dataRoot, codeRoot: CODE_ROOT, normalizeArgv };

  const packs = (await import("../src/packs.ts")).packs;
  if (packs.length !== 0) throw new Error("public vectors must come from a pack-less tree");

  jsonVectors(ctx);
  stringVectors(ctx);
  regexVectors(ctx);
  await dotenvVectors(ctx);
  dateVectors(ctx);
  pathVectors(ctx);
  bigintVectors(ctx);
  await hashVectors(ctx);
  await configVectors(ctx);
  const templates = await personaVectors(ctx);
  fs.mkdirSync(out, { recursive: true });
  fs.writeFileSync(path.join(out, "PromptTemplates.generated.swift"), generatedSwift(templates, (await import("../src/persona.ts")).SLOT_DEFAULTS));
  await messageVectors(ctx);
  await egressVectors(ctx);
  await healthVectors(ctx);
  await stableKeyVectors(ctx);
  await voiceShuffleVectors(ctx);
  await postedAndTriggerVectors(ctx);
  await outboxVectors(ctx);
  await childEnvVectors(ctx);
  await hookVectors(ctx);
  await kitPathVectors(ctx);
  localTimeVectors(ctx);

  const ext = path.join(HERE, "parity");
  if (fs.existsSync(ext)) {
    for (const f of fs.readdirSync(ext).filter((x) => x.endsWith(".ts")).sort()) {
      ctx.setNow(FIXED_NOW);
      const m = (await import(pathToFileURL(path.join(ext, f)).href)) as { default?: (v: ParityContext) => Promise<void> | void };
      await m.default?.(ctx);
    }
  }

  fs.mkdirSync(out, { recursive: true });
  for (const [file, lines] of [...files].sort(([a], [b]) => (a < b ? -1 : 1))) fs.writeFileSync(path.join(out, `${file}.jsonl`), `${lines.join("\n")}\n`);
  fs.writeFileSync(path.join(out, "MANIFEST.json"), `${JSON.stringify(manifest(mode), null, 2)}\n`);
}

function manifest(mode: "public"): Json {
  const sources: Record<string, string> = {};
  const walk = (dir: string, rel: string) => {
    for (const e of fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => (a.name < b.name ? -1 : 1))) {
      const r = `${rel}/${e.name}`;
      if (e.isDirectory()) walk(path.join(dir, e.name), r);
      else if (/\.(ts|mts|mjs)$/.test(e.name) && !e.name.endsWith(".test.ts")) sources[r.slice(1)] = sha256(fs.readFileSync(path.join(dir, e.name)));
    }
  };
  walk(path.join(CODE_ROOT, "src"), "/src");
  walk(HERE, "/scripts");
  const version = (p: string) => (JSON.parse(fs.readFileSync(path.join(CODE_ROOT, "node_modules", p, "package.json"), "utf8")) as { version: string }).version;
  return { generator: "scripts/export-parity.ts", mode, node: process.version, packages: { dotenv: version("dotenv"), tsx: version("tsx"), zod: version("zod") }, fixedNow: FIXED_NOW, sources };
}

// ---------------------------------------------------------------- JSCompat: JSON, strings, regex, dotenv, dates, bigint

function jsonVectors(v: ParityContext): void {
  const texts = [
    "", " ", "{", "[", "x", "{x", '{"a"', '{"a":', '{"a":1', '{"a":1,', '{"a":1,}', "[1,]", "[1 2]", '{"a" 1}', '"abc', '"a\u0001b"', '"\\x"', '"\\u12"', "-", "1.", "1e", "01", "1 2",
    "tru", "nul", '{"a":1}x', "﻿{}", "[1,\n2,\nx]", '{"a":"b"\n,\n"c"}', `"${"a".repeat(40)}\\q"`, "{'a':1}", '{"a":NaN}', "-x", "1.e5", "+1", ".5", "[,]", "{,}", '"\\uZZZZ"', "\n\n  }",
    '"\\', '"\\u', '"\\u1', "tr ue", "t1", 't"', "trUe", "nulx", "falsy", "[tru", "[1,2", '{"a":1 "b":2}', '"a" "b"', "[1]]", '{"a":[1}', "-01", "- 1", "1.5e+", "1e+5x", '{"\\x":1}', '{"a\nb":1}',
    "[ 1]", "[1 ]", '{"a":1}\u0000', '{\r\n"a" 1}', '{\r"a" 1}', '{\n\r"a" 1}', '{\r\r\n"a" 1}', '{ "a":1}', "[\n1,\r\n2,\r3 4]",
    `[${"1,".repeat(5)}x${",2".repeat(5)}]`, `[${"1,".repeat(40)}x${",2".repeat(40)}]`, `x${"1".repeat(200)}`, `${"1".repeat(200)}x`, `[${"1,".repeat(3)}}`, "[1,2,é]", "　{}",
    `[${"1,".repeat(30)}😀${",2".repeat(30)}]`,
    // valid
    "null", "true", "false", "0", "-0", "1", "-1.5e-3", "1E2", "1e400", "-1e400", "1e-400", "123456789012345678901234567890", "0.1", "5e-324", "1.7976931348623157e308",
    '"plain"', '"esc \\" \\\\ \\/ \\b \\f \\n \\r \\t \\u0041 \\u00e9 \\ud83d\\ude00"', '"   raw separators"', '"한국어 😀 é é"',
    "[]", "{}", "[[]]", '{"a":{}}', '{"a":1,"a":2,"b":3,"1":4,"0":5}', '{"b":1,"10":2,"9":3,"a":4,"-1":5,"01":6,"4294967295":7,"4294967294":8}', '{"__proto__":1,"constructor":2}',
    '\t\n\r {"a" : [ 1 , 2 ] } \n', '[1,[2,[3,[4,{"x":[]}]]]]', '{"z":null,"y":[true,false,null],"x":{"w":"v"}}', `[${"[".repeat(200)}${"]".repeat(200)}]`,
    '{"text":"<@U0FAKEUSER1|kim> 안녕 :wave:\\n> 인용","ts":"1700000000.000100"}', '[0.1,0.2,0.30000000000000004,1e21,1e-7,123e-20,100,1e20,2e-7,0.000001]',
  ];
  for (const text of texts)
    v.add("json", "parse", { text }, v.attempt(() => {
      const val = JSON.parse(text) as unknown;
      return { compact: JSON.stringify(val), pretty: JSON.stringify(val, null, 2) };
    }));

  const numbers = [0, 1, -1, 0.1, 1e21, 1e-7, 123e-20, 1.5e300, 2 ** 53, 2 ** 53 + 2, 1 / 3, 100, 1e20, 123456789012345680000, 5e-324, 1.7976931348623157e308, 0.000001, 0.0000001, 1.2e-6, 4.35, 0.1 + 0.2, 1e100, 12345678.9, 999999999999999900000, 1e22, 0.5, 2.5e-5, 255, 1234.5678, 9007199254740993, -2.5e-8, 1.0000000000000002];
  for (const n of numbers) v.add("json", "number", { n }, { string: String(n), json: JSON.stringify(n) });
  for (const [name, n] of [["-0", -0], ["NaN", NaN], ["Infinity", Infinity], ["-Infinity", -Infinity]] as [string, number][])
    v.add("json", "number", { special: name }, { string: String(n), json: JSON.stringify(n) });

  const strings = ["", "plain", 'q"uote', "back\\slash", "/slash", "\u0000\u0001\u001f\u007f\b\f\n\r\t", "  ", "é é 한국어 😀", "﻿bom", "a\u0085b"];
  for (const s of strings) v.add("json", "quote", { s }, JSON.stringify(s));
}

function stringVectors(v: ParityContext): void {
  const ws = ["", "  a  ", "\t\n\u000b\f\r a   \u2000     　﻿", "\u0085a\u0085", "᠎a​", " 한국 "];
  for (const s of ws) v.add("strings", "trim", { s }, { trim: s.trim(), trimStart: s.trimStart(), trimEnd: s.trimEnd() });

  const sliceCases: [string, number, number | null][] = [["abcdef", 0, 3], ["abcdef", -2, null], ["abcdef", 2, -1], ["abcdef", 4, 2], ["한국어 텍스트", 1, 4], ["abc", 0, 100], ["abc", -100, 2], ["éx", 0, 1], ["a\r\nb", 1, 2]];
  for (const [s, a, b] of sliceCases) v.add("strings", "slice", { s, start: a, end: b }, b === null ? s.slice(a) : s.slice(a, b));
  for (const [s, a, b] of sliceCases) v.add("strings", "substring", { s, start: a, end: b }, b === null ? s.substring(a) : s.substring(a, b));
  for (const s of ["abc", "한국어", "a\r\nb", "é", "😀x"]) v.add("strings", "length", { s }, s.length);

  const cases = ["ABC Déjà ÀÉÎ", "ΑΣ ΟΔΟΣ Σ ΣΑ ΑΣ.", "İstanbul I ı", "ß ﬁ Ǆ ǅ", "KELVIN K ſ", "ẞ", "한국어 ABC", "ΌΣΟΣ", "Σ", "aΣ", "aΣb", "áΣ", "AΣ'", "1Σ"];
  for (const s of cases) v.add("strings", "case", { s }, { lower: s.toLowerCase(), upper: s.toUpperCase() });
  for (const s of ["é", "각", "한국", "Å Å Å", "ﬁ", "Ǻ", "ㄱㅏ"]) v.add("strings", "nfc", { s }, s.normalize("NFC"));

  const splits: [string, string][] = [["a\nb\r\nc", "\n"], ["a,b,,c,", ","], ["", ","], ["abc", ""], ["a--b--c", "--"], ["no sep", "|"], ["x\r\ny", "\r\n"]];
  for (const [s, sep] of splits) v.add("strings", "split", { s, sep }, s.split(sep));

  const sorts = [["b", "a", "B", "A", "10", "9", "ä", "한", "😀", "", "￿"], ["2025-01-02", "2025-01-01"], ["x", "x", "y"]];
  for (const arr of sorts) v.add("strings", "sort", { arr }, [...arr].sort());
  const pairs: [string, string][] = [["a", "b"], ["😀", ""], ["é", "é"], ["", "a"], ["abc", "ab"], ["1700000000.000100", "1700000000.000099"]];
  for (const [a, b] of pairs) v.add("strings", "compare", { a, b }, a < b ? -1 : a > b ? 1 : 0);

  const nums = ["", "  ", "12", " 12 ", "1.5", "-1.5e3", "1e", ".5", "5.", "0x1A", "0o17", "0b101", "-0x1A", "Infinity", "-Infinity", "+Infinity", "infinity", "1,000", "1_000", "12abc", " 12 ", "1700000000.000100", "00012", "+5", "--5", "0.0000001"];
  for (const s of nums) {
    const n = Number(s);
    v.add("strings", "toNumber", { s }, Object.is(n, -0) ? "-0" : String(n));
  }

  const toStr: Json[] = [null, true, false, 0, 1.5, -1e21, "s", [1, "a", null, [2, 3]], { a: 1 }, [], [null]];
  for (const x of toStr) v.add("strings", "toString", { v: x }, String(x));

  const reps: [string, string, string][] = [["a-b-a", "a", "[$&]"], ["a-b-a", "a", "$$"], ["a-b-a", "b", "$`|$'"], ["a-b-a", "a", "$1$0$<x>"], ["xyz", "", "_"], ["aaa", "aa", "b"], ["{OWNER} and {OWNER}", "{OWNER}", "A$&B"]];
  for (const [s, search, rep] of reps) v.add("strings", "replaceString", { s, search, rep }, { first: s.replace(search, rep), all: s.replaceAll(search, rep) });

  for (const [s, n, p] of [["7", 2, "0"], ["123", 2, "0"], ["5", 6, "ab"], ["", 3, "0"]] as [string, number, string][]) v.add("strings", "padStart", { s, n, pad: p }, s.padStart(n, p));
  const idx: [string, string][] = [["hello world", "o"], ["한국어 텍스트", "텍스트"], ["éx", "e"], ["abc", ""], ["abc", "d"]];
  for (const [s, search] of idx) v.add("strings", "search", { s, search }, { indexOf: s.indexOf(search), lastIndexOf: s.lastIndexOf(search), includes: s.includes(search), startsWith: s.startsWith(search), endsWith: s.endsWith(search) });
}

function regexVectors(v: ParityContext): void {
  type Op = "test" | "exec" | "matchAll" | "replace" | "split";
  const match = (m: RegExpExecArray | null): Json =>
    m ? { index: m.index, match: m[0], groups: m.slice(1).map((g) => g ?? null), named: m.groups ? Object.fromEntries(Object.entries(m.groups).map(([k, x]) => [k, x ?? null])) : null } : null;
  const run = (source: string, flags: string, subject: string, op: Op, rep = ""): Json => {
    switch (op) {
      case "test":
        return new RegExp(source, flags).test(subject);
      case "exec":
        return match(new RegExp(source, flags.replace("g", "")).exec(subject));
      case "matchAll":
        return [...subject.matchAll(new RegExp(source, flags.includes("g") ? flags : `${flags}g`))].map((m) => match(m as RegExpExecArray));
      case "replace":
        return subject.replace(new RegExp(source, flags), rep);
      case "split":
        return subject.split(new RegExp(source, flags.replace("g", "")));
    }
  };
  const cases: [string, string, string, Op, string?][] = [
    // \w \b \d \s are ASCII / JS-sized
    ["\\w+", "g", "abc 한국어 déjà_9", "matchAll"],
    ["\\b0x[0-9a-f]+\\b", "gi", "주소0xabc 그리고 0xDEF끝 x0x1", "replace", " "],
    ["\\bpersonal\\b", "", "personal_x", "test"],
    ["\\bpersonal\\b", "", "personal입니다", "test"],
    ["\\bpersonal\\b", "", "impersonal", "test"],
    ["\\d+", "g", "12 ١٢ 34", "matchAll"],
    ["\\s+", "g", "a\u000bb﻿c\u0085d e", "replace", "_"],
    ["\\S+", "g", "a\u000bb﻿c\u0085d", "matchAll"],
    ["\\B..\\B", "g", "abcdef gh", "matchAll"],
    // . ^ $ and the m / s flags
    ["^.+$", "", "a\u0085b\u000bc\fd", "test"],
    ["a.b", "", "a\nb", "test"],
    ["a.b", "s", "a\nb", "test"],
    ["^x", "gm", "x\nx\rx x\u0085x", "replace", "Y"],
    ["x$", "gm", "x\nx\rx x\u0085x", "replace", "Y"],
    ["x$", "", "x\n", "test"],
    ["^\\s*$", "", "", "test"],
    ["^#{1,6}\\s+(.+)$", "gm", "# 제목\n본문\n### 작은 제목  \n", "replace", "*$1*"],
    // classes
    ["[^]", "g", "a\nb", "matchAll"],
    ["[]", "", "abc", "test"],
    ["[\\w-.]+", "g", "a-b.c d_e", "matchAll"],
    ["[\\s\\S]*?x", "", "ab\ncx", "exec"],
    ["[:a-z0-9_+'-]+", "g", "a:b+c'd-e", "matchAll"],
    ["[\\[\\]{}&&--]", "g", "a[b]c{d}e&f-g", "matchAll"],
    ["[^\\s>]", "g", " > a", "matchAll"],
    // review-guard.ts / site-publish.ts CJK class: written with escapes only (a file tool once NFC-normalised U+F900 to
    // U+8C48 here, which pulls every Hangul syllable into the range); the raw-character and the \u-escape forms
    ["[\u3400-\u9fff\uf900-\ufaff]", "", "\ud55c\uad6d\uc5b4", "test"],
    ["[\u3400-\u9fff\uf900-\ufaff]", "", "\u4e2d\u6587", "test"],
    ["[\u3400-\u9fff\uf900-\ufaff]", "", "\uf91d", "test"],
    ["[\u3400-\u9fff\uf900-\ufaff]", "", "\u8c48", "test"],
    ["[\u3400-\u9fff\uf900-\ufaff]", "", "abc", "test"],
    ["[\\u3400-\\u9fff\\uf900-\\ufaff]", "", "\ud55c\uad6d\uc5b4", "test"],
    ["[\\u3400-\\u9fff\\uf900-\\ufaff]", "", "\u4e2d\u6587", "test"],
    ["[\\u3400-\\u9fff\\uf900-\\ufaff]", "", "\uf91d", "test"],
    ["[\\u3400-\\u9fff\\uf900-\\ufaff]", "", "\u8c48", "test"],
    ["[\\u3400-\\u9fff\\uf900-\\ufaff]", "", "abc", "test"],
    // unicode properties (u flag) and their absence
    ["[^\\p{L}\\p{N}]+", "gu", "#7 봤는데 이슈 <https://x|PR> 3개 :ok: é ١٢", "replace", ""],
    ["\\p{L}", "", "p{L}", "test"],
    ["^[\\s>]*(:robot_face:|🤖)\\s*", "u", "> 🤖 넵", "replace", ""],
    // groups, backrefs, lazy, alternation
    ["<(?:https?|mailto):[^|>]*\\|([^>]*)>", "g", "<https://e.com/a|링크> <mailto:x@y.z|메일> <https://plain>", "replace", "$1"],
    ["<[@#!][^>]*>", "g", "<@U0FAKE1|kim> <#C0FAKE|chan> <!here>", "replace", " "],
    ["(['\"`])([\\s\\S]*)\\1", "", "'abc'", "exec"],
    ["(?<year>\\d{4})-(?<month>\\d{2})", "", "on 2026-01 ok", "exec"],
    ["(?<year>\\d{4})-(?<month>\\d{2})", "g", "2026-01 2025-12", "replace", "$<month>/$<year> [$&] $2$1 $$ $9 $<nope>"],
    ["(a)|(b)", "g", "ab", "matchAll"],
    ["\\*\\*(.+?)\\*\\*", "g", "**굵게** 보통 **또**", "replace", "$1"],
    ["!{2,}", "g", "와!!! 네!!", "replace", "!"],
    ["\\n{3,}", "g", "a\n\n\n\nb", "replace", "\n\n"],
    ["x{", "", "ax{b", "test"],
    ["a{2}", "", "caab", "exec"],
    ["\\{\\{>(\\w+)\\}\\}", "g", "{{>scope}} {{>doIt}}- x", "matchAll"],
    ["\\{\\{#(\\w+)\\}\\}([\\s\\S]*?)\\{\\{\\/\\1\\}\\}", "g", "{{#review}}A{{/review}}{{#actions}}B\n{{/actions}}", "matchAll"],
    // i flag
    ["(?:[lmn]|ng)$", "i", "KIM", "test"],
    ["(?:[lmn]|ng)$", "i", "Lee", "test"],
    ["timed out|ETIMEDOUT|SIGTERM", "i", "Claude TIMED OUT after 360s", "test"],
    ["-----BEGIN [A-Z ]*PRIVATE KEY-----", "", "x -----BEGIN RSA PRIVATE KEY----- FAKE y", "test"],
    // escapes
    ["\\u0041\\x42\\0\\t", "", "AB\u0000\t", "test"],
    ["a\\/b\\.c", "", "a/b.c", "test"],
    ["\\cJ", "", "\n", "test"],
    // empty matches, split
    ["", "g", "abc", "replace", "-"],
    ["x*", "g", "axbxx", "replace", "-"],
    ["\\s*,\\s*", "", "a , b,c ,d", "split"],
    ["(,)", "", "a,b", "split"],
    ["", "", "abc", "split"],
    ["\\r\\n?", "mg", "a\r\nb\rc\n", "replace", "\n"],
  ];
  for (const [source, flags, subject, op, rep] of cases) v.add("regex", op, { source, flags, subject, ...(rep !== undefined ? { rep } : {}) }, v.attempt(() => run(source, flags, subject, op, rep)));
}

async function dotenvVectors(v: ParityContext): Promise<void> {
  const dotenv = (await import("dotenv")).default;
  const sources = [
    "A=1\nB = two \nexport C=3\n# comment\nD=4 # trailing\n",
    "Q1='single # not comment'\nQ2=\"double\\nnewline\\r\"\nQ3=`back`\nQ4='a\\nb'\n",
    "EMPTY=\nSPACE=   \nDUP=1\nDUP=2\n123=num\nA.B-C_D=dots\n",
    "MULTI=\"line1\nline2\"\nAFTER=x\n",
    "CRLF=1\r\nCR=2\rLAST=3",
    "﻿BOM=1\n  INDENT=2\nnot a line\n=nokey\nKEY:colon value\nKEY2: v2\n",
    "INLINE=val#notcomment\nINLINE2=val #comment\nQUOTED=\"a\" # c\nUNTERMINATED=\"abc\nNEXT=1\n",
    "URL=https://x.example/a?b=c&d=e#frag\nJSON={\"a\":1}\nTRAIL=\"x\"y\n",
    "",
    "OK=1\n\n\n   \nZ= nbsp \n",
  ];
  for (const src of sources) v.add("dotenv", "parse", { src }, Object.entries(dotenv.parse(src)));
}

function dateVectors(v: ParityContext): void {
  const ms = [0, 1, -1, 999, 1768446245678, 86400000, -86400000, 951782400000, 4102444800000, 253402300799999, 253402300800000, -62135596800000, -62167219200001, 8.64e15, -8.64e15, 8.64e15 + 1, 1.5, -0.5];
  for (const t of ms) v.add("date", "iso", { ms: t }, v.attempt(() => new Date(t).toISOString()));
  const strs = ["2026-01-15T03:04:05.678Z", "2026-01-15", "2026-01", "2026", "2026-01-15T03:04Z", "2026-01-15T03:04:05+09:00", "2026-01-15T03:04:05.1Z", "2026-01-15T03:04:05.123456Z", "2026-02-30", "2026-13-01", "+002026-01-15T00:00:00Z", "-000001-01-01T00:00:00Z", "2026-01-15T24:00:00Z", "2026-01-15T03:04:05", "x", ""];
  for (const s of strs) {
    const t = Date.parse(s);
    v.add("date", "parse", { s }, Number.isNaN(t) ? null : t);
  }
}

function pathVectors(v: ParityContext): void {
  const cwd = "/work/dir";
  const parts: string[][] = [["/a", "b", "../c"], ["a", "", "b/"], ["/a/b", "/c"], [""], [], ["./x", "y/."], ["/", ".."], ["a", "..", ".."], ["~/x"], ["a//b///c"], ["/a/./b/../../.."]];
  for (const p of parts) v.add("path", "join", { parts: p }, path.posix.join(...p));
  for (const p of parts) v.add("path", "resolve", { parts: p, cwd }, path.posix.resolve(cwd, ...p));
  const ones = ["", ".", "/", "//", "a/b/", "/a/b.c/", "a.b.c", ".hidden", "a/.b", "/x/y/z.tar.gz", "../a", "a/b/..", "file."];
  for (const p of ones) v.add("path", "parts", { p }, { normalize: path.posix.normalize(p), basename: path.posix.basename(p), dirname: path.posix.dirname(p), extname: path.posix.extname(p), isAbsolute: path.posix.isAbsolute(p) });
  v.add("path", "basenameExt", { p: "/a/b.ts", ext: ".ts" }, path.posix.basename("/a/b.ts", ".ts"));
  v.add("path", "basenameExt", { p: "/a/.ts", ext: ".ts" }, path.posix.basename("/a/.ts", ".ts"));
  const rel: [string, string][] = [["/a/b", "/a/b/c/d"], ["/a/b/c", "/a/x"], ["/a", "/a"], ["/", "/a"], ["/a/b", "/"], ["/home/u/work", "/home/u/work-2/x"], ["/a/b/", "/a/b/c"]];
  for (const [a, b] of rel) v.add("path", "relative", { from: a, to: b }, path.posix.relative(a, b));
}

function bigintVectors(v: ParityContext): void {
  const pairs: [string, string][] = [["0", "0"], ["1", "2"], ["999999999", "1"], ["123456789012345678901234567890", "987654321098765432109876543210"], ["-5", "3"], ["5", "-30"], ["-1000000000", "1000000000"], ["", "7"], [" 12 ", "0x10"], ["0b101", "0o17"], ["1.5", "1"], ["1e3", "1"], ["-0", "0"], ["+7", "1"], ["abc", "1"], ["-0x10", "1"]];
  for (const [a, b] of pairs) v.add("bigint", "add", { a, b }, v.attempt(() => (BigInt(a) + BigInt(b)).toString()));
}

async function hashVectors(v: ParityContext): Promise<void> {
  const { digest } = await import("../src/outbox.ts");
  const { sha } = await import("../src/review-guard.ts");
  for (const s of ["", "abc", "  넵 확인해볼게요\n", "　x﻿", "\u0085x", "😀 é é", "a\r\nb"]) v.add("hash", "sha256", { s }, { sha: sha(s), digest: digest(s) });
}

// ---------------------------------------------------------------- config (zod)

async function configVectors(v: ParityContext): Promise<void> {
  const { loadConfig, postMode } = await import("../src/config.ts");
  const dir = fs.mkdtempSync(path.join(v.stateDir, "cfg-"));
  const texts = [
    "{}",
    fs.readFileSync(path.join(process.env.SLACKME_DATA_ROOT ?? "", "config", "slackme.json"), "utf8"),
    '{"principal":{"pronoun":"it"}}',
    '{"principal":{"name":5,"patterns":"x"},"repoMaxAgeSec":0,"answer":{"maxConcurrent":0.5,"deepEffort":"ultra"}}',
    '{"repos":[{"name":"a b","slug":"x"}]}',
    '{"repos":[{"name":"ok","slug":"o/k"},{"name":"two","slug":"o/t","branch":"dev"}]}',
    '{"trigger":{"channels":["c123","C12"]}}',
    '{"answer":null,"poll":null}',
    '{"poll":{"daySec":30,"dayEndHour":25}}',
    '{"poll":{}}',
    '{"review":{"approvalTtlHours":-1,"doc":{"id":"x"},"site":{"slug":1}}}',
    '{"review":{"doc":{"id":"d","bodyId":"b","url":"u","extra":1},"site":{"slug":"s","url":"u"}}}',
    '{"repoMaxAgeSec":9007199254740993}',
    '{"repoMaxAgeSec":300.0,"review":{"approvalTtlHours":1.5}}',
    "[]",
    "null",
    '"x"',
    '{"zzz":1,"principal":{"name":"A","extra":1},"aaa":{"b":2},"trigger":{"channelNames":{"C1":"x"},"channels":["C1"],"questionChannels":["C1","C2"]},"knowledge":{"channels":["C2","C1"]}}',
    // Swift-only top-level blocks: TS keeps them as they are (unknown keys); Swift validates them itself.
    '{"backends":{"roles":{"answer":"codex"}},"importers":{"codex":{"enabled":true}}}',
    '{"backends":{"roles":{"text":"codex","reviewA":"codex","router":"agy"},"models":{"codex":"gpt-5.3"},"bins":{"agy":"/opt/agy/bin/agy"},"slack":"webapi"},"importers":{"codex":{"enabled":true,"processWith":"claude"}}}',
    '{"backends":{"roles":{"answer":"claude","reviewA":"agy","text":"claude"},"models":{"claude":"opus"},"bins":{"agy":"/opt/agy/bin/agy","codex":"/x/codex"},"slack":"webapi"},"importers":{"claude":{"enabled":false}}}',
    '{"backends":{"bins":{"gemini":"/x"}},"importers":{"gemini":{"enabled":true}}}',
    '{"sessionMemory":{"enabled":true,"record":{"decisions":true,"results":false,"process":true},"audience":"owner","idleMin":45,"intervalMin":20,"model":"opus","maxChunksPerRun":2,"keepSessions":50,"keepDays":30,"retention":"delete"}}',
    '{"sessionMemory":{"enabled":true}}',
    '{"sessionMemory":{"enabled":"yes","audience":"everyone","idleMin":0,"record":{"decisions":1,"extra":true},"keepDays":1.5,"retention":"shred","other":1}}',
    '{"sessionMemory":null}',
    '{"knowledge":{"teamAuthors":["a"],"ownerNotesDirs":["~/n"],"ownerProfileFiles":[],"chatDecisions":{"projects":["~/p"]}}}',
    '{"knowledge":{"chatDecisions":{"intervalMin":0,"projects":[1]},"maxDecisionsKb":-1,"teamAuthors":"x"}}',
    '{"trigger":{"poster":"bot","postMode":"shadow","markPosts":true,"maxRepliesPerThread":-1,"dms":"yes"}}',
    '{"review":{"codeReviewLevel":"max","maxQueue":0,"timeoutMin":1.5,"repos":["a/*",5]}}',
    '{"principal":null}',
    '{"principal":[]}',
    '{"scope":{"refusal":"업무만요","offTopicRefusal":1}}',
    '{"slack":{"workspaceUrl":"https://x.slack.com"},"watcher":{"enabled":"no"},"persona":{"learnVoice":0}}',
    '{"answer":{"timeoutSec":-5,"threadMessages":0,"model":"","routerModel":null}}',
    '{"poll":{"daySec":60,"nightSec":59.5,"dayMaxSec":1e400,"dayStartHour":-1,"dayEndHour":0}}',
    '{"repos":{}}',
    '{"repos":[null,"x",{"name":"n"}]}',
    '{"repoRefreshIntervalSec":"900"}',
    '{"review":{"enabled":false,"repos":[]},"trigger":{"channels":[]},"knowledge":{"channels":["C1"]}}',
    '{"__proto__":{"x":1},"constructor":1}',
    '{"a":1,"a":2}',
    "{ bad json",
    "",
    '{"trigger":{"channels":["C0FAKECHAN1","G0FAKEGRP1"],"questionChannels":["G0FAKEGRP1","D1"]}}',
  ];
  for (const [i, text] of texts.entries()) {
    const f = path.join(dir, `c${i}.json`);
    fs.writeFileSync(f, text);
    v.add("config", "loadConfig", { text }, v.attempt((): Json => {
      try {
        return { ok: true, config: JSON.parse(JSON.stringify(loadConfig(f))) as Json };
      } catch (e) {
        const err = e as Error & { issues?: unknown };
        return { ok: false, name: err.name, message: err.message, issues: err.issues ? (JSON.parse(JSON.stringify(err.issues)) as Json) : null };
      }
    }));
  }
  const base = loadConfig();
  for (const env of [undefined, "shadow", "live", " shadow ", "LIVE", ""]) {
    for (const mode of ["live", "shadow"] as const) {
      if (env === undefined) delete process.env.POST_MODE;
      else process.env.POST_MODE = env;
      v.add("config", "postMode", { configPostMode: mode, POST_MODE: env ?? null }, postMode({ ...base, trigger: { ...base.trigger, postMode: mode } }));
    }
  }
  delete process.env.POST_MODE;
}

// ---------------------------------------------------------------- persona & prompts

const TEMPLATE_NAMES = ["answerSystem", "route", "extract", "verify", "distill", "scope", "digest"] as const;
type TemplateName = (typeof TEMPLATE_NAMES)[number];

async function templateTexts(): Promise<Record<TemplateName, string>> {
  return {
    answerSystem: (await import("../src/answer.ts")).ANSWER_SYSTEM_TEMPLATE,
    route: (await import("../src/route.ts")).ROUTE_TEMPLATE,
    extract: (await import("../src/chat-decisions.ts")).EXTRACT_TEMPLATE,
    verify: (await import("../src/review.ts")).VERIFY_TEMPLATE,
    distill: (await import("../src/owner.ts")).DISTILL_TEMPLATE,
    scope: (await import("../src/scope.ts")).SCOPE_TEMPLATE,
    digest: (await import("../src/knowledge.ts")).DIGEST_TEMPLATE,
  };
}

async function personaVectors(v: ParityContext): Promise<Record<TemplateName, string>> {
  const P = await import("../src/persona.ts");
  const { loadConfig } = await import("../src/config.ts");
  const cfg = loadConfig();
  const T = await templateTexts();
  for (const name of TEMPLATE_NAMES) v.add("persona", "template", { name }, { text: T[name], sha256: sha256(T[name]) });
  v.add("persona", "slotDefaults", null, Object.entries(P.SLOT_DEFAULTS));
  v.add("persona", "refusalDefaults", null, { personal: P.DEFAULT_REFUSAL_PERSONAL, offTopic: P.DEFAULT_REFUSAL_OFF_TOPIC });

  type Principal = typeof cfg.principal;
  const principals: Principal[] = [
    cfg.principal,
    { name: "민준", role: "", roleShort: "", pronoun: "they", patterns: [] },
    { name: "Alex", role: "a backend engineer", roleShort: "a backend engineer", pronoun: "they", patterns: ["ship small", "measure first"] },
    { name: "Kim", role: "", roleShort: "a lead", pronoun: "he", patterns: ["one"] },
    { name: "이서연", role: "a designer", roleShort: "", pronoun: "she", patterns: [] },
    { name: "A$&B\\{{nope}} $1", role: "r$'", roleShort: "s$`", pronoun: "he", patterns: ["$&", "{{name}}"] },
    { name: "", role: "", roleShort: "", pronoun: "they", patterns: [] },
    { name: "민준 ", role: "", roleShort: "", pronoun: "she", patterns: [] },
  ];
  for (const name of ["Alex", "Kim", "Lee", "Sung", "SUNG", "Jon", "Al", "민준", "민수", "강", "가", "", " ", "민준 ", "Bob2", "ㄱ", "😀"]) v.add("persona", "hasFinalConsonant", { name }, P.hasFinalConsonant(name));
  for (const p of principals) v.add("persona", "tokens", { principal: p as unknown as Json }, P.tokens(p));

  const none = P.personaFlags(null);
  const all = Object.fromEntries(Object.keys(none).map((k) => [k, true]));
  const flagSets: Record<string, boolean>[] = [none, all, { ...none, review: true, actions: true }, { ...none, review: false, actions: true }];
  v.add("persona", "personaFlags", { cfg: null }, none);
  v.add("persona", "personaFlags", { cfg: "fixture" }, P.personaFlags(cfg));
  v.add("persona", "personaFlags", { cfg: { reviewEnabled: false, reviewRepos: ["a/b"] } }, P.personaFlags({ ...cfg, review: { ...cfg.review, enabled: false } }));
  v.add("persona", "personaFlags", { cfg: { reviewEnabled: true, reviewRepos: [] } }, P.personaFlags({ ...cfg, review: { ...cfg.review, repos: [] } }));

  type Cfg = typeof cfg;
  const cfgs: (Cfg | null)[] = [
    cfg,
    null,
    { ...cfg, scope: { refusal: "업무 질문만 받아요.", offTopicRefusal: "  " }, review: { ...cfg.review, repos: ["acme-FAKE/*"] } },
    { ...cfg, review: { ...cfg.review, repos: ["a-FAKE/x", "b-FAKE/*"] } },
    { ...cfg, review: { ...cfg.review, repos: ["a-FAKE/x", "a-FAKE/y"] } },
    { ...cfg, review: { ...cfg.review, repos: [] }, scope: { refusal: " 공백 ", offTopicRefusal: "오프토픽 $&" } },
  ];
  const cfgInput = (c: Cfg | null): Json => (c ? { scope: { refusal: c.scope.refusal, offTopicRefusal: c.scope.offTopicRefusal }, review: { repos: c.review.repos } } : null);
  for (const c of cfgs) v.add("persona", "configTokens", { cfg: cfgInput(c) }, P.configTokens(c));

  const render = (template: string, p: Principal, flags: Record<string, boolean>, c: Cfg | null): Json => v.attempt(() => P.persona(template, p, flags, { cfg: c, slots: P.SLOT_DEFAULTS }));
  // Every principal with every feature off and on; the other flag sets and configs with two principals.
  const matrix: [Principal, Record<string, boolean>, Cfg | null][] = [
    ...principals.flatMap((p) => [none, all].map((f): [Principal, Record<string, boolean>, Cfg | null] => [p, f, cfg])),
    ...[principals[1], principals[2]].flatMap((p) => flagSets.slice(2).map((f): [Principal, Record<string, boolean>, Cfg | null] => [p, f, cfg])),
    [principals[2], all, cfgs[2]],
    [principals[2], all, null],
  ];
  for (const name of TEMPLATE_NAMES)
    for (const [p, flags, c] of matrix) v.add("persona", "render", { template: name, principal: p as unknown as Json, flags, cfg: cfgInput(c) }, render(T[name], p, flags, c));
  const raw = ["{{nope}}", "{{#nope}}x{{/nope}}", "{{>nope}}", "{{>scope}}", "{{#review}}a{{#actions}}b{{/actions}}c{{/review}}", "{{#review}}{{#review}}x{{/review}}{{/review}}", "{{name}}{{ name }}{{>doIt}}{{}}", "{{#review}}unclosed", "{{he}} type{{s}} {{He}} {{HIS}} {{hes}}"];
  for (const t of raw) for (const flags of [none, all]) v.add("persona", "render", { raw: t, principal: principals[2] as unknown as Json, flags, cfg: cfgInput(cfg) }, render(t, principals[2], flags, cfg));

  // The prompts as the bot builds them at start, from the fixture config (no pack).
  const systems: Record<string, string> = {
    answerSystem: (await import("../src/answer.ts")).ANSWER_SYSTEM_PROMPT,
    route: (await import("../src/route.ts")).ROUTE_SYSTEM,
    extract: (await import("../src/chat-decisions.ts")).EXTRACT_SYSTEM,
    verify: (await import("../src/review.ts")).VERIFY_SYSTEM,
    distill: (await import("../src/owner.ts")).DISTILL_PROMPT,
    scope: (await import("../src/scope.ts")).SCOPE_SYSTEM_PROMPT,
    digest: (await import("../src/knowledge.ts")).DIGEST_SYSTEM_PROMPT,
  };
  for (const [name, text] of Object.entries(systems)) v.add("persona", "system", { name, config: "fixture" }, text);
  const scope = await import("../src/scope.ts");
  v.add("persona", "refusals", { config: "fixture" }, { personal: scope.REFUSAL_PERSONAL, offTopic: scope.REFUSAL_OFF_TOPIC });
  v.add("persona", "principal", { config: "fixture", APPROVER_NAME: null }, P.principal() as unknown as Json);

  // buildAnswerPrompt (answer.ts): the answer prompt around the thread.
  const { buildAnswerPrompt } = await import("../src/answer.ts");
  type Line = Parameters<typeof buildAnswerPrompt>[0][number];
  type Head = Parameters<typeof buildAnswerPrompt>[1][number];
  const heads: Head[] = [{ name: "example-repo", slug: "example-org/example-repo", branch: "main", sha: "1a2b3c4", date: "2026-01-14" }, { name: "two", slug: "o/two", branch: "dev", sha: "abcdef0", date: "2025-12-31" }];
  const long = Array.from({ length: 400 }, (_, i) => ({ user: `user${i}`, text: `메시지 ${i} ${"가나다라".repeat(10)}`, ts: `17000000${String(i).padStart(2, "0")}.000100` }));
  const threads: [Line[], Head[], string, string | undefined, string[]][] = [
    [[{ user: "kim", text: "질문", ts: "1" }], [], "mention", "Alex", []],
    [[{ user: "kim", text: ":robot_face: 넵", ts: "1", otherBot: true }, { user: "kim", text: "질문", ts: "2" }], [], "mention", "Alex", []],
    [[{ user: "Alex", text: "제 답", ts: "1.1", isBot: true }, { user: "lee", text: "추가 질문 $& {{name}}", ts: "1.2" }], heads, "followup", undefined, ["넵 확인해볼게요", "그거 머지됐어요"]],
    [long, heads, "thread", "민준", ["샘플"]],
    [[], heads, "dm", "the owner", []],
  ];
  for (const [thread, hs, trigger, owner, samples] of threads)
    v.add("answer-prompt", "buildAnswerPrompt", { thread: thread as unknown as Json, heads: hs as unknown as Json, trigger, ownerName: owner ?? null, samples }, owner === undefined ? buildAnswerPrompt(thread, hs, trigger, undefined, samples) : buildAnswerPrompt(thread, hs, trigger, owner, samples));
  return T;
}

/** swift/Sources/SlackMeKit/Persona/PromptTemplates.generated.swift */
function generatedSwift(T: Record<TemplateName, string>, slots: Record<string, string>): string {
  const literal = (s: string, indent: string): string => {
    let n = 1;
    while (s.includes(`"""${"#".repeat(n)}`) || s.includes(`\\${"#".repeat(n)}`)) n++;
    const h = "#".repeat(n);
    const body = s
      .split("\n")
      .map((l) => (l ? indent + l : l))
      .join("\n");
    return `${h}"""\n${body}\n${indent}"""${h}`;
  };
  const src = {
    answerSystem: "src/answer.ts ANSWER_SYSTEM_TEMPLATE",
    route: "src/route.ts ROUTE_TEMPLATE",
    extract: "src/chat-decisions.ts EXTRACT_TEMPLATE",
    verify: "src/review.ts VERIFY_TEMPLATE",
    distill: "src/owner.ts DISTILL_TEMPLATE",
    scope: "src/scope.ts SCOPE_TEMPLATE",
    digest: "src/knowledge.ts DIGEST_TEMPLATE",
  } satisfies Record<TemplateName, string>;
  const lines = [
    "// GENERATED by scripts/export-parity.ts from the TS prompt templates. Do not edit: change the TS template, then run",
    "// `npx tsx scripts/export-parity.ts` (tests check every text against its SHA-256 and the vectors).",
    "",
    "public enum PromptTemplates {",
  ];
  for (const name of TEMPLATE_NAMES) {
    lines.push(`  /// ${src[name]}`, `  public static let ${name} = ${literal(T[name], "    ")}`, `  public static let ${name}SHA256 = "${sha256(T[name])}"`, "");
  }
  lines.push("  /// Every template by name, in the order above.", `  public static let all: [(name: String, text: String, sha256: String)] = [`);
  for (const name of TEMPLATE_NAMES) lines.push(`    ("${name}", ${name}, ${name}SHA256),`);
  lines.push("  ]", "", "  /// src/persona.ts SLOT_DEFAULTS, in order.", "  public static let slotDefaults: [(key: String, text: String)] = [");
  for (const [k, t] of Object.entries(slots)) lines.push(`    ("${k}", ${literal(t, "      ")}),`);
  lines.push("  ]", "}", "");
  return lines.join("\n");
}

// ---------------------------------------------------------------- Kit: messages, egress, health, stableKey, voice shuffle

async function messageVectors(v: ParityContext): Promise<void> {
  const M = await import("../src/messages.ts");
  const add = (fn: string, args: Json[], out: string) => v.add("messages", fn, args, out);
  for (const s of ["a", "a.", "a. ", " a。。", "a.b.", "...", "", "a!."]) add("noDot", [s], M.noDot(s));
  add("emo", ["white_check_mark"], M.emo("white_check_mark"));
  add("tick", ["#1"], M.tick("#1"));
  for (const ps of [["하루 한도 초과", "허용 목록에 없음."], ["한도 초과."], [], ["a。", " b. ", "c"]]) add("approvalText.policyBlocked", [ps], M.approvalText.policyBlocked(ps));
  for (const id of ["1", "a1b2c3d4", "-"]) {
    add("approvalText.notExecuted", [id], M.approvalText.notExecuted(id));
    add("approvalText.rejected", [id], M.approvalText.rejected(id));
    add("approvalText.expired", [id], M.approvalText.expired(id));
    add("approvalText.expired", [id, false], M.approvalText.expired(id, false));
    add("approvalText.failed", [id, "request timed out."], M.approvalText.failed(id, "request timed out."));
  }
  add("answerText.error", [], M.answerText.error);
  for (const r of ["PR 리뷰 기능이 지금 꺼져 있어요.", "x", "`a/b` 는 아니에요."]) add("answerText.reviewDeclined", [r], M.answerText.reviewDeclined(r));
  type Sev = "blocking" | "major" | "minor";
  const f = (severity: Sev, i: number, line = true) => ({ severity, titleKo: `이슈 ${i}.`, path: `src/app/a${i}.ts`, ...(line ? { line: i } : {}) });
  const seven = [f("minor", 1), f("major", 2), f("blocking", 3), f("major", 4), f("minor", 5), f("major", 6), f("minor", 7)];
  const control = M.reviewText.control("COMMENT", { approveEmoji: "white_check_mark", rejectEmoji: "x", ttlHours: 24 });
  const summaries: Parameters<typeof M.reviewSummary>[0][] = [
    { number: 7, findings: seven, openRaised: 1, resolved: ["로그 정리"], cleanLead: "", pageUrl: "https://example.com/review", control },
    { number: 7, findings: seven, openRaised: 0, resolved: [], cleanLead: "", control: "" },
    { number: 5, findings: [], openRaised: 0, resolved: [], cleanLead: "변경이 작고 테스트가 있어요", control: "" },
    { number: 5, findings: [], openRaised: 2, resolved: ["a", "b", "c"], cleanLead: "무시됨", pageUrl: "https://p", control: "끝" },
    { number: 9, findings: [f("minor", 1, false), f("blocking", 2)], openRaised: 0, resolved: [], cleanLead: "x", control },
  ];
  for (const s of summaries) add("reviewSummary", [s as unknown as Json], M.reviewSummary(s));
  for (const ev of ["APPROVE", "COMMENT"] as const) add("reviewText.control", [ev, { approveEmoji: "ok", rejectEmoji: "no", ttlHours: 1.5 }], M.reviewText.control(ev, { approveEmoji: "ok", rejectEmoji: "no", ttlHours: 1.5 }));
  add("reviewText.notPosting", ["차단 사유."], M.reviewText.notPosting("차단 사유."));
  for (const u of [undefined, "https://g/1"]) {
    add("reviewText.alreadyOnGithub", [u ?? null], M.reviewText.alreadyOnGithub(u));
    add("reviewText.sameCommitPosted", [3, u ?? null], M.reviewText.sameCommitPosted(3, u));
    add("reviewText.approved", [u ?? null], M.reviewText.approved(u));
    for (const moved of [undefined, true, false]) add("reviewText.commented", [2, u ?? null, moved ?? null], M.reviewText.commented(2, u, moved));
    for (const posted of [true, false]) for (const page of [undefined, "https://page"]) add("reviewText.sameCommitReviewed", [4, "abc1234", { posted, ...(u ? { url: u } : {}) }, page ?? null], M.reviewText.sameCommitReviewed(4, "abc1234", { posted, url: u }, page));
  }
  add("reviewText.postFailed", [], M.reviewText.postFailed);
  add("reviewText.interruptedTwice", [3], M.reviewText.interruptedTwice(3));
  add("reviewText.failed", [3, "시간 초과."], M.reviewText.failed(3, "시간 초과."));
  add("reviewText.internalError", [], M.reviewText.internalError);
  add("reviewText.expired", [3], M.reviewText.expired(3));
  add("reviewText.rejected", [3], M.reviewText.rejected(3));
  add("reviewText.leakBlocked", [3], M.reviewText.leakBlocked(3));
  add("reviewText.skipped", ["건너뜀."], M.reviewText.skipped("건너뜀."));
}

async function egressVectors(v: ParityContext): Promise<void> {
  const A = await import("../src/answer.ts");
  const G = await import("../src/review-guard.ts");
  // Token-shaped test strings carry FAKE so the public privacy scan (release/privacy-scan.ts) exempts them.
  const tok = ["xoxb", "1234567890", "FAKEabcdef"].join("-");
  const redacts: [string, string[]][] = [[`토큰 ${tok} 끝`, []], ["xapp-1-AAAAAAAAAAAA", []], ["key 0xdeadbeefdeadbeefdeadbeef here deadbeefdeadbeefdeadbeef", ["0xdeadbeefdeadbeefdeadbeef"]], ["short secret", ["secret"]], ["xoxp-short", []]];
  for (const [s, secrets] of redacts) v.add("egress", "redact", { s, secrets }, A.redact(s, secrets));
  const terms: [string, string[]][] = [["My Side Project is cool", ["side project"]], ["ab", ["ab"]], ["Ünïcode TERM", ["ünïcode"]], ["none", []], ["İstanbul", ["i̇stanbul"]], ["x", ["  ", " xx "]]];
  for (const [text, ts] of terms) v.add("egress", "containsPrivateTerm", { text, terms: ts }, A.containsPrivateTerm(text, ts));
  for (const env of [undefined, "", "a, b ,,c", " single "]) {
    if (env === undefined) delete process.env.PRIVATE_TERMS;
    else process.env.PRIVATE_TERMS = env;
    v.add("egress", "privateTerms", { PRIVATE_TERMS: env ?? null }, A.privateTerms());
  }
  delete process.env.PRIVATE_TERMS;
  const eg: [string, string[], string[]][] = [
    ["clean text", [], []],
    ["mentions My Side Project", [], ["my side project"]],
    ["has deadbeefdeadbeefdeadbeef", ["0xdeadbeefdeadbeefdeadbeef"], []],
    ["-----BEGIN EC PRIVATE KEY-----\nFAKE abc", [], []],
    [`a ${tok}`, [], []],
    [`sk-ant-FAKE${"a".repeat(20)}`, [], []],
    [`ghp_FAKE${"A1".repeat(16)}`, [], []],
    [`github_pat_FAKE_${"x_".repeat(16)}`, [], []],
    ["AKIAABCDEFGHIJKLMNOP", [], []],
    ["xAKIAABCDEFGHIJKLMNOP", [], []],
    [`한국어${tok}`, [], []],
    ["sha 0123456789abcdef0123456789abcdef01234567", [], []],
  ];
  for (const [text, secrets, pt] of eg) v.add("egress", "egressProblem", { text, secrets, privateTerms: pt }, G.egressProblem(text, secrets, pt));
}

async function healthVectors(v: ParityContext): Promise<void> {
  const H = await import("../src/health.ts");
  const { z } = await import("zod");
  const { loadConfig } = await import("../src/config.ts");
  let zerr: unknown;
  try {
    z.object({ messages: z.array(z.object({ ts: z.string().regex(/^\d+\.\d+$/) })) }).parse({ messages: [{ ts: "bad" }] });
  } catch (e) {
    zerr = e;
  }
  const errs: [string, string][] = [
    [(zerr as Error).name, (zerr as Error).message],
    ["SyntaxError", "Bad escaped character in JSON at position 12 (line 1 column 13)"],
    ["Error", "JSON 없음"],
    ["Error", "claude timed out after 360s"],
    ["Error", "MCP 호출 실패: …"],
    ["Error", "spawn ETIMEDOUT"],
    ["Error", "killed by sigterm"],
    ["Error", "  [x"],
    ["Error", "boom"],
    ["ZodError", "not bracketed"],
    ["Error", "prefix MCP 호출 실패"],
  ];
  for (const [name, message] of errs) {
    const e = new Error(message);
    e.name = name;
    v.add("health", "classifyError", { name, message }, H.classifyError(e));
  }
  v.add("health", "classifyError", { nonError: "weird" }, H.classifyError("weird"));
  v.add("health", "classifyError", { nonError: "a JSON thing" }, H.classifyError("a JSON thing"));
  const cfg = loadConfig();
  const variants: [string, typeof cfg][] = [
    ["fixture", cfg],
    ["poll+chat", { ...cfg, poll: { daySec: 120, nightSec: 600, dayMaxSec: 240, dayStartHour: 9, dayEndHour: 22 }, knowledge: { ...cfg.knowledge, chatDecisions: { projects: ["~/x"], intervalMin: 45, model: "sonnet" } } }],
    ["chat-empty", { ...cfg, knowledge: { ...cfg.knowledge, chatDecisions: { projects: [], intervalMin: 45, model: "sonnet" } }, review: { ...cfg.review, approvalTtlHours: 1.5, autoApprove: true } }],
  ];
  for (const [name, c] of variants) v.add("health", "healthCfg", { config: name, poll: (c.poll ?? null) as Json, chatDecisions: (c.knowledge.chatDecisions ?? null) as unknown as Json, approvalTtlHours: c.review.approvalTtlHours, autoApprove: c.review.autoApprove }, H.healthCfg(c) as Json);
}

async function stableKeyVectors(v: ParityContext): Promise<void> {
  const { stableKey } = await import("../src/approvals.ts");
  const { actionKey, describeAction } = await import("../src/packs.ts");
  const texts = [
    '{"type":"nobody_FAKE","b":1,"a":2}',
    '{"10":1,"9":2,"b":1,"a":2}',
    '{"a":1,"a":2}',
    '{"😀":1,"":2,"z":3,"Z":4,"é":5,"é":6}',
    '{"type":"t","nested":{"y":[{"b":1,"a":2}],"x":null},"arr":[3,1,2]}',
    '[{"b":1},{"a":2}]',
    '"str"',
    "12.50",
    "null",
    '{"amount":"100000000000000000000","to":"0xABC"}',
    '{"4294967295":1,"4294967294":2,"01":3,"1":4}',
  ];
  for (const text of texts) {
    const val = JSON.parse(text) as unknown;
    v.add("stablekey", "stableKey", { text }, stableKey(val));
    if (val && typeof val === "object" && !Array.isArray(val) && "type" in val) {
      v.add("stablekey", "actionKey", { text }, actionKey(val));
      v.add("stablekey", "describeAction", { text }, describeAction(val as { type: string }));
    }
  }
}

async function voiceShuffleVectors(v: ParityContext): Promise<void> {
  const { voiceSamples } = await import("../src/owner.ts");
  const letters = "abcdefghijklmnopqrstuvwxyz";
  for (const [count, n, seed] of [[10, 10, 1765800000000], [26, 5, 1], [26, 26, 0], [3, 10, 2147483646], [26, 26, -12345.7], [1, 1, 42], [0, 10, 7], [20, 20, 2147483647 * 3 + 5]] as [number, number, number][]) {
    const texts = Array.from({ length: count }, (_, i) => `${letters[i % 26]}${letters[Math.floor(i / 26) % 26]}`);
    const voice = texts.map((text, i) => ({ ts: `1700000000.${String(i).padStart(6, "0")}`, channel: "C0FAKECHAN1", text, link: "" }));
    v.add("voice", "voiceShuffle", { texts, n, seed }, voiceSamples(voice, n, seed, []));
  }
}

// ---------------------------------------------------------------- posted.jsonl world + trigger.ts (Core uses these)

async function postedAndTriggerVectors(v: ParityContext): Promise<void> {
  const Po = await import("../src/posted.ts");
  const Tr = await import("../src/trigger.ts");
  const fps = [
    ":robot_face: *#7 봤는데* 이슈 <https://example.com/pr/7|PR> 3개 <@U0FAKEUSER1> :white_check_mark:",
    "> 🤖 넵 확인해볼게요",
    "넵 `확인`해볼게요!",
    "ΑΣ ΟΔΟΣ Ünïcode é Ǆ",
    "<mailto:a@b.c|메일> <#C1|chan> <!here> :+1: :e-mail: :it's:",
    "각 decomposed 한글",
    `${"가".repeat(100)}`,
    "> > :robot_face:   quoted twice",
    "🤖:robot_face: both",
    "",
    "   ",
    "١٢٣ Arabic digits ⅷ",
  ];
  for (const text of fps) v.add("posted", "fingerprint", { text }, Po.fingerprint(text));
  for (const text of [":robot_face: x", "> :robot_face: *[자동응답]*", "🤖 안녕", "넵 확인해볼게요", ">  *_~:robot_face:", " \n> ~🤖", `${"x".repeat(190)}[자동응답]`, `${"x".repeat(195)}[자동응답]`, "*:robot_face:"])
    v.add("posted", "hasLegacyMarker", { text }, Po.hasLegacyMarker(text));

  // One posted.jsonl world (the module caches it by mtime:size, so it is written once), queried at a fixed now.
  const NOW = v.now;
  const day = 86400_000;
  const entries: Json[] = [
    { at: NOW - 60_000, channel: "C1", ts: "1768446185.000100", fp: Po.fingerprint("#7 봤는데 실질적인 이슈 3개 있어요\n1) 같은 주문이 두 번 저장됨") },
    { at: NOW - 3 * 60_000, channel: "D1", fp: Po.fingerprint("넵 확인해볼게요") },
    { at: NOW - 2 * day, channel: "C7", fp: Po.fingerprint("#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다") },
    { at: NOW - 61 * day, channel: "C9", ts: "1700000000.000001", fp: Po.fingerprint("아주 오래된 글이에요 육십일 넘었어요") },
    { at: NOW - 10 * 60_000, channel: "CX", ts: "1768445645.678000", fp: Po.fingerprint("제가 ✅ 누르면 GitHub에 라인 코멘트로 올라가요 <@U0FAKEOWNER>") },
    { at: NOW - 5_000, channel: "D9", ts: "1768446240.678000", fp: Po.fingerprint("넵 확인해볼게요") },
  ];
  const file = path.join(v.stateDir, "posted.jsonl");
  fs.writeFileSync(file, `${entries.map((e) => JSON.stringify(e)).join("\n")}\n{torn line\n\n`);
  v.add("posted", "world", null, entries);
  const ts = (ms: number) => (ms / 1000).toFixed(6);
  type M = Parameters<typeof Po.isOwnPost>[0];
  const queries: [M, string | undefined][] = [
    [{ text: "아무 글", ts: "1768446185.000100", channel: "C1" }, undefined],
    [{ text: "아무 글", ts: "1768446185.000100" }, undefined],
    [{ text: "#7 봤는데 실질적인 이슈 3개 있어요 1) 같은 주문이 두 번 저장됨", ts: ts(NOW), channel: "C1" }, undefined],
    [{ text: "#7 봤는데 실질적인 이슈 3개 있어요 1) 같은 주문이 두 번 저장됨", ts: ts(NOW), channel: "C2" }, undefined],
    [{ text: "넵 확인해볼게요", ts: ts(NOW), channel: "D1" }, undefined],
    [{ text: "넵 확인해볼게요", ts: ts(NOW - 3 * day), channel: "D1" }, undefined],
    [{ text: "넵 확인해볼게요", channel: "D1" }, undefined],
    [{ text: "아니요 회의는 다음 주에 하는 게 좋겠어요", ts: ts(NOW), channel: "D1" }, undefined],
    [{ text: "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다", ts: ts(NOW), channel: "C7", user: "U0FAKEOWNER" }, "U0FAKEOWNER"],
    [{ text: "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다", ts: ts(NOW), channel: "C7", user: "U0FAKECOLL2" }, "U0FAKEOWNER"],
    [{ text: "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다", ts: ts(NOW + 8 * day), channel: "C7", user: "U0FAKEOWNER" }, "U0FAKEOWNER"],
    [{ text: "#7 봤는데 문제없어 보여요 GitHub에서 승인 드렸습니다", ts: ts(NOW + 6 * day), channel: "C7" }, undefined],
    [{ text: "아주 오래된 글이에요 육십일 넘었어요", ts: "1700000000.000001", channel: "C9" }, undefined],
    [{ text: ":robot_face: 넵", user: "U0FAKEOWNER" }, "U0FAKEOWNER"],
    [{ text: ":robot_face: 넵" }, "U0FAKEOWNER"],
    [{ text: ":robot_face: 넵 확인해볼게요", user: "U0FAKECOLL1" }, "U0FAKEOWNER"],
    [{ text: "회의록 올렸어요", user: "U0FAKECOLL1" }, "U0FAKEOWNER"],
    [{ text: "!!!", ts: ts(NOW), channel: "D1" }, undefined],
    [{ text: "넵 확인해볼게요", ts: "not-a-number", channel: "D1" }, undefined],
  ];
  for (const [m, owner] of queries) v.add("posted", "isOwnPost", { message: m as unknown as Json, ownerId: owner ?? null }, { isOwnPost: Po.isOwnPost(m, owner), isBotPost: Po.isBotPost(m, owner) });

  // trigger.ts against the same world.
  for (const [id, type] of [["D0FAKE123", undefined], ["D12345", undefined], ["C0FAKE123", "im"], ["C0FAKE123", undefined], ["d0fake123", undefined]] as [string, string | undefined][]) v.add("trigger", "isDmChannel", { id, type: type ?? null }, Tr.isDmChannel(id, type));
  for (const text of ["배포 언제 하나요", "이거 어떻게 해요?", "ok", "<@U1> 뭐", "PR 머지됐어요", "가능 할까요", "알려 주세요", "a？", "  ?  ", "왜"]) v.add("trigger", "looksLikeQuestion", { text }, Tr.looksLikeQuestion(text));
  for (const [text, id] of [["<@U0FAKEOWNER> hi", "U0FAKEOWNER"], ["<@U0FAKEOWNER|Alex> hi", "U0FAKEOWNER"], ["<@U0FAKEOWNERX> hi", "U0FAKEOWNER"], ["hi", ""], ["<@U0FAKEOWNER", "U0FAKEOWNER"]] as [string, string][]) v.add("trigger", "mentions", { text, userId: id }, Tr.mentions(text, id));
  const P = { channels: ["CX", "C0FAKECHAN1"], approverUserId: "U0FAKEOWNER", botUserId: "U0FAKEBOT1", questionChannels: ["C0FAKECHAN1"], allowDMs: true, activeThreads: new Set(["C0FAKECHAN1:1768446000.000100"]) };
  type IM = Parameters<typeof Tr.triggerReason>[0];
  const msgs: IM[] = [
    { channel: "CX", user: "U0FAKEOWNER", text: "제가 ✅ 누르면 GitHub에 라인 코멘트로 올라가요 <@U0FAKEOWNER>", ts: "1768445645.678000" },
    { channel: "CX", user: "U0FAKEOWNER", text: "<@U0FAKEOWNER> 이거 봐줘", ts: ts(NOW) },
    { channel: "CX", user: "U0FAKECOLL1", text: "<@U0FAKEBOT1> 이거", ts: ts(NOW) },
    { channel: "CZ", user: "U0FAKECOLL1", text: "<@U0FAKEOWNER> 밖", ts: ts(NOW) },
    { channel: "C0FAKECHAN1", user: "U0FAKECOLL1", text: "배포 언제 하나요", ts: ts(NOW) },
    { channel: "C0FAKECHAN1", user: "U0FAKECOLL1", text: "배포 언제 하나요", ts: ts(NOW), threadTs: "1768446000.000100" },
    { channel: "C0FAKECHAN1", user: "U0FAKECOLL1", text: "그냥 답글", ts: ts(NOW), threadTs: "1768446000.000100" },
    { channel: "C0FAKECHAN1", user: "U0FAKECOLL1", text: "다른 스레드 질문인가요", ts: ts(NOW), threadTs: "1768446111.000100" },
    { channel: "D0FAKEDM1", user: "U0FAKECOLL1", text: "안녕하세요 질문이요", ts: ts(NOW), channelType: "im" },
    { channel: "D0FAKEDM1", user: "U0FAKECOLL1", text: "<@U1> ", ts: ts(NOW) },
    { channel: "D0FAKEDM1", user: "U0FAKEOWNER", text: "<@U0FAKEOWNER> 내 DM", ts: ts(NOW) },
    { channel: "G0FAKEMP1", user: "U0FAKECOLL1", text: "<@U0FAKEOWNER> 그룹", ts: ts(NOW), channelType: "mpim" },
    { channel: "CX", user: "U0FAKECOLL1", text: "<@U0FAKEOWNER> 봇", ts: ts(NOW), botId: "B1" },
    { channel: "CX", user: "U0FAKECOLL1", text: "<@U0FAKEOWNER> 수정", ts: ts(NOW), subtype: "message_changed" },
    { channel: "CX", user: "U0FAKECOLL1", text: "<@U0FAKEOWNER> 파일", ts: ts(NOW), subtype: "file_share" },
    { channel: "CX", text: "<@U0FAKEOWNER> 사용자 없음", ts: ts(NOW) },
    { channel: "CX", user: "U0FAKECOLL1", text: ":robot_face: <@U0FAKEOWNER> 남의 봇", ts: ts(NOW) },
  ];
  for (const m of msgs) v.add("trigger", "triggerReason", { message: m as unknown as Json, policy: { ...P, activeThreads: [...P.activeThreads] } }, Tr.triggerReason(m, P));
  const conv = [
    { ts: "1768446100.000000", user: "U0FAKECOLL1", text: "질문", channel: "D9" },
    { ts: "1768446240.678000", user: "U0FAKEOWNER", text: "넵 확인해볼게요", channel: "D9" },
  ];
  v.add("trigger", "ownerAnsweredAfter", { conv, messageTs: "1768446100.000000", ownerId: "U0FAKEOWNER" }, Tr.ownerAnsweredAfter(conv, "1768446100.000000", "U0FAKEOWNER"));
  const conv2 = [...conv, { ts: "1768446300.000000", user: "U0FAKEOWNER", text: "넵 오늘 오후에 정리해서 올릴게요", channel: "D9" }];
  v.add("trigger", "ownerAnsweredAfter", { conv: conv2, messageTs: "1768446100.000000", ownerId: "U0FAKEOWNER" }, Tr.ownerAnsweredAfter(conv2, "1768446100.000000", "U0FAKEOWNER"));
  v.add("trigger", "ownerAnsweredAfter", { conv: conv2, messageTs: "1768446400.000000", ownerId: "U0FAKEOWNER" }, Tr.ownerAnsweredAfter(conv2, "1768446400.000000", "U0FAKEOWNER"));
  type TR = Parameters<typeof Tr.threadReason>[0];
  const trs: TR[] = [
    { authorIsOwner: false, text: "질문", ts: ts(NOW), channel: "C1", ownerInThread: true, botActiveInThread: false, previousIsBot: false },
    { authorIsOwner: false, text: "질문", ts: ts(NOW), channel: "C1", ownerInThread: false, botActiveInThread: true, previousIsBot: true },
    { authorIsOwner: false, text: ":robot_face: 인용", ts: ts(NOW), channel: "C1", ownerInThread: true, botActiveInThread: false, previousIsBot: false },
    { authorIsOwner: true, text: "제 답이에요", ts: ts(NOW), channel: "C1", ownerInThread: true, botActiveInThread: true, previousIsBot: true },
    { authorIsOwner: true, text: "제 답이에요", ts: ts(NOW), channel: "C1", ownerInThread: true, botActiveInThread: true, previousIsBot: false },
    { authorIsOwner: true, text: "아무 글", ts: "1768446185.000100", channel: "C1", ownerInThread: true, botActiveInThread: true, previousIsBot: true },
  ];
  for (const o of trs) v.add("trigger", "threadReason", o as unknown as Json, Tr.threadReason(o));

  // rememberPost appends to the world (last: it changes what isOwnPost sees).
  for (const [channel, t, text] of [["C1", "1768446245.000100", "새 글"], ["D2", undefined, "ts 없는 글 <@U1>"]] as [string, string | undefined, string][]) {
    Po.rememberPost(channel, t, text);
    const last = fs.readFileSync(file, "utf8").trimEnd().split("\n").at(-1) ?? "";
    v.add("posted", "rememberPost", { channel, ts: t ?? null, text }, last);
  }
}

async function outboxVectors(v: ParityContext): Promise<void> {
  const O = await import("../src/outbox.ts");
  const file = path.join(v.stateDir, "outbox.json");
  const NOW = v.now;
  const e = (channel: string, threadTs: string, text: string, createdAt: number, used = false) => ({ channel, threadTs, sha: O.digest(text), createdAt, used });
  const lists: (Json | string | undefined)[] = [
    undefined,
    "{broken",
    [],
    [e("C1", "1.1", "old", NOW - 31 * 60_000), e("C1", "1.1", "used", NOW - 60_000, true), e("C1", "1.1", "keep", NOW - 29 * 60_000)],
    Array.from({ length: 205 }, (_, i) => e("C2", "2.2", `t${i}`, NOW - 1000 + i)),
  ];
  const write = (before: Json | string | undefined) => {
    if (before === undefined) fs.rmSync(file, { force: true });
    else fs.writeFileSync(file, typeof before === "string" ? before : JSON.stringify(before, null, 2));
  };
  const read = () => (fs.existsSync(file) ? fs.readFileSync(file, "utf8") : null);
  for (const before of lists) {
    for (const [channel, threadTs, text] of [["C1", "1.1", "  넵 확인해볼게요 \n"], ["D1", "", "top"]]) {
      write(before);
      O.enqueue(channel, threadTs, text);
      v.add("outbox", "enqueue", { before: before ?? null, now: NOW, channel, threadTs, text }, { file: read() });
    }
  }
  const consumes: [string, string | null, string][] = [["C1", "1.1", "keep"], ["C1", "1.1", " keep "], ["C1", "1.1", "old"], ["C1", "1.1", "used"], ["C1", "1.2", "keep"], ["C1", null, "keep"], ["D1", "", "top"]];
  for (const before of lists.slice(1, 4)) {
    for (const [channel, threadTs, text] of consumes) {
      write(before);
      const verdict = O.consume(channel, threadTs ?? undefined, text);
      v.add("outbox", "consume", { before: before ?? null, now: NOW, channel, threadTs, text }, { verdict, file: read() });
    }
  }
  write([e("D1", "", "top", NOW - 1000)]);
  for (const [channel, threadTs, text] of [["D1", "", "top"], ["D1", "", "top"]]) {
    const verdict = O.consume(channel, threadTs, text);
    v.add("outbox", "consumeTwice", { channel, threadTs, text }, { verdict, file: read() });
  }
}

// ---------------------------------------------------------------- SEAMS: child envs, hook settings, paths, local time

/** Runs `f` with process.env replaced by exactly `env` (restored after). */
function withEnv<T>(env: Record<string, string>, f: () => T): T {
  const saved = { ...process.env };
  for (const k of Object.keys(process.env)) delete process.env[k];
  Object.assign(process.env, env);
  try {
    return f();
  } finally {
    for (const k of Object.keys(process.env)) delete process.env[k];
    Object.assign(process.env, saved);
  }
}

/** {state} {data} {code} → this run's dirs (inputs never carry absolute paths). */
function materialize(v: ParityContext, s: string): string {
  return s.split("{state}").join(v.stateDir).split("{data}").join(v.dataRoot).split("{code}").join(v.codeRoot);
}

/** An env as sorted [key, value] pairs (order is irrelevant to a child), dirs normalised. */
function envPairs(v: ParityContext, e: NodeJS.ProcessEnv): Json {
  return Object.keys(e)
    .filter((k) => e[k] !== undefined)
    .sort()
    .map((k) => [k, v.normalizeArgv([String(e[k])])[0]]);
}

async function childEnvVectors(v: ParityContext): Promise<void> {
  const { sandboxEnv } = await import("../src/claude.ts");
  const { connectorEnv } = await import("../src/connector-env.ts");
  // Token-shaped values carry FAKE (the public privacy scan exempts only those).
  const full: Record<string, string> = {
    PATH: "/usr/bin:/bin",
    HOME: "/home/fake",
    LANG: "ko_KR.UTF-8",
    ANTHROPIC_API_KEY: "sk-ant-api03-FAKE",
    CLAUDE_CODE_OAUTH_TOKEN: "sk-ant-oat01-FAKE",
    ANTHROPIC_AUTH_TOKEN: "FAKE-auth",
    ANTHROPIC_BASE_URL: "https://proxy.example.invalid",
    SLACK_USER_TOKEN: "xoxp-FAKE",
    SLACKME_DATA_ROOT: "/data/fake",
    SIGNER_KEY_FILE: "/keys/FAKE.key",
    PRIVATE_TERMS: "a,b",
    PRIVATE_TERMSX: "stripped too: the prefix matches",
    X_SLACK_THING: "kept",
    GITHUB_TOKEN: "ghp_FAKE",
  };
  for (const env of [full, {}, { LANG: "", CLAUDE_CODE_OAUTH_TOKEN: "" }, { PATH: "/opt/bin", ANTHROPIC_BASE_URL: "" }])
    v.add("childenv", "sandboxEnv", { env }, withEnv(env, () => envPairs(v, sandboxEnv())));
  const cases: [Record<string, string>, Record<string, string>][] = [[full, {}], [full, { DOCS_EXPECT_FILE: "{state}/docs-expect.json" }], [{}, { PATH: "/x" }], [{ SLACK_: "x", SLACK: "y" }, {}]];
  for (const [env, extra] of cases) {
    const real = Object.fromEntries(Object.entries(extra).map(([k, x]) => [k, materialize(v, x)]));
    v.add("childenv", "connectorEnv", { env, extra, stripEnv: [] }, withEnv(env, () => envPairs(v, connectorEnv(real))));
  }
}

/** One hook entry as the TS call sites write it (and as HookCommand.settingsJSON must). */
interface HookSpecJson {
  event: string;
  matcher: string;
  sub: "send" | "docs" | "site" | "site-result" | "review-bash";
  args: string[];
  timeout: number;
  onFailure: string | null;
}

async function hookVectors(v: ParityContext): Promise<void> {
  const { guardHook, HOOKS, nodeScript, shq } = await import("../src/hookcmd.ts");
  const { codeReviewArgs } = await import("../src/review.ts");
  const { loadConfig } = await import("../src/config.ts");
  const script = { send: HOOKS.send, docs: HOOKS.docs, site: HOOKS.site, "site-result": HOOKS.siteResult, "review-bash": HOOKS.reviewBash };
  const settingsOf = (args: string[]) => v.normalizeArgv(["--settings", args[args.indexOf("--settings") + 1]])[1];
  const guard = (event: string, matcher: string, sub: HookSpecJson["sub"], args: string[] = []): HookSpecJson => ({ event, matcher, sub, args, timeout: 120, onFailure: "block" });
  const EXPECT = "{state}/site-expect.json";
  const RESULT = "{state}/site-publish-result.json";
  const siteSpecs: HookSpecJson[] = [
    guard("PreToolUse", "mcp__claude-artifacts__.*", "site", [EXPECT]),
    { event: "PostToolUse", matcher: "mcp__claude-artifacts__publish_files", sub: "site-result", args: [RESULT], timeout: 30, onFailure: null },
  ];
  // The settings each TS call site builds, written exactly as in its source (mcpfetch.ts, poster.ts, docs.ts,
  // site-publish.ts) or taken from the exported builder (review.ts codeReviewArgs).
  const sites: [string, unknown, HookSpecJson[]][] = [
    ["mcpfetch.ts", { hooks: { PreToolUse: [{ matcher: "mcp__claude_ai_Slack__.*", hooks: [guardHook(HOOKS.send)] }] } }, [guard("PreToolUse", "mcp__claude_ai_Slack__.*", "send")]],
    ["poster.ts", { hooks: { PreToolUse: [{ matcher: "mcp__claude_ai_Slack__.*", hooks: [guardHook(HOOKS.send)] }] } }, [guard("PreToolUse", "mcp__claude_ai_Slack__.*", "send")]],
    ["docs.ts", { hooks: { PreToolUse: [{ matcher: "mcp__claude_ai_Claude_Docs__.*", hooks: [guardHook(HOOKS.docs)] }] } }, [guard("PreToolUse", "mcp__claude_ai_Claude_Docs__.*", "docs")]],
    [
      "site-publish.ts",
      {
        hooks: {
          PreToolUse: [{ matcher: "mcp__claude-artifacts__.*", hooks: [guardHook(HOOKS.site, [materialize(v, EXPECT)])] }],
          PostToolUse: [{ matcher: "mcp__claude-artifacts__publish_files", hooks: [{ type: "command", command: nodeScript(HOOKS.siteResult, [materialize(v, RESULT)]), timeout: 30 }] }],
        },
      },
      siteSpecs,
    ],
  ];
  for (const [site, settings, specs] of sites) v.add("hooks", "settings", { site, specs: specs as unknown as Json }, settingsOf(["--settings", JSON.stringify(settings)]));
  const cfg = loadConfig();
  v.add("hooks", "settings", { site: "review.ts codeReviewArgs", specs: [guard("PreToolUse", "Bash", "review-bash")] as unknown as Json }, settingsOf(codeReviewArgs(cfg, "/code-review high review/pr-7-a1b2c3d4")));

  const quoted = ["", "plain", "a'b", "it's 'quoted'", "with space/한국어 x", "'".repeat(3), "a\\b $HOME `x`"];
  for (const s of quoted) v.add("hooks", "shq", { s }, shq(s));

  // TS and Swift normalise the same logical argv equally (each side builds its own hook commands and dirs).
  const argvCases: [string[], HookSpecJson[]][] = [
    [["-p", "x", "--settings", "{settings}", "--add-dir", "{state}/mcp", "{data}/workspace", "{code}/vendor/pr-tour", "plain"], [guard("PreToolUse", "Bash", "review-bash")]],
    [["--settings", "{settings}", "--cwd={data}/review/jobs/{state}"], siteSpecs],
    [["--settings", "not json {state}", "x"], []],
  ];
  for (const [argv, specs] of argvCases) {
    const hooks: Record<string, unknown[]> = {};
    for (const sp of specs) {
      const args = sp.args.map((a) => materialize(v, a));
      const entry = sp.onFailure === "block" ? guardHook(script[sp.sub], args) : { type: "command", command: nodeScript(script[sp.sub], args), timeout: sp.timeout };
      (hooks[sp.event] ??= []).push({ ...(sp.matcher ? { matcher: sp.matcher } : {}), hooks: [entry] });
    }
    const real = argv.map((a) => (a === "{settings}" ? JSON.stringify({ hooks }) : materialize(v, a)));
    v.add("hooks", "normalizeArgv", { argv, specs: specs as unknown as Json }, v.normalizeArgv(real));
  }
}

async function kitPathVectors(v: ParityContext): Promise<void> {
  const { siteAnchor } = await import("../src/site.ts");
  const { workProject } = await import("../src/chat-decisions.ts");
  const { cloneDir } = await import("../src/review-tour.ts");
  const anchors: [string, number][] = [["example-org/Example_Repo", 7], ["a/b.c-d", 0], ["noslash", 12], ["o/---x---", 3], ["o/한국어", 4], ["o/", 5], ["a/b/c", 6], ["ORG/My  Repo!!", 99]];
  for (const [repo, n] of anchors) v.add("kitpaths", "siteAnchor", { repo, number: n }, siteAnchor(repo, n));
  // "~" roots expand with the run's HOME (…/home-public), as TS does with os.homedir(); {home} stands for it.
  const home = os.homedir();
  const wp: [string, string[], string][] = [
    ["{home}/work/app/src", ["~/work/app"], "{home}"],
    ["{home}/work/app", ["~/work/app/"], "{home}"],
    ["{home}/work/app-2", ["~/work/app"], "{home}"],
    ["{home}/a/b/c", ["~/a", "~/a/b"], "{home}"],
    ["{home}/work/app/../app/x", ["~/work/app"], "{home}"],
    ["{home}", ["~/"], "{home}"],
    ["/srv/code/x", ["/srv/code"], "/home/fake"],
    ["/srv/code", ["/srv/code"], "/srv/code"],
    ["/srv/other", ["/srv/code", "/nope"], "/home/fake"],
    ["{home}/x", [], "{home}"],
  ];
  for (const [cwd, roots, h] of wp) {
    const sub = (s: string) => s.split("{home}").join(home);
    v.add("kitpaths", "workProject", { cwd, roots, home: h }, workProject(sub(cwd), roots, sub(h)));
  }
  for (const repo of ["o/r", "noslash", "a/b/c", "Org/Repo.Name"]) v.add("kitpaths", "cloneDir", { repo }, v.normalizeArgv([cloneDir(repo)])[0]);
}

/** JS local-time getters (getFullYear, getMonth()+1, getDate, getHours, getMinutes) under several TZs. */
function localTimeVectors(v: ParityContext): void {
  const ms = [
    FIXED_NOW, 0, -1, 1772409600000, Date.UTC(2026, 2, 8, 9, 59), Date.UTC(2026, 2, 8, 10, 0), Date.UTC(2026, 10, 1, 8, 59, 59),
    Date.UTC(2026, 10, 1, 9, 0), Date.UTC(2026, 3, 4, 14, 30), Date.UTC(2026, 3, 4, 15, 30), 1700000000000, Date.UTC(1999, 11, 31, 23, 59, 59),
  ];
  try {
    for (const tz of ["UTC", "Asia/Seoul", "America/Los_Angeles", "Australia/Lord_Howe", "Asia/Kolkata", "America/St_Johns"]) {
      process.env.TZ = tz;
      for (const t of ms) {
        const d = new Date(t);
        v.add("date", "localParts", { ms: t, tz }, [d.getFullYear(), d.getMonth() + 1, d.getDate(), d.getHours(), d.getMinutes()]);
      }
    }
  } finally {
    process.env.TZ = "UTC";
  }
}

// ---------------------------------------------------------------- main

const args = process.argv.slice(2);
const emitAt = args.indexOf("--emit");
if (emitAt >= 0) {
  const mode = args[emitAt + 1];
  const out = args[args.indexOf("--out") + 1];
  if (mode !== "public" || !out) throw new Error("usage: --emit public --out <dir>");
  await emit(mode, out);
} else {
  process.exitCode = orchestrate(args.includes("--check"));
}
