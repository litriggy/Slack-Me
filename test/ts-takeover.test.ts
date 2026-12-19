// src/takeover.ts (poll.ts's takeover, wave 2): the bot state/poll.pid names is stopped only when it provably serves OUR
// data root. Pure identify() cases, then dummy processes this test compiles (cc, Xcode CLT) and starts itself: a
// slackme-bot as the app starts it (the rollback TS → Swift bot), node running src/poll.ts (TS → TS), other roots,
// undeterminable ones, a one-off command, a stubborn bot, a reused pid. Only processes started here are signalled.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { identify, parsePid, type ProcInfo, readProc, takeOver } from "../src/takeover.ts";

const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "acs-takeover-")));
const cc = (file: string, src: string) => {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  execFileSync("/usr/bin/cc", ["-x", "c", "-o", file, "-"], { input: src });
};
const appBin = path.join(tmp, "Slack Me.app", "Contents", "MacOS", "slackme-bot");
const nodeBin = path.join(tmp, "bin", "node");
const stubbornBin = path.join(tmp, "stubborn", "slackme-bot");
cc(appBin, "#include <unistd.h>\nint main(void){for(;;)pause();}\n");
cc(nodeBin, "#include <unistd.h>\nint main(void){for(;;)pause();}\n");
// Ignores SIGTERM; creates $READY once it does (a SIGTERM between exec and signal() would still kill it).
cc(
  stubbornBin,
  "#include <fcntl.h>\n#include <signal.h>\n#include <stdlib.h>\n#include <unistd.h>\n" +
    'int main(void){signal(SIGTERM,SIG_IGN);const char*r=getenv("READY");if(r)close(open(r,O_CREAT|O_WRONLY,0600));for(;;)pause();}\n',
);

const rootA = path.join(tmp, "data root"); // a space, as in "Application Support"
const rootB = path.join(tmp, "other root");
for (const d of [rootA, rootB, path.join(tmp, "amb"), path.join(tmp, "amb x"), path.join(tmp, "e"), path.join(tmp, "e K=v")]) fs.mkdirSync(d, { recursive: true });
const BASE_ENV = { PATH: "/usr/bin:/bin", HOME: tmp };

const alive = (pid: number) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};
const started: number[] = [];
let readyN = 0;
/** `bin args…` detached through a shell (not our child: an unreaped child would still answer kill 0), in `cwd`, `env`. */
async function startDummy(bin: string, args: string[], cwd: string, env: Record<string, string> = BASE_ENV): Promise<number> {
  const ready = bin === stubbornBin ? path.join(tmp, `ready-${++readyN}`) : undefined;
  const pid = Number(
    execFileSync("/bin/sh", ["-c", '"$0" "$@" </dev/null >/dev/null 2>&1 & echo $!', bin, ...args], { cwd, env: ready ? { ...env, READY: ready } : env })
      .toString()
      .trim(),
  );
  started.push(pid);
  for (let i = 0; i < 200; i++) {
    const p = readProc(pid);
    if (p?.exe === bin && p.command.startsWith(bin) && (!ready || fs.existsSync(ready))) return pid;
    await new Promise((r) => setTimeout(r, 25));
  }
  throw new Error(`dummy ${bin} did not start`);
}
function stateDir(root: string, name: string): { pidFile: string } {
  const dir = path.join(root, `state-${name}`);
  fs.mkdirSync(dir, { recursive: true });
  return { pidFile: path.join(dir, "poll.pid") };
}

// ---------------------------------------------------------------- identify (pure)

const swift = (args: string, o: Partial<ProcInfo> = {}): ProcInfo => ({
  uid: 501,
  exe: appBin,
  argv0: appBin,
  command: args ? `${appBin} ${args}` : appBin,
  env: " HOME=/Users/x PATH=/usr/bin:/bin",
  cwd: tmp,
  fingerprint: "fp",
  ...o,
});
const node = (args: string, o: Partial<ProcInfo> = {}): ProcInfo => ({
  uid: 501,
  exe: "/Users/x/.nvm/versions/node/v24.13.0/bin/node",
  argv0: "/n/node",
  command: `/n/node ${args}`,
  env: " HOME=/Users/x PATH=/n:/usr/bin",
  cwd: rootA,
  fingerprint: "fp",
  ...o,
});

