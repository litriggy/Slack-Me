import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { identify, type ProcInfo, readProc, takeOver } from "../src/takeover.ts";

// Rollback (TS → Swift): a TS bot started on the same data root stops the slackme-bot that state/poll.pid names. That
// code is src/takeover.ts, which poll.ts runs first; the module itself boots nothing, so it is imported here. Its matcher
// is checked against the Swift bot's command lines as `ps` prints them, and takeOver() itself against a dummy
// slackme-bot this test compiles and starts (cc, Xcode CLT).
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "acs-rollback-"));
const appBin = path.join(tmp, "Slack Me.app", "Contents", "MacOS", "slackme-bot");
fs.mkdirSync(path.dirname(appBin), { recursive: true });
execFileSync("/usr/bin/cc", ["-x", "c", "-o", appBin, "-"], { input: "#include <unistd.h>\nint main(void){for(;;)pause();}\n" });

const psCommand = (pid: number) => execFileSync("ps", ["-o", "command=", "-p", String(pid)]).toString();

test("rollback matcher: every way the Swift bot is started counts as a bot to the TS takeover", () => {
  // The kernel's executable decides (lsof txt), not the name ps shows; [executable, arguments, argv[0] if different].
  const proc = (exe: string, args: string, argv0 = exe): ProcInfo => ({ uid: 501, exe, argv0, command: args ? `${argv0} ${args}` : argv0, env: " HOME=/x", cwd: "/", fingerprint: "fp" });
  for (const [exe, args, argv0] of [
    ["/Applications/SlackMe.app/Contents/MacOS/slackme-bot", "run"],
    ["/Applications/SlackMe.app/Contents/MacOS/slackme-bot", "run --data-root /Users/x/Library/Application Support/SlackMe"],
    ["/Users/x/checkout/swift/.build/release/slackme-bot", "run --data-root /Users/x/checkout"],
    ["/Users/x/checkout/swift/.build/release/slackme-bot", ""],
    ["/usr/local/bin/slackme-bot", "run", "slackme-bot"],
  ]) {
    assert.ok(identify(proc(exe, args, argv0)), `${argv0 ?? exe} ${args}`);
  }
  for (const [exe, args] of [["/x/slackme-guard", "send --data-root /x"], ["/x/slackme-bot-old", "run"], ["/x/slackme-save", ""], ["/usr/bin/vim", "notes.md"]]) {
    assert.equal(identify(proc(exe, args)), null, `${exe} ${args}`);
  }
});

test("rollback: poll.ts's own takeOver() stops a running slackme-bot named in poll.pid and records itself", async () => {
  const dataRoot = path.join(tmp, "data root");
  const stateDir = path.join(dataRoot, "state");
  const pidFile = path.join(stateDir, "poll.pid");
  fs.mkdirSync(stateDir, { recursive: true });
  // Detached through a shell, as a real bot is not the TS bot's child (an unreaped child would still answer kill 0).
  const pid = Number(execFileSync("/bin/sh", ["-c", '"$0" "$@" </dev/null >/dev/null 2>&1 & echo $!', appBin, "run", "--data-root", dataRoot]).toString().trim());
  const alive = () => { try { process.kill(pid, 0); return true; } catch { return false; } };
  for (let i = 0; i < 40 && !psCommand(pid).includes(appBin); i++) await new Promise((r) => setTimeout(r, 25));
  const shown = psCommand(pid);
  assert.ok(shown.startsWith(`${appBin} run --data-root ${dataRoot}`), shown);
  assert.deepEqual(identify(readProc(pid)!), { kind: "slackme-bot", root: fs.realpathSync(dataRoot) }, "a bot for this data root");
  fs.writeFileSync(pidFile, String(pid));
  const logged: string[] = [];
  const t0 = Date.now();
  try {
    takeOver({ pidFile, dataRoot, log: (m) => logged.push(m) });
  } finally {
    if (alive()) process.kill(pid, "SIGKILL");
  }
  assert.ok(Date.now() - t0 < 4000, "gone on SIGTERM, well before the 5 s SIGKILL deadline");
  assert.ok(!alive());
  assert.equal(fs.readFileSync(pidFile, "utf8"), String(process.pid));
  assert.deepEqual(logged, [`이전 slackme-bot(${pid})를 종료하고 이어받음`]);
});

test("rollback: a pid file naming anything else is left alone by poll.ts's takeOver()", async () => {
  const stateDir = path.join(tmp, "other", "state");
  const pidFile = path.join(stateDir, "poll.pid");
  fs.mkdirSync(stateDir, { recursive: true });
  const other = spawn("/bin/sh", ["-c", "read x"], { stdio: ["pipe", "ignore", "ignore"] });
  const pid = other.pid!;
  fs.writeFileSync(pidFile, String(pid));
  takeOver({ pidFile, dataRoot: path.dirname(stateDir), log: () => {} });
  process.kill(pid, 0); // still there: throws if it was stopped
  other.kill("SIGKILL");
  assert.equal(fs.readFileSync(pidFile, "utf8"), String(process.pid));
});

test.after(() => fs.rmSync(tmp, { recursive: true, force: true }));
