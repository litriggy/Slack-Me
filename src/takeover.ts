/**
 * The single-instance takeover poll.ts runs before anything else. Two pollers sharing one state/ would double-answer
 * and could race on approvals, so a new bot stops the bot state/poll.pid names, then records itself — but only a process
 * that is PROVABLY a bot for OUR data root (wave 2; the Swift bot's TakeOver decides the same way). A copied data root
 * (e.g. a side-by-side shadow run) carries the live bot's poll.pid: stopping that pid would stop the live bot.
 *   a TS bot     the kernel runs node and an argument ends in src/poll.ts; its data root is SLACKME_DATA_ROOT from its
 *                environment, else its working directory (the app and `npm start` run it in its checkout, which config.ts
 *                then uses as the data root)
 *   a Swift bot  the kernel runs slackme-bot and it runs `run` (or no command); its data root is its --data-root argument
 *                (which wins in slackme-bot too), else SLACKME_DATA_ROOT from its environment
 * Relative paths resolve against its working directory; both roots are compared as real paths.
 *   same root       → SIGTERM, up to 5 s, then SIGKILL — each only while the pid still shows the process inspected
 *   another root    → left running, logged; we record our pid and start
 *   undeterminable  → left running, logged; we do NOT start (poll.ts exits 1) and the pid file stays as it was: two
 *                     pollers on one state dir is the worse failure
 * Anything else — no pid file, a pid that is gone, another user's process, a process that is not a bot — is left alone
 * without a word, as before.
 *
 * Read with /bin/ps and /usr/sbin/lsof (absolute: the bot's PATH may lack /bin and /usr/sbin), same user only. ps joins
 * argv, and `ps eww` the environment, with plain spaces: a value is tried at every place it could end, and it counts
 * only when exactly one reading names an existing folder; anything else is undeterminable.
 */
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

/** What ps and lsof show of a process. */
export interface ProcInfo {
  uid: number;
  /** The executable the kernel runs (lsof txt, a real path); undefined: not readable. */
  exe?: string;
  /** argv[0] as ps shows it (comm). */
  argv0: string;
  /** argv joined by spaces (ps command). */
  command: string;
  /** The environment as `ps eww` appends it to the command (" NAME=value NAME=value…"); "" when not readable. */
  env: string;
  /** The working directory (lsof cwd, a real path); undefined: not readable. */
  cwd?: string;
  /** Start time and command line: the same process while this stays the same. */
  fingerprint: string;
}

export type BotKind = "poll.ts" | "slackme-bot";
/** A bot and its data root (a real path), or why its data root cannot be told. */
export type Bot = { kind: BotKind; root: string } | { kind: BotKind; unknown: string };

export interface Outcome {
  /** The other pid the file named (absent: no file, not a pid, or ours). */
  previous?: number;
  /** It was a bot for our data root and it was stopped. */
  stopped: boolean;
  /** A bot left running, and why. */
  leftAlone?: string;
  /** Do not start: the pid file names a bot whose data root could not be told (the file is left as it was). */
  refuse: boolean;
}