test("identify: a slackme-bot poller and its data root (--data-root wins over the environment)", () => {
  const A = { kind: "slackme-bot", root: rootA };
  assert.deepEqual(identify(swift(`run --data-root ${rootA}`)), A, "as the app starts it");
  assert.deepEqual(identify(swift(`run --data-root=${rootA}`)), A);
  assert.deepEqual(identify(swift(`--data-root ${rootA}`)), A, "no command = run");
  assert.deepEqual(identify(swift(`--data-root ${rootA} run`)), A);
  assert.deepEqual(identify(swift(`run --data-root ${rootA}`, { env: ` SLACKME_DATA_ROOT=${rootB} HOME=/Users/x` })), A, "the option wins");
  assert.deepEqual(identify(swift("run --data-root other root")), { kind: "slackme-bot", root: rootB }, "relative: against its cwd");
  assert.deepEqual(identify(swift("run", { env: ` HOME=/Users/x SLACKME_DATA_ROOT=${rootA} PATH=/usr/bin:/bin _=${appBin}` })), A, "env only");
  assert.deepEqual(identify(swift("", { env: ` SLACKME_DATA_ROOT=${rootA}` })), A, "no command, env only");
});

test("identify: one-off slackme-bot commands and other programs are not pollers", () => {
  for (const args of [`ask --data-root ${rootA} 이거 뭐예요`, `--data-root ${rootA} ask 이거`, "doctor", `pack describe --data-root ${rootA}`, "history", "ask --data-root /no/such/folder 이거"]) {
    assert.equal(identify(swift(args)), null, args);
  }
  assert.equal(identify(swift("run", { exe: "/usr/bin/vim", argv0: "slackme-bot", command: "slackme-bot run" })), null, "argv[0] is only a name");
  for (const exe of ["/x/slackme-guard", "/x/slackme-bot-old", "/x/slackme-save"]) {
    assert.equal(identify(swift(`run --data-root ${rootA}`, { exe, argv0: exe, command: `${exe} run --data-root ${rootA}` })), null, exe);
  }
});

test("identify: a slackme-bot whose data root cannot be told is undeterminable", () => {
  const unknown = (p: ProcInfo) => {
    const b = identify(p);
    assert.ok(b && "unknown" in b && b.kind === "slackme-bot", JSON.stringify(b));
  };
  unknown(swift("run")); // readable env without SLACKME_DATA_ROOT (an older build defaulted to its code root)
  unknown(swift("run", { env: "" })); // env not readable
  unknown(swift(`run --data-root ${path.join(tmp, "missing")}`));
  unknown(swift("run --data-root"));
  unknown(swift(`run --data-root ${rootA} --data-root ${rootB}`));
  unknown(swift(`run --data-root ${path.join(tmp, "amb x")}`)); // "…/amb" and "…/amb x" both exist
  unknown(swift("run", { env: ` SLACKME_DATA_ROOT=${path.join(tmp, "e K=v")} PATH=/bin` })); // "…/e" and "…/e K=v" both exist
  unknown(swift("run", { env: ` SLACKME_DATA_ROOT=${rootA} X=1 SLACKME_DATA_ROOT=${rootB}` }));
  unknown(swift(`run --data-root ${rootA}`, { exe: undefined })); // lsof could not read the executable
  unknown(swift(`run --data-root ${rootA}`, { argv0: "" })); // nor ps the command
  unknown(swift("run --data-root rel", { cwd: undefined }));
});

