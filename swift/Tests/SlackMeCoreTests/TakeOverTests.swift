// TakeOver with dummy processes this test spawns itself in temp dirs (never the owner's bot or app). The look-alikes are
// compiled with cc (Xcode CLT) and named `slackme-bot`: macOS shows another process's environment only for non-platform
// binaries, so a /bin/sh look-alike could never prove its data root. Covered: a bot by --data-root and by env, for ours
// and another root; an unreadable environment (refuse to start); a stubborn bot (SIGKILL); a pid reused between the
// look and the signal; another user's process; non-bots (a shell, a node running src/poll.ts) and bad pid files.
import Darwin
import Foundation
import os
@testable import SlackMeCore
import SlackMeTesting
import Testing

/// cc-compiled dummies: `<dir>/<name>`, pausing forever; `stubborn` ignores SIGTERM.
private enum Dummy {
  static func compile(_ name: String, in dir: String, stubborn: Bool = false) async throws -> String {
    let exe = JSPath.join(dir, name)
    try FS.mkdirp(dir)
    // The stubborn one says "ready" once SIGTERM is ignored (a signal before that would still end it).
    let src = "#include <signal.h>\n#include <stdio.h>\n#include <unistd.h>\nint main(void){"
      + (stubborn ? "signal(SIGTERM, SIG_IGN);puts(\"ready\");fflush(stdout);" : "") + "for(;;)pause();}\n"
    let cc = try await ProcessRunner.run(
      ProcessSpec("/usr/bin/cc", ["-x", "c", "-o", exe, "-"], environment: ["PATH": "/usr/bin:/bin"], input: src))
    try #require(cc.exitCode == 0, "cc: \(cc.stderrText)")
    return exe
  }

  /// Our own child (never in ChildRegistry.shared); waits until the kernel shows its executable.
  static func spawn(_ exe: String, _ args: [String], env: [String: String], cwd: String) async throws -> RunningProcess {
    let p = try ProcessRunner.start(ProcessSpec(exe, args, environment: env, cwd: cwd, registry: nil))
    for _ in 0..<40 {
      if let s = ProcessSnapshot.read(p.pid), s.executable.map({ JSPath.basename($0) }) == JSPath.basename(exe) { break }
      try? await Task.sleep(for: .milliseconds(25))
    }
    return p
  }
}

private func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

/// Our child only: SIGKILL if it is still there, then reap it.
private func finished(_ p: RunningProcess) async -> ProcessResult {
  try? await Task.sleep(for: .milliseconds(100))
  if alive(p.pid) { kill(p.pid, SIGKILL) }
  return await p.wait()
}

/// A scratch world: a data root, another root, a bin dir.
private struct World {
  let root: TempDataRoot
  let other: String
  let bin: String
  init() throws {
    root = try TempDataRoot(copyFixture: false)
    other = JSPath.join(root.base, "other root")
    bin = JSPath.join(root.base, "bin")
    try FS.mkdirp(other)
  }
  var data: String { root.paths.dataRoot }
  var pidFile: String { TakeOver.pidFile(stateDir: root.paths.stateDir) }
  func remove() { root.remove() }
}

private func snap(
  exe: String?, argv: [String]?, env: [String: String]? = ["PATH": "/usr/bin"], cwd: String? = "/code", comm: String = "x", uid: UInt32 = getuid()
) -> ProcessSnapshot {
  ProcessSnapshot(pid: 4242, uid: uid, comm: comm, startedUs: 1, executable: exe, argv: argv, env: env, cwd: cwd)
}