const run = (file: string, args: string[]): string | null => {
  try {
    return execFileSync(file, args, { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
  } catch {
    return null; // ps exits 1 for a pid that is gone
  }
};
const firstLine = (s: string | null): string | null => (s === null ? null : s.replace(/\n$/, ""));

/** `ps -o lstart=,command=`: null when the pid is gone. */
export function fingerprint(pid: number): string | null {
  const s = firstLine(run("/bin/ps", ["-ww", "-o", "lstart=,command=", "-p", String(pid)]));
  return s ? s : null;
}

/** ps and lsof's view of a pid (null: gone, or it kept changing while read). */
export function readProc(pid: number): ProcInfo | null {
  const p = String(pid);
  for (let attempt = 0; attempt < 3; attempt++) {
    const before = fingerprint(pid);
    if (before === null) return null;
    const uid = Number(run("/bin/ps", ["-o", "uid=", "-p", p])?.trim() ?? NaN);
    const argv0 = firstLine(run("/bin/ps", ["-ww", "-o", "comm=", "-p", p])) ?? "";
    const command = firstLine(run("/bin/ps", ["-ww", "-o", "command=", "-p", p])) ?? "";
    const withEnv = firstLine(run("/bin/ps", ["eww", "-o", "command=", "-p", p])) ?? "";
    // -Fn: an "f<fd>" line, then its "n<name>"; the first txt is the executable.
    let fd = "";
    let cwd: string | undefined;
    let exe: string | undefined;
    for (const line of (run("/usr/sbin/lsof", ["-a", "-p", p, "-d", "cwd,txt", "-Fn"]) ?? "").split("\n")) {
      if (line.startsWith("f")) fd = line.slice(1);
      else if (line.startsWith("n") && fd === "cwd") cwd ??= line.slice(1);
      else if (line.startsWith("n") && fd === "txt") exe ??= line.slice(1);
    }
    if (fingerprint(pid) !== before) continue; // it changed while being read: read it again
    const env = command && withEnv.startsWith(command) ? withEnv.slice(command.length) : "";
    return { uid, exe, argv0, command, env, cwd, fingerprint: before };
  }
  return null;
}

/** An existing folder's real path. */
function realDir(p: string | undefined): string | undefined {
  if (!p) return undefined;
  try {
    return fs.statSync(p).isDirectory() ? fs.realpathSync.native(p) : undefined;
  } catch {
    return undefined;
  }
}

const resolveIn = (value: string, cwd: string | undefined): string | undefined =>
  path.isAbsolute(value) ? value : cwd ? path.resolve(cwd, value) : undefined;

/** The distinct folders the readings name (each reading: a value, and what follows it). */
function folders<T>(readings: { value: string; extra: T }[], cwd: string | undefined): { root: string; extra: T }[] {
  const out: { root: string; extra: T }[] = [];
  for (const r of readings) {
    if (!r.value) continue; // an empty value names no folder (and must not resolve to the working directory)
    const root = realDir(resolveIn(r.value, cwd));
    if (root && !out.some((o) => o.root === root && o.extra === r.extra)) out.push({ root, extra: r.extra });
  }
  return out;
}

/**
 * SLACKME_DATA_ROOT from `ps eww`'s " A=1 B=two words SLACKME_DATA_ROOT=/x y C=3": the value ends before some later
 * " NAME=" or at the end. null: readable and not set (or set empty, which both bots treat as unset).
 */
function envRoot(kind: BotKind, p: ProcInfo): Bot | null {
  if (!p.env.startsWith(" ")) return { kind, unknown: "환경 변수를 읽을 수 없음" };
  const key = " SLACKME_DATA_ROOT=";
  const at = p.env.indexOf(key);
  if (at < 0) return null;
  if (p.env.indexOf(key, at + 1) >= 0) return { kind, unknown: "SLACKME_DATA_ROOT를 확실히 읽을 수 없음" };
  const rest = p.env.slice(at + key.length);
  const ends = [...rest.matchAll(/ (?=[^ =]+=)/g)].map((m) => m.index).concat(rest.length);
  if (ends[0] === 0) return null;
  const found = folders(ends.map((e) => ({ value: rest.slice(0, e), extra: "" })), p.cwd);
  if (found.length === 1) return { kind, root: found[0].root };
  return { kind, unknown: found.length ? "SLACKME_DATA_ROOT를 확실히 읽을 수 없음" : "SLACKME_DATA_ROOT의 폴더를 찾을 수 없음" };
}

const FLAG = /(^| )--data-root(=| |$)/;

/** slackme-bot: a poller only with no command or `run`; its root from --data-root, else the environment. */
function swiftBot(args: string, p: ProcInfo): Bot | null {
  const kind = "slackme-bot";
  const m = FLAG.exec(args);
  if (!m) {
    if ((args.split(" ").find(Boolean) ?? "run") !== "run") return null; // ask, doctor, pack…: a one-off command
    return envRoot(kind, p) ?? { kind, unknown: "데이터 폴더가 지정되지 않음" };
  }
  const head = args.slice(0, m.index).split(" ").filter(Boolean);
  if (head.length && head[0] !== "run") return null; // a one-off command, whatever its --data-root
  const tail = args.slice(m.index + m[0].length);
  if (!tail || FLAG.test(tail)) return { kind, unknown: "--data-root를 읽을 수 없음" }; // slackme-bot refuses these
  // Every place the value could end; the command is the first word before the option, else the first one after it.
  const ends = [...tail.matchAll(/ /g)].map((x) => x.index).concat(tail.length);
  const readings = ends.map((e) => ({ value: tail.slice(0, e), extra: head[0] ?? tail.slice(e + 1).split(" ").find(Boolean) ?? "run" }));
  const found = folders(readings, p.cwd);
  if (found.length > 1) return { kind, unknown: "--data-root를 확실히 읽을 수 없음" };
  if (!found.length) return { kind, unknown: "--data-root의 폴더를 찾을 수 없음" };
  return found[0].extra === "run" ? { kind, root: found[0].root } : null;
}

/**
 * node running …src/poll.ts: its root from the environment, else its working directory. Without the variable config.ts
 * uses the code root (the folder above src/), so when the script's path can be read (from every place it could start)
 * and puts that elsewhere, the two disagree: undeterminable. The app and `npm start` run it in its code root.
 */
function tsBot(args: string, p: ProcInfo): Bot | null {
  const kind = "poll.ts";
  // an argument ending in src/poll.ts (./src/…, absolute paths; one with spaces in it shows its tail as a word)
  const scripts = [...args.matchAll(/(?:^|[ /])src\/poll\.ts(?= |$)/g)];
  if (!scripts.length) return null;
  const fromEnv = envRoot(kind, p);
  if (fromEnv) return fromEnv;
  const cwd = realDir(p.cwd);
  if (!cwd) return { kind, unknown: "작업 폴더를 읽을 수 없음" };
  for (const m of scripts) {
    const end = m.index + m[0].length;
    for (const start of [0, ...[...args.slice(0, end).matchAll(/ /g)].map((x) => x.index + 1)]) {
      const file = resolveIn(args.slice(start, end), p.cwd);
      let codeRoot: string | undefined;
      try {
        if (file && fs.statSync(file).isFile()) codeRoot = path.dirname(path.dirname(fs.realpathSync.native(file)));
      } catch {
        /* not this reading */
      }
      if (codeRoot && codeRoot !== cwd) return { kind, unknown: `코드 폴더(${codeRoot})가 작업 폴더와 다름` };
    }
  }
  return { kind, root: cwd };
}

/** Which bot a process is and which data root it serves; null when it is not a bot (left alone without a word). */
export function identify(p: ProcInfo): Bot | null {
  // The kernel's executable, not argv[0] (anyone can name a process anything). Unreadable: the name is only a hint.
  const name = path.basename(p.exe ?? p.argv0);
  if (name !== "slackme-bot" && name !== "node") return null;
  const args = p.argv0 && p.command.startsWith(p.argv0) ? p.command.slice(p.argv0.length).replace(/^ /, "") : undefined;
  const kind: BotKind = name === "node" ? "poll.ts" : "slackme-bot";
  if (args === undefined) return kind === "slackme-bot" || /(^|[ /])src\/poll\.ts( |$)/.test(p.command) ? { kind, unknown: "명령줄을 읽을 수 없음" } : null;
  const bot = kind === "slackme-bot" ? swiftBot(args, p) : tsBot(args, p);
  if (bot && p.exe === undefined) return { kind, unknown: "실행 파일을 읽을 수 없음" };
  return bot;
}

/** `Number(text.trim())` when it is a usable pid (a positive integer). */
export function parsePid(text: string): number | undefined {
  const n = Number(text.trim());
  return Number.isInteger(n) && n > 0 && n <= 2147483647 ? n : undefined;
}

const sleep = (ms: number) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return (e as NodeJS.ErrnoException).code === "EPERM";
  }
}