test("identify: a TS bot's data root is SLACKME_DATA_ROOT, else its working directory", () => {
  assert.deepEqual(identify(node("--import tsx src/poll.ts")), { kind: "poll.ts", root: rootA }, "as the app starts it in the checkout");
  assert.deepEqual(identify(node("--import tsx src/poll.ts", { env: ` HOME=/Users/x SLACKME_DATA_ROOT=${rootB} PATH=/n:/usr/bin` })), { kind: "poll.ts", root: rootB });
  assert.deepEqual(identify(node("--import tsx src/poll.ts", { env: " SLACKME_DATA_ROOT= HOME=/Users/x" })), { kind: "poll.ts", root: rootA }, "empty = unset");
  assert.deepEqual(identify(node(`--require /x/preflight.cjs --import file:///x/loader.mjs ${tmp}/My Code/src/poll.ts`)), { kind: "poll.ts", root: rootA });
  assert.deepEqual(identify(node("./src/poll.ts")), { kind: "poll.ts", root: rootA });
  for (const p of [node("--import tsx scripts/app-save.ts"), node("--import tsx src/poll.tsx"), node("src/poll.ts", { exe: "/usr/bin/vim", argv0: "vim", command: "vim src/poll.ts" })]) {
    assert.equal(identify(p), null, p.command);
  }
  for (const p of [node("--import tsx src/poll.ts", { env: "" }), node("--import tsx src/poll.ts", { cwd: undefined }), node("--import tsx src/poll.ts", { exe: undefined })]) {
    const b = identify(p);
    assert.ok(b && "unknown" in b && b.kind === "poll.ts", JSON.stringify(b));
  }
});

test("identify: a TS bot's working directory counts only while the script it runs does not put its code root elsewhere", () => {
  // config.ts without SLACKME_DATA_ROOT uses the code root above src/ (the Swift bot's TakeOver reads that root).
  const codeRoot = path.join(tmp, "code root");
  fs.mkdirSync(path.join(codeRoot, "src"), { recursive: true });
  fs.writeFileSync(path.join(codeRoot, "src", "poll.ts"), "");
  const C = { kind: "poll.ts", root: codeRoot };
  assert.deepEqual(identify(node(`--import tsx ${codeRoot}/src/poll.ts`, { cwd: codeRoot })), C, "absolute, with a space");
  assert.deepEqual(identify(node("--import tsx src/poll.ts", { cwd: codeRoot })), C, "relative, as the app starts it");
  const b = identify(node(`--import tsx ${codeRoot}/src/poll.ts`, { cwd: rootA }));
  assert.deepEqual(b, { kind: "poll.ts", unknown: `코드 폴더(${codeRoot})가 작업 폴더와 다름` }, "started elsewhere: never taken for its folder");
  assert.deepEqual(identify(node(`--import tsx ${codeRoot}/src/poll.ts`, { cwd: rootA, env: ` SLACKME_DATA_ROOT=${rootB} HOME=/x` })), { kind: "poll.ts", root: rootB }, "the variable wins");
});

test("parsePid: positive integers only", () => {
  assert.equal(parsePid(" 4242\n"), 4242);
  for (const t of ["", "abc", "-1", "0", "1.5", "1e3x", "99999999999"]) assert.equal(parsePid(t), undefined, t);
});

test("poll.ts runs the takeover first and exits 1 when it refuses", () => {
  const src = fs.readFileSync(path.join(import.meta.dirname, "..", "src", "poll.ts"), "utf8");
  assert.match(src, /\nif \(takeOver\(\{ pidFile: PID_FILE, dataRoot: DATA_ROOT, log: \(m\) => log\("boot", m\) \}\)\.refuse\) process\.exit\(1\);\n\nconst cfg = loadConfig\(\);/);
});

// ---------------------------------------------------------------- real processes

test("rollback: a slackme-bot started by the app on our data root is stopped, and we record ourselves", async () => {
  const { pidFile } = stateDir(rootA, "rollback");
  const pid = await startDummy(appBin, ["run", "--data-root", rootA], tmp, { ...BASE_ENV, SLACKME_DATA_ROOT: rootA });
  fs.writeFileSync(pidFile, String(pid));
  const logged: string[] = [];
  const t0 = Date.now();
  const out = takeOver({ pidFile, dataRoot: rootA, log: (m) => logged.push(m) });
  assert.ok(Date.now() - t0 < 4000, "gone on SIGTERM, well before the 5 s SIGKILL deadline");
  assert.deepEqual(out, { previous: pid, stopped: true, refuse: false });
  assert.ok(!alive(pid));
  assert.equal(fs.readFileSync(pidFile, "utf8"), String(process.pid));
  assert.deepEqual(logged, [`이전 slackme-bot(${pid})를 종료하고 이어받음`]);
});

