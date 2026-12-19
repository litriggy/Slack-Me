/**
 * Shared by scripts/parity/knowledge-*.ts (agent D). Not a parity section itself (no default export).
 *
 * The knowledge modules call claude, git and gh and write files, so their vectors drive the REAL TS functions in the
 * scratch data root of the parity run: recording stubs first on PATH (claude records argv + stdin and prints a canned
 * result; git/gh record argv and print canned output), `new Date()` pinned to the run's fixed Date.now(), and every file
 * a section touches saved and put back afterwards. Outputs carry no absolute path: {home} {data} {state} stand for the
 * run's HOME, SLACKME_DATA_ROOT and SLACKME_TEST_STATE_DIR (the Swift tests materialise the same placeholders).
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";

/** One recorded call of a stub CLI. */
export interface StubCall {
  argv: string[];
  stdin: string;
}

/** Recording stubs in a temp dir, first on PATH while `use` runs. */
export class Stubs {
  readonly dir = fs.mkdtempSync(path.join(os.tmpdir(), "slackme-parity-d-"));

  /** `claude`: records argv and stdin, prints reply.<n> (else `reply`): a `claude -p --output-format json` line. */
  claude(): void {
    this.write("claude", true);
  }

  /** A CLI that records argv (no stdin: execFile leaves it open) and runs `body` (sh; $d is its record dir). */
  cli(name: string, body: string): void {
    this.write(name, false, body);
  }

  recDir(name: string): string {
    return path.join(this.dir, `${name}.rec`);
  }

  private write(name: string, stdin: boolean, body?: string): void {
    fs.mkdirSync(this.recDir(name), { recursive: true });
    const lines = [
      "#!/bin/sh",
      `d='${this.recDir(name)}'`,
      'n=$(cat "$d/n" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "$d/n"',
      `printf '%s\\0' "$@" > "$d/argv.$n"`,
      stdin ? 'cat > "$d/stdin.$n"' : ":",
      body ?? 'if [ -f "$d/reply.$n" ]; then cat "$d/reply.$n"; else cat "$d/reply" 2>/dev/null; fi',
    ];
    fs.writeFileSync(path.join(this.dir, name), `${lines.join("\n")}\n`, { mode: 0o755 });
  }

  /** The next calls' replies (1-based, in order); the last one also answers any later call. */
  replies(name: string, texts: string[]): void {
    const d = this.recDir(name);
    for (const f of fs.readdirSync(d)) if (f.startsWith("reply")) fs.rmSync(path.join(d, f));
    texts.forEach((t, i) => fs.writeFileSync(path.join(d, `reply.${i + 1}`), t));
    if (texts.length) fs.writeFileSync(path.join(d, "reply"), texts[texts.length - 1]);
  }

  /** Writes a file the stub's `body` reads ($d/<file>). */
  file(name: string, file: string, text: string): void {
    fs.writeFileSync(path.join(this.recDir(name), file), text);
  }

  /** The calls so far (then forgotten). */
  take(name: string): StubCall[] {
    const d = this.recDir(name);
    const n = fs.existsSync(path.join(d, "n")) ? Number(fs.readFileSync(path.join(d, "n"), "utf8").trim()) : 0;
    const out: StubCall[] = [];
    for (let i = 1; i <= n; i++) {
      const argv = fs.readFileSync(path.join(d, `argv.${i}`), "utf8").split("\0").slice(0, -1);
      const sf = path.join(d, `stdin.${i}`);
      out.push({ argv, stdin: fs.existsSync(sf) ? fs.readFileSync(sf, "utf8") : "" });
      fs.rmSync(path.join(d, `argv.${i}`));
      if (fs.existsSync(sf)) fs.rmSync(sf);
    }
    fs.rmSync(path.join(d, "n"), { force: true });
    return out;
  }

  async use<T>(f: () => Promise<T>): Promise<T> {
    const old = process.env.PATH;
    process.env.PATH = `${this.dir}:${old ?? ""}`;
    try {
      return await f();
    } finally {
      process.env.PATH = old;
    }
  }

  remove(): void {
    fs.rmSync(this.dir, { recursive: true, force: true });
  }
}

/** A `claude -p --output-format json` result line. */
export const result = (text: string): string =>
  `${JSON.stringify({ type: "result", subtype: "success", is_error: false, result: text, total_cost_usd: 0.01, duration_ms: 1000 })}\n`;