/**
 * SIGTERM, wait up to waitMs for it to go, then SIGKILL if it is still there. Each signal only while `current(pid)`
 * still shows the process that was inspected: a pid reused meanwhile is never signalled. False: it was not signalled.
 */
export function stop(pid: number, fp: string, waitMs: number, current: (pid: number) => string | null = fingerprint): boolean {
  const same = () => current(pid) === fp;
  if (!same()) return false;
  try {
    process.kill(pid, "SIGTERM");
  } catch {
    /* gone meanwhile */
  }
  const until = Date.now() + waitMs;
  while (Date.now() < until) {
    if (!alive(pid) || !same()) return true; // gone
    sleep(200);
  }
  if (same()) {
    try {
      process.kill(pid, "SIGKILL");
    } catch {
      /* exited meanwhile */
    }
  }
  return true;
}

/** Takes over from the bot `pidFile` names when it serves `dataRoot`, then writes our pid (not when `refuse`). */
export function takeOver(o: {
  pidFile: string;
  dataRoot: string;
  log?: (message: string) => void;
  selfPid?: number;
  selfUid?: number;
  waitMs?: number;
  inspect?: (pid: number) => ProcInfo | null;
  current?: (pid: number) => string | null;
}): Outcome {
  const selfPid = o.selfPid ?? process.pid;
  const log = o.log ?? ((m: string) => console.log(new Date().toISOString(), "[boot]", m));
  const out: Outcome = { stopped: false, refuse: false };
  let text: string | undefined;
  try {
    text = fs.readFileSync(o.pidFile, "utf8");
  } catch {
    /* no pid file */
  }
  const old = text === undefined ? undefined : parsePid(text);
  if (old !== undefined && old !== selfPid) {
    out.previous = old;
    const info = (o.inspect ?? readProc)(old);
    // Another user's process is not ours to stop (and not a bot we started).
    const bot = info && info.uid === (o.selfUid ?? process.getuid?.()) ? identify(info) : null;
    if (info && bot) {
      if ("unknown" in bot) {
        out.leftAlone = `어느 데이터 폴더의 봇인지 알 수 없음 (${bot.unknown})`;
        log(`poll.pid의 ${bot.kind}(${old})는 ${out.leftAlone} — 그대로 두고 시작하지 않음`);
        out.refuse = true;
        return out;
      }
      const ours = realDir(o.dataRoot) ?? path.resolve(o.dataRoot);
      if (bot.root === ours) {
        out.stopped = stop(old, info.fingerprint, o.waitMs ?? 5000, o.current);
        if (out.stopped) log(`이전 ${bot.kind}(${old})를 종료하고 이어받음`);
      } else {
        out.leftAlone = `다른 데이터 폴더(${bot.root})의 봇`;
        log(`poll.pid의 ${bot.kind}(${old})는 ${out.leftAlone}이라 그대로 둠`);
      }
    }
  }
  fs.mkdirSync(path.dirname(o.pidFile), { recursive: true });
  fs.writeFileSync(o.pidFile, String(selfPid));
  return out;
}