test("a slackme-bot started with SLACKME_DATA_ROOT only, on our data root, is stopped", async () => {
  const { pidFile } = stateDir(rootA, "env");
  const pid = await startDummy(appBin, ["run"], tmp, { ...BASE_ENV, SLACKME_DATA_ROOT: rootA });
  fs.writeFileSync(pidFile, String(pid));
  assert.equal(takeOver({ pidFile, dataRoot: rootA, log: () => {} }).stopped, true);
  assert.ok(!alive(pid));
});

test("a copied data root: the bot its poll.pid names serves another data root — left running, we start", async () => {
  const { pidFile } = stateDir(rootB, "copy");
  const pid = await startDummy(appBin, ["run", "--data-root", rootA], tmp, { ...BASE_ENV, SLACKME_DATA_ROOT: rootA });
  fs.writeFileSync(pidFile, String(pid));
  const logged: string[] = [];
  const out = takeOver({ pidFile, dataRoot: rootB, log: (m) => logged.push(m) });
  assert.equal(out.stopped, false);
  assert.equal(out.refuse, false);
  assert.ok(alive(pid), "the other root's bot still runs");
  assert.equal(fs.readFileSync(pidFile, "utf8"), String(process.pid));
  assert.deepEqual(logged, [`poll.pid의 slackme-bot(${pid})는 다른 데이터 폴더(${rootA})의 봇이라 그대로 둠`]);
});

test("undeterminable: a slackme-bot naming no data root — left running, we do not start, the pid file stays", async () => {
  const { pidFile } = stateDir(rootA, "unknown");
  const pid = await startDummy(appBin, ["run"], tmp);
  fs.writeFileSync(pidFile, String(pid));
  const logged: string[] = [];
  const out = takeOver({ pidFile, dataRoot: rootA, log: (m) => logged.push(m) });
  assert.equal(out.refuse, true);
  assert.equal(out.stopped, false);
  assert.ok(alive(pid));
  assert.equal(fs.readFileSync(pidFile, "utf8"), String(pid), "the pid file is left as it was");
  assert.deepEqual(logged, [`poll.pid의 slackme-bot(${pid})는 어느 데이터 폴더의 봇인지 알 수 없음 (데이터 폴더가 지정되지 않음) — 그대로 두고 시작하지 않음`]);
});

test("TS → TS: node running src/poll.ts in our data root (no SLACKME_DATA_ROOT) is stopped; in another folder it is left", async () => {
  const same = stateDir(rootA, "ts");
  const a = await startDummy(nodeBin, ["--import", "tsx", "src/poll.ts"], rootA);
  fs.writeFileSync(same.pidFile, String(a));
  const logged: string[] = [];
  assert.equal(takeOver({ pidFile: same.pidFile, dataRoot: rootA, log: (m) => logged.push(m) }).stopped, true);
  assert.ok(!alive(a));
  assert.deepEqual(logged, [`이전 poll.ts(${a})를 종료하고 이어받음`]);

  const other = stateDir(rootA, "ts-other");
  const b = await startDummy(nodeBin, ["--import", "tsx", "src/poll.ts"], rootB);
  fs.writeFileSync(other.pidFile, String(b));
  const out = takeOver({ pidFile: other.pidFile, dataRoot: rootA, log: () => {} });
  assert.equal(out.stopped, false);
  assert.equal(out.leftAlone, `다른 데이터 폴더(${rootB})의 봇`);
  assert.ok(alive(b));
});