@Suite("takeover", .serialized)
struct TakeOverTests {
  @Test("identify: which bot a process is and the data root it provably serves")
  func identify() {
    func id(_ s: ProcessSnapshot) -> String? {
      switch TakeOver.identify(s) {
      case let .known(p): return p
      case .unknown: return "?"
      case nil: return nil
      }
    }
    // --data-root (relative → its cwd) wins over SLACKME_DATA_ROOT; only `run` (or no command) is a poller
    #expect(id(snap(exe: "/A.app/Contents/MacOS/slackme-bot", argv: ["slackme-bot", "run", "--data-root", "/d"])) == "/d")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "--data-root=rel", "run"], env: ["SLACKME_DATA_ROOT": "/e"])) == "/code/rel")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot"], env: ["SLACKME_DATA_ROOT": "/e"])) == "/e")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run"], env: ["SLACKME_DATA_ROOT": "rel"])) == "/code/rel")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run"])) == "?", "no root named")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run"], env: ["SLACKME_DATA_ROOT": ""])) == "?", "empty = unset")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run"], env: nil)) == "?", "env not readable: unknown, never the cwd")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run", "--data-root", "rel"], cwd: nil)) == "?", "relative root without a cwd")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run", "--data-root"])) == "?")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "ask", "x"], env: ["SLACKME_DATA_ROOT": "/e"])) == nil)
    #expect(id(snap(exe: "/b/slackme-bot-old", argv: ["slackme-bot-old", "run", "--data-root", "/d"])) == nil)
    #expect(id(snap(exe: "/b/slackme-guard", argv: ["slackme-guard", "send", "--data-root", "/d"])) == nil)
    // Nothing else is a bot: not node (the TypeScript bot is gone), not a program that merely names one
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "--import", "tsx", "src/poll.ts"], env: ["SLACKME_DATA_ROOT": "/d"])) == nil)
    #expect(id(snap(exe: "/bin/bash", argv: ["/bin/sh", "-c", "read x", "slackme-bot"])) == nil)
    // argv not readable: the kernel's short name only
    #expect(id(snap(exe: nil, argv: nil, comm: "node")) == nil)
    #expect(id(snap(exe: nil, argv: nil, comm: "slackme-bot")) == "?")
    #expect(id(snap(exe: nil, argv: nil, comm: "zsh")) == nil)
    #expect(TakeOver.parsePid(" 4242\n") == 4242)
    for bad in ["", "abc", "0", "-1", "-4242", "12.5", "1e99", "4242x"] { #expect(TakeOver.parsePid(bad) == nil, "\(bad)") }
  }

  @Test("KERN_PROCARGS2 bytes: executable, argv, the first of a repeated variable, no environment = not readable")
  func procArgsLayout() {
    func bytes(_ argc: Int32, _ parts: [String], padding: Int = 3) -> [UInt8] {
      var b = withUnsafeBytes(of: argc.littleEndian) { Array($0) }
      for (i, p) in parts.enumerated() {
        b += Array(p.utf8) + [0]
        if i == 0 { b += [UInt8](repeating: 0, count: padding) }
      }
      return b
    }
    let full = bytes(2, ["/x/node", "node", "a b", "A=1", "B=x=y", "A=2", "", "executable_path=/x/node"])
    let r = ProcessSnapshot.parseProcArgs(full)
    #expect(r?.executable == "/x/node" && r?.argv == ["node", "a b"])
    #expect(r?.env == ["A": "1", "B": "x=y"])
    let hidden = ProcessSnapshot.parseProcArgs(bytes(1, ["/bin/sleep", "sleep", ""]))
    #expect(hidden?.argv == ["sleep"] && hidden?.env == nil)
    #expect(ProcessSnapshot.parseProcArgs([1, 0]) == nil)
  }

  @Test("--data-root ours → stopped with SIGTERM, the pid file becomes ours; another root (a copied poll.pid) → left running, we start")
  func byArg() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: JSPath.join(w.bin, "App Name.app", "Contents", "MacOS"))
    let mine = try await Dummy.spawn(bot, ["run", "--data-root", w.data], env: ["PATH": "/usr/bin:/bin", "HOME": w.root.base], cwd: "/")
    let theirs = try await Dummy.spawn(bot, ["run", "--data-root", w.other], env: ["PATH": "/usr/bin:/bin"], cwd: "/")
    #expect(ProcessSnapshot.read(mine.pid)?.env?["HOME"] == w.root.base, "the dummy's environment is readable")
    try FS.writeFile(w.pidFile, "\(theirs.pid)")
    let leftLogs = LogLines()
    let left = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: leftLogs.log)
    try? await Task.sleep(for: .milliseconds(100))
    #expect(alive(theirs.pid), "another data root's bot is never signalled")
    #expect(left.previous == theirs.pid && !left.stopped && left.leftAlone != nil && !left.refuseToStart)
    #expect(try FS.readText(w.pidFile) == String(getpid()))
    #expect(leftLogs.lines == ["[boot] poll.pid의 slackme-bot(\(theirs.pid))는 다른 데이터 폴더(\(w.other))의 봇이라 그대로 둠"])
    try FS.writeFile(w.pidFile, "\(mine.pid)\n")
    let logs = LogLines()
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, log: logs.log)
    let r = await finished(mine)
    #expect(out == TakeOver.Outcome(previous: mine.pid, stopped: true))
    #expect(r.signal == SIGTERM)
    #expect(try FS.readText(w.pidFile) == String(getpid()))
    #expect(logs.lines == ["[boot] 이전 slackme-bot(\(mine.pid))를 종료하고 이어받음"])
    #expect(alive(theirs.pid))
    _ = await finished(theirs)
  }

  @Test("a bot named by SLACKME_DATA_ROOT (no --data-root) is stopped, wherever it runs from")
  func byEnv() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: w.bin)
    let p = try await Dummy.spawn(bot, ["run"], env: ["PATH": "/usr/bin:/bin", "SLACKME_DATA_ROOT": w.data], cwd: w.other)
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, log: LogLines().log)
    let r = await finished(p)
    #expect(out.stopped && r.signal == SIGTERM)
  }

  @Test("a bot whose data root cannot be read (no readable environment): left running, we do not start, the pid file stays")
  func unknownRoot() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: w.bin)
    let p = try await Dummy.spawn(bot, ["run"], env: [:], cwd: w.data)
    #expect(ProcessSnapshot.read(p.pid)?.env == nil, "started with no environment at all: nothing to read")
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let logs = LogLines()
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: logs.log)
    try? await Task.sleep(for: .milliseconds(100))
    #expect(alive(p.pid))
    #expect(out.refuseToStart && !out.stopped)
    #expect(try FS.readText(w.pidFile) == "\(p.pid)", "the pid file is left as it was")
    #expect(logs.lines == ["[boot] poll.pid의 slackme-bot(\(p.pid))는 어느 데이터 폴더의 봇인지 알 수 없음 (환경 변수를 읽을 수 없음) — 그대로 두고 시작하지 않음"])
    _ = await finished(p)
  }

  @Test("C1: the bot's main exits 1 before anything is built when poll.pid's bot cannot be placed; that bot keeps running")
  func mainRefuses() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: w.bin)
    let p = try await Dummy.spawn(bot, ["run"], env: [:], cwd: w.data)
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let built = OSAllocatedUnfairLock(initialState: 0)
    let logs = LogLines()
    let code = await PollLoop.main(
      paths: w.root.paths, env: BotEnv(["PATH": "/usr/bin:/bin"]),
      makeParts: { _, _, _ in
        built.withLock { $0 += 1 }
        throw BotError("must not be built")
      }, log: logs.log)
    #expect(code == 1 && built.withLock { $0 } == 0, "no config read, no parts, no transport, no pack host")
    #expect(alive(p.pid))
    #expect(try FS.readText(w.pidFile) == "\(p.pid)")
    #expect(logs.lines.count == 1 && logs.lines[0].hasSuffix("— 그대로 두고 시작하지 않음"))
    _ = await finished(p)
  }

  @Test("N3: a bot that exited but was never reaped (a zombie in poll.pid) is gone: no refusal, no signal, we start")
  func zombie() async throws {
    let w = try World()
    defer { w.remove() }
    for name in ["slackme-bot"] {
      // A program named like a bot that exits at once, started by a shell that then becomes `sleep` and never waits: the
      // program stays a zombie (only its kernel entry is left; argv and env are gone) for as long as `sleep` runs.
      let exe = JSPath.join(w.bin, name)
      try FS.mkdirp(w.bin)
      let cc = try await ProcessRunner.run(
        ProcessSpec("/usr/bin/cc", ["-x", "c", "-o", exe, "-"], environment: ["PATH": "/usr/bin:/bin"], input: "int main(void){return 0;}\n"))
      try #require(cc.exitCode == 0, "cc: \(cc.stderrText)")
      let parent = try ProcessRunner.start(ProcessSpec(
        "/bin/sh", ["-c", "\"$0\" & echo $!; exec /bin/sleep 30", exe], environment: ["PATH": "/usr/bin:/bin"], cwd: w.data, registry: nil))
      var zpid: Int32 = 0
      for await (fd, line) in parent.lines where fd == 1 {
        zpid = Int32(line) ?? 0
        break
      }
      try #require(zpid > 0)
      // A freshly linked binary's first exec can wait seconds on the code-signing check when the machine is busy.
      var state = ""
      for _ in 0..<400 {
        state = try await ProcessRunner.run(ProcessSpec("/bin/ps", ["-o", "stat=", "-p", "\(zpid)"], environment: [:], registry: nil)).stdoutText
        if state.hasPrefix("Z") { break }
        try await Task.sleep(for: .milliseconds(50))
      }
      try #require(state.hasPrefix("Z"), "\(name): a zombie (ps stat \(state))")
      #expect(alive(zpid), "kill(pid, 0) still answers for a zombie")
      try FS.writeFile(w.pidFile, "\(zpid)")
      let logs = LogLines()
      let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: logs.log)
      #expect(out == TakeOver.Outcome(previous: zpid, stopped: false), "\(name): gone, not a bot of unknown root")
      #expect(try FS.readText(w.pidFile) == String(getpid()) && logs.lines.isEmpty)
      #expect(ProcessSnapshot.read(zpid) == nil)
      _ = await finished(parent)  // sleep goes; launchd reaps the zombie
    }
  }

  @Test("a bot that ignores SIGTERM is killed once the wait is over")
  func stubborn() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: w.bin, stubborn: true)
    let p = try await Dummy.spawn(bot, ["run", "--data-root", w.data], env: ["PATH": "/usr/bin:/bin"], cwd: "/")
    for await (fd, line) in p.lines where fd == 1 && line == "ready" { break }
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let started = Date()
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 600, log: LogLines().log)
    let r = await finished(p)
    #expect(out.stopped && r.signal == SIGKILL)
    #expect(Date().timeIntervalSince(started) >= 0.5)
  }

  @Test("a pid reused between the look and the signal is never signalled")
  func reusedPid() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: w.bin)
    let p = try await Dummy.spawn(bot, ["run", "--data-root", w.data], env: ["PATH": "/usr/bin:/bin"], cwd: "/")
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let calls = OSAllocatedUnfairLock(initialState: 0)
    // First look: the bot. Every later look: a different process under the same pid (another start time).
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, log: LogLines().log) { pid in
      guard var s = ProcessSnapshot.read(pid) else { return nil }
      if calls.withLock({ n in n += 1; return n }) > 1 { s.startedUs += 1 }
      return s
    }
    try? await Task.sleep(for: .milliseconds(100))
    #expect(!out.stopped && alive(p.pid))
    _ = await finished(p)
  }

  @Test("another user's process is left alone; non-bots, bad pid files and our own pid change nothing but the file")
  func leavesOthersAlone() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: w.bin)
    let p = try await Dummy.spawn(bot, ["run", "--data-root", w.data], env: ["PATH": "/usr/bin:/bin"], cwd: "/")
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let logs = LogLines()
    let foreign = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: logs.log) { pid in
      ProcessSnapshot.read(pid).map { var s = $0; s.uid &+= 1; return s }
    }
    #expect(!foreign.stopped && !foreign.refuseToStart && alive(p.pid))
    #expect(logs.lines == ["[boot] poll.pid의 pid \(p.pid)는 다른 사용자의 프로세스라 그대로 둠"])
    _ = await finished(p)

    // A shell that names the bot, and a node running src/poll.ts for our data root (the TypeScript bot, now gone): never
    // a bot, never signalled.
    let node = try await Dummy.compile("node", in: w.bin)
    for (exe, args) in [("/bin/sh", ["-c", "read x", "slackme-bot"]), (node, ["--import", "tsx", "src/poll.ts"])] {
      let other = try await Dummy.spawn(exe, args, env: ["PATH": "/bin:/usr/bin", "SLACKME_DATA_ROOT": w.data], cwd: w.data)
      try? await Task.sleep(for: .milliseconds(150))
      try FS.writeFile(w.pidFile, "\(other.pid)")
      let logs = LogLines()
      let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: logs.log)
      #expect(out == TakeOver.Outcome(previous: other.pid, stopped: false) && logs.lines.isEmpty, "\(args): never a bot")
      try? await Task.sleep(for: .milliseconds(100))
      #expect(alive(other.pid))
      _ = await finished(other)
    }

    for text in ["", "garbage", "0", "-1", "12.5", String(getpid())] {
      try FS.writeFile(w.pidFile, text)
      let o = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 100, log: LogLines().log)
      #expect(o == TakeOver.Outcome(), "\(text)")
      #expect(try FS.readText(w.pidFile) == String(getpid()))
    }
    FS.rm(w.pidFile)
    #expect(try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, log: LogLines().log) == TakeOver.Outcome(), "no pid file")
    #expect(FS.exists(w.pidFile))
  }

  @Test("shutdown releases the pid file only while it still names us")
  func release() throws {
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let pidFile = TakeOver.pidFile(stateDir: root.paths.stateDir)
    try FS.writeFile(pidFile, "999999")
    TakeOver.release(pidFile: pidFile)
    #expect(FS.exists(pidFile), "a newer bot took over: its file stays")
    try FS.writeFile(pidFile, String(getpid()))
    TakeOver.release(pidFile: pidFile)
    #expect(!FS.exists(pidFile))
  }
}