/** The value after `name` in argv, or null. */
export const flag = (argv: string[], name: string): string | null => {
  const i = argv.indexOf(name);
  return i >= 0 && i + 1 < argv.length ? argv[i + 1] : null;
};

/** What a text run got: the prompt (stdin), the system prompt and the model. */
export const textCall = (c: StubCall): Json => ({ prompt: c.stdin, system: flag(c.argv, "--append-system-prompt"), model: flag(c.argv, "--model") });

/** Runs `f` with a no-argument `new Date()` at Date.now() (V8's own constructor ignores a patched Date.now). */
export async function fixedDate<T>(f: () => Promise<T>): Promise<T> {
  const Real = Date;
  class Fixed extends Real {
    constructor(...a: unknown[]) {
      if (a.length === 0) super(Real.now());
      else super(a[0] as string | number);
    }
  }
  globalThis.Date = Fixed as unknown as DateConstructor;
  try {
    return await f();
  } finally {
    globalThis.Date = Real;
  }
}

/** Saves files and directories (absent ones too) and puts them back exactly. */
export class Restore {
  private saved: [string, Map<string, Buffer> | Buffer | null][] = [];

  save(...paths: string[]): void {
    for (const p of paths) {
      if (!fs.existsSync(p)) this.saved.push([p, null]);
      else if (fs.statSync(p).isDirectory()) this.saved.push([p, readTree(p)]);
      else this.saved.push([p, fs.readFileSync(p)]);
    }
  }

  restore(): void {
    for (const [p, v] of this.saved.reverse()) {
      fs.rmSync(p, { recursive: true, force: true });
      if (v === null) continue;
      if (Buffer.isBuffer(v)) fs.writeFileSync(p, v);
      else for (const [rel, b] of v) fs.mkdirSync(path.dirname(path.join(p, rel)), { recursive: true }), fs.writeFileSync(path.join(p, rel), b);
      if (!Buffer.isBuffer(v)) fs.mkdirSync(p, { recursive: true });
    }
    this.saved = [];
  }
}

/** Every file under `dir`, relative path → bytes, sorted. */
export function readTree(dir: string, rel = ""): Map<string, Buffer> {
  const out = new Map<string, Buffer>();
  if (!fs.existsSync(dir)) return out;
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const r = rel ? `${rel}/${e.name}` : e.name;
    if (e.isDirectory()) for (const [k, b] of readTree(path.join(dir, e.name), r)) out.set(k, b);
    else out.set(r, fs.readFileSync(path.join(dir, e.name)));
  }
  return new Map([...out].sort(([a], [b]) => (a < b ? -1 : 1)));
}

/** A tree as {relative path: text}. */
export const treeJson = (dir: string): Json => Object.fromEntries([...readTree(dir)].map(([k, b]) => [k, b.toString("utf8")]));

/** A file's text, or null. */
export const textOrNull = (f: string): string | null => (fs.existsSync(f) ? fs.readFileSync(f, "utf8") : null);

/** {home} {data} {state} → this run's directories (inputs), and back (outputs). */
export function placeholders(v: ParityContext): { put: (s: string) => string; strip: <T extends Json>(j: T) => T } {
  const pairs: [string, string][] = [
    ["{state}", v.stateDir],
    ["{data}", v.dataRoot],
    ["{home}", os.homedir()],
  ];
  const put = (s: string) => pairs.reduce((x, [k, dir]) => x.split(k).join(dir), s);
  const stripStr = (s: string) => pairs.reduce((x, [k, dir]) => x.split(dir).join(k), s);
  const walk = (j: Json): Json =>
    typeof j === "string" ? stripStr(j) : Array.isArray(j) ? j.map(walk) : j && typeof j === "object" ? Object.fromEntries(Object.entries(j).map(([k, x]) => [stripStr(k), walk(x)])) : j;
  return { put, strip: <T extends Json>(j: T) => walk(j) as T };
}

/** Sets PRIVATE_TERMS for `f` and puts the old value back. */
export async function withTerms<T>(terms: string[], f: () => Promise<T>): Promise<T> {
  const old = process.env.PRIVATE_TERMS;
  process.env.PRIVATE_TERMS = terms.join(",");
  try {
    return await f();
  } finally {
    if (old === undefined) delete process.env.PRIVATE_TERMS;
    else process.env.PRIVATE_TERMS = old;
  }
}