test("the real node (signed, hardened runtime) shows ps its environment: TS → TS by folder and by SLACKME_DATA_ROOT", async () => {
  const node = fs.realpathSync(process.execPath);
  const real = async (cwd: string, env: Record<string, string>) => {
    // an extra argument naming this test's folder, so the cleanup below can tell it is ours
    const pid = Number(
      execFileSync("/bin/sh", ["-c", '"$0" "$@" </dev/null >/dev/null 2>&1 & echo $!', node, "-e", "setInterval(()=>{},1e6)", "src/poll.ts", `--marker=${tmp}`], { cwd, env })
        .toString()
        .trim(),
    );
    started.push(pid);
    for (let i = 0; i < 200 && !(readProc(pid)?.exe === node && readProc(pid)?.command.includes(tmp)); i++) await new Promise((r) => setTimeout(r, 25));
    return pid;
  };
  const a = await real(rootA, BASE_ENV);
  const pa = readProc(a)!;
  assert.match(pa.env, / PATH=\/usr\/bin:\/bin( |$)/, "its environment is readable");
  assert.deepEqual(identify(pa), { kind: "poll.ts", root: rootA });
  const b = await real(rootB, { ...BASE_ENV, SLACKME_DATA_ROOT: rootA });
  assert.deepEqual(identify(readProc(b)!), { kind: "poll.ts", root: rootA });
  for (const [pid, name] of [[a, "real-cwd"], [b, "real-env"]] as const) {
    const { pidFile } = stateDir(rootA, name);
    fs.writeFileSync(pidFile, String(pid));
    const logged: string[] = [];
    assert.equal(takeOver({ pidFile, dataRoot: rootA, log: (m) => logged.push(m) }).stopped, true, name);
    assert.ok(!alive(pid), name);
    assert.deepEqual(logged, [`이전 poll.ts(${pid})를 종료하고 이어받음`]);
  }
  const c = await real(rootB, BASE_ENV);
  const { pidFile } = stateDir(rootA, "real-other");
  fs.writeFileSync(pidFile, String(c));
  assert.equal(takeOver({ pidFile, dataRoot: rootA, log: () => {} }).leftAlone, `다른 데이터 폴더(${rootB})의 봇`);
  assert.ok(alive(c));
});

test("TS bot with SLACKME_DATA_ROOT: its environment, not its folder, names its data root", async () => {
  const { pidFile } = stateDir(rootA, "ts-env");
  const pid = await startDummy(nodeBin, ["--import", "tsx", "src/poll.ts"], rootB, { ...BASE_ENV, SLACKME_DATA_ROOT: rootA });
  fs.writeFileSync(pidFile, String(pid));
  assert.equal(takeOver({ pidFile, dataRoot: rootA, log: () => {} }).stopped, true);
  assert.ok(!alive(pid));
});

test("a one-off slackme-bot command, or anything else, is left alone without a word", async () => {
  for (const [bin, args] of [[appBin, ["doctor", "--data-root", rootA]], [nodeBin, ["--import", "tsx", "scripts/app-save.ts"]]] as const) {
    const { pidFile } = stateDir(rootA, `other-${path.basename(bin)}`);
    const pid = await startDummy(bin, [...args], rootA, { ...BASE_ENV, SLACKME_DATA_ROOT: rootA });
    fs.writeFileSync(pidFile, String(pid));
    const logged: string[] = [];
    assert.deepEqual(takeOver({ pidFile, dataRoot: rootA, log: (m) => logged.push(m) }), { previous: pid, stopped: false, refuse: false });
    assert.ok(alive(pid));
    assert.deepEqual(logged, []);
    assert.equal(fs.readFileSync(pidFile, "utf8"), String(process.pid));
  }
  const { pidFile } = stateDir(rootA, "shell");
  const sh = spawn("/bin/sh", ["-c", "read x"], { stdio: ["pipe", "ignore", "ignore"] });
  fs.writeFileSync(pidFile, String(sh.pid));
  takeOver({ pidFile, dataRoot: rootA, log: () => {} });
  assert.ok(alive(sh.pid!));
  sh.kill("SIGKILL");
});

test("another user's process is never signalled", async () => {
  const { pidFile } = stateDir(rootA, "uid");
  const pid = await startDummy(appBin, ["run", "--data-root", rootA], tmp);
  fs.writeFileSync(pidFile, String(pid));
  const out = takeOver({ pidFile, dataRoot: rootA, log: () => {}, inspect: (p) => ({ ...readProc(p)!, uid: 0 }) });
  assert.equal(out.stopped, false);
  assert.ok(alive(pid));
});

test("a stubborn bot gets SIGKILL after the wait", async () => {
  const { pidFile } = stateDir(rootA, "stubborn");
  const pid = await startDummy(stubbornBin, ["run", "--data-root", rootA], tmp);
  fs.writeFileSync(pidFile, String(pid));
  const t0 = Date.now();
  assert.equal(takeOver({ pidFile, dataRoot: rootA, log: () => {}, waitMs: 600 }).stopped, true);
  assert.ok(Date.now() - t0 >= 600, "waited for SIGTERM first");
  for (let i = 0; i < 40 && alive(pid); i++) await new Promise((r) => setTimeout(r, 25));
  assert.ok(!alive(pid));
});

test("a reused pid is never signalled: before SIGTERM, and again right before SIGKILL", async () => {
  // Before SIGTERM: the pid no longer shows the process that was inspected.
  const { pidFile } = stateDir(rootA, "reuse");
  const a = await startDummy(appBin, ["run", "--data-root", rootA], tmp);
  fs.writeFileSync(pidFile, String(a));
  const logged: string[] = [];
  const out = takeOver({ pidFile, dataRoot: rootA, log: (m) => logged.push(m), current: () => "Mon Jan  1 00:00:00 2026 something else" });
  assert.equal(out.stopped, false);
  assert.ok(alive(a), "not signalled");
  assert.deepEqual(logged, []);

  // Right before SIGKILL: SIGTERM is ignored, then the pid shows another process — no SIGKILL.
  const s = stateDir(rootA, "reuse-kill");
  const b = await startDummy(stubbornBin, ["run", "--data-root", rootA], tmp);
  fs.writeFileSync(s.pidFile, String(b));
  const real = readProc(b)!.fingerprint;
  let calls = 0;
  takeOver({ pidFile: s.pidFile, dataRoot: rootA, log: () => {}, waitMs: 0, current: () => (++calls === 1 ? real : "changed") });
  assert.equal(calls, 2, "checked before SIGTERM and before SIGKILL");
  await new Promise((r) => setTimeout(r, 200));
  assert.ok(alive(b), "no SIGKILL for a pid that changed");
  // Control: the same with the pid unchanged does get SIGKILL.
  const c = stateDir(rootA, "kill-control");
  fs.writeFileSync(c.pidFile, String(b));
  takeOver({ pidFile: c.pidFile, dataRoot: rootA, log: () => {}, waitMs: 0 });
  for (let i = 0; i < 40 && alive(b); i++) await new Promise((r) => setTimeout(r, 25));
  assert.ok(!alive(b));
});

test("no usable pid in the file, a pid that is gone, or our own: nothing is signalled, we record ourselves", async () => {
  const gone = await startDummy(appBin, ["run", "--data-root", rootA], tmp);
  process.kill(gone, "SIGKILL");
  for (let i = 0; i < 40 && alive(gone); i++) await new Promise((r) => setTimeout(r, 25));
  for (const text of ["", "abc", "-1", "0", String(process.pid), String(gone)]) {
    const { pidFile } = stateDir(rootA, `bad-${text || "empty"}`);
    fs.writeFileSync(pidFile, text);
    const out = takeOver({ pidFile, dataRoot: rootA, log: () => {} });
    assert.equal(out.stopped || out.refuse, false, text);
    assert.equal(fs.readFileSync(pidFile, "utf8"), String(process.pid), text);
  }
  const { pidFile } = stateDir(rootA, "none");
  assert.deepEqual(takeOver({ pidFile, dataRoot: rootA, log: () => {} }), { stopped: false, refuse: false });
  assert.equal(fs.readFileSync(pidFile, "utf8"), String(process.pid));
});

test.after(() => {
  for (const pid of started) {
    // only a dummy of ours that is still running (its command names this test's folder)
    if (alive(pid) && (readProc(pid)?.command ?? "").includes(tmp)) process.kill(pid, "SIGKILL");
  }
  fs.rmSync(tmp, { recursive: true, force: true });
});
