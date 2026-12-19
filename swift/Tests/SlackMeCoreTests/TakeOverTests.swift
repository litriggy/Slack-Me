// TakeOver with dummy processes this test spawns itself in temp dirs (never the owner's bot or app). The look-alikes are
// compiled with cc (Xcode CLT) and named `node` / `slackme-bot`: macOS shows another process's environment only for
// non-platform binaries, so a /bin/sh look-alike could never prove its data root. Covered (wave 2 guard): a TS bot for
// our data root by cwd and by SLACKME_DATA_ROOT; a TS bot for another root; a Swift bot by --data-root and by env, for
// ours and another root; an unreadable environment (refuse to start); a stubborn bot (SIGKILL); a pid reused between
// the look and the signal; another user's process; non-bots and bad pid files.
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

/// A scratch world: a data root (also the TS look-alike's code root: src/poll.ts under it), another root, a bin dir.
private struct World {
  let root: TempDataRoot
  let other: String
  let bin: String
  init() throws {
    root = try TempDataRoot(copyFixture: false)
    other = JSPath.join(root.base, "other root")
    bin = JSPath.join(root.base, "bin")
    try FS.mkdirp(JSPath.join(root.paths.dataRoot, "src"))
    try FS.mkdirp(JSPath.join(other, "src"))
    try FS.writeFile(JSPath.join(root.paths.dataRoot, "src", "poll.ts"), "")
    try FS.writeFile(JSPath.join(other, "src", "poll.ts"), "")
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
      guard let r = TakeOver.identify(s) else { return nil }
      switch r.root {
      case let .known(p): return "\(r.kind.rawValue) \(p)"
      case .unknown: return "\(r.kind.rawValue) ?"
      }
    }
    // TS: SLACKME_DATA_ROOT from its env (relative → its cwd), else the code root its script is in
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "--import", "tsx", "src/poll.ts"])) == "poll.ts /code")
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "--import", "tsx", "./src/poll.ts"])) == "poll.ts /code")
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "/x/y/src/poll.ts"], cwd: nil)) == "poll.ts /x/y", "absolute: no cwd needed")
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "src/poll.ts"], env: ["SLACKME_DATA_ROOT": "/d r"])) == "poll.ts /d r")
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "src/poll.ts"], env: ["SLACKME_DATA_ROOT": "rel"])) == "poll.ts /code/rel")
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "src/poll.ts"], env: ["SLACKME_DATA_ROOT": ""])) == "poll.ts /code", "empty = unset (TS truthiness)")
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "src/poll.ts"], env: nil)) == "poll.ts ?", "env not readable: unknown, never the cwd")
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "src/poll.ts"], cwd: nil)) == "poll.ts ?", "relative script without a cwd")
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "src/poll.ts.bak"])) == nil)
    #expect(id(snap(exe: "/n/bin/node", argv: ["node", "-e", "x", "--", "notsrc/poll.ts"])) == nil)
    #expect(id(snap(exe: "/usr/bin/vim", argv: ["vim", "src/poll.ts"])) == nil, "not node: never a TS bot")
    #expect(id(snap(exe: "/bin/bash", argv: ["/bin/sh", "-c", "read x", "src/poll.ts"])) == nil)
    // Swift: --data-root (relative → its cwd) wins over SLACKME_DATA_ROOT; only `run` (or no command) is a poller
    #expect(id(snap(exe: "/A.app/Contents/MacOS/slackme-bot", argv: ["slackme-bot", "run", "--data-root", "/d"])) == "slackme-bot /d")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "--data-root=rel", "run"], env: ["SLACKME_DATA_ROOT": "/e"])) == "slackme-bot /code/rel")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot"], env: ["SLACKME_DATA_ROOT": "/e"])) == "slackme-bot /e")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run"])) == "slackme-bot ?", "no root named")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run"], env: nil)) == "slackme-bot ?")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "run", "--data-root"])) == "slackme-bot ?")
    #expect(id(snap(exe: "/b/slackme-bot", argv: ["slackme-bot", "ask", "x"], env: ["SLACKME_DATA_ROOT": "/e"])) == nil)
    #expect(id(snap(exe: "/b/slackme-bot-old", argv: ["slackme-bot-old", "run", "--data-root", "/d"])) == nil)
    #expect(id(snap(exe: "/b/slackme-guard", argv: ["slackme-guard", "send", "--data-root", "/d"])) == nil)
    // argv not readable: the kernel's short name only
    #expect(id(snap(exe: nil, argv: nil, comm: "node")) == "poll.ts ?")
    #expect(id(snap(exe: nil, argv: nil, comm: "slackme-bot")) == "slackme-bot ?")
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

  @Test("switch-over: a TS bot for our data root (by its cwd) is stopped with SIGTERM; the pid file becomes ours")
  func tsByCwd() async throws {
    let w = try World()
    defer { w.remove() }
    let node = try await Dummy.compile("node", in: w.bin)
    let p = try await Dummy.spawn(node, ["--import", "tsx", "src/poll.ts"], env: ["PATH": "/usr/bin:/bin", "HOME": w.root.base], cwd: w.data)
    #expect(ProcessSnapshot.read(p.pid)?.env?["HOME"] == w.root.base, "the dummy's environment is readable")
    try FS.writeFile(w.pidFile, "\(p.pid)\n")
    let logs = LogLines()
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, log: logs.log)
    let r = await finished(p)
    #expect(out == TakeOver.Outcome(previous: p.pid, stopped: true))
    #expect(r.signal == SIGTERM)
    #expect(try FS.readText(w.pidFile) == String(getpid()))
    #expect(logs.lines == ["[boot] 이전 poll.ts(\(p.pid))를 종료하고 이어받음"])
  }

  @Test("switch-over: a TS bot whose SLACKME_DATA_ROOT is ours is stopped, wherever it runs from")
  func tsByEnv() async throws {
    let w = try World()
    defer { w.remove() }
    let node = try await Dummy.compile("node", in: w.bin)
    let p = try await Dummy.spawn(node, ["--import", "tsx", "src/poll.ts"], env: ["PATH": "/usr/bin:/bin", "SLACKME_DATA_ROOT": w.data], cwd: w.other)
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, log: LogLines().log)
    let r = await finished(p)
    #expect(out.stopped && r.signal == SIGTERM)
  }

  @Test("a copied poll.pid: the TS bot of another data root keeps running; we record our pid and start")
  func tsOtherRoot() async throws {
    let w = try World()
    defer { w.remove() }
    let node = try await Dummy.compile("node", in: w.bin)
    let p = try await Dummy.spawn(node, ["--import", "tsx", "src/poll.ts"], env: ["PATH": "/usr/bin:/bin"], cwd: w.other)
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let logs = LogLines()
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: logs.log)
    try? await Task.sleep(for: .milliseconds(100))
    #expect(alive(p.pid), "another data root's bot is never signalled")
    #expect(out.previous == p.pid && !out.stopped && !out.refuseToStart && out.leftAlone != nil)
    #expect(try FS.readText(w.pidFile) == String(getpid()))
    let other = canonicalPath(w.other)
    #expect(logs.lines == ["[boot] poll.pid의 poll.ts(\(p.pid))는 다른 데이터 폴더(\(other))의 봇이라 그대로 둠"])
    _ = await finished(p)
  }

  @Test("a Swift bot: --data-root ours → stopped; another root → left running")
  func swiftByArg() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: JSPath.join(w.bin, "App Name.app", "Contents", "MacOS"))
    let mine = try await Dummy.spawn(bot, ["run", "--data-root", w.data], env: ["PATH": "/usr/bin:/bin"], cwd: "/")
    let theirs = try await Dummy.spawn(bot, ["run", "--data-root", w.other], env: ["PATH": "/usr/bin:/bin"], cwd: "/")
    try FS.writeFile(w.pidFile, "\(theirs.pid)")
    let left = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: LogLines().log)
    #expect(!left.stopped && left.leftAlone != nil && !left.refuseToStart)
    try FS.writeFile(w.pidFile, "\(mine.pid)")
    let logs = LogLines()
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, log: logs.log)
    let r = await finished(mine)
    #expect(out.stopped && r.signal == SIGTERM)
    #expect(logs.lines == ["[boot] 이전 slackme-bot(\(mine.pid))를 종료하고 이어받음"])
    #expect(alive(theirs.pid))
    _ = await finished(theirs)
  }

  @Test("a Swift bot named by SLACKME_DATA_ROOT (no --data-root) is stopped")
  func swiftByEnv() async throws {
    let w = try World()
    defer { w.remove() }
    let bot = try await Dummy.compile("slackme-bot", in: w.bin)
    let p = try await Dummy.spawn(bot, ["run"], env: ["PATH": "/usr/bin:/bin", "SLACKME_DATA_ROOT": w.data], cwd: "/")
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, log: LogLines().log)
    let r = await finished(p)
    #expect(out.stopped && r.signal == SIGTERM)
  }

  @Test("a bot whose data root cannot be read (no readable environment): left running, we do not start, the pid file stays")
  func unknownRoot() async throws {
    let w = try World()
    defer { w.remove() }
    let node = try await Dummy.compile("node", in: w.bin)
    let p = try await Dummy.spawn(node, ["--import", "tsx", "src/poll.ts"], env: [:], cwd: w.data)
    #expect(ProcessSnapshot.read(p.pid)?.env == nil, "started with no environment at all: nothing to read")
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let logs = LogLines()
    let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: logs.log)
    try? await Task.sleep(for: .milliseconds(100))
    #expect(alive(p.pid))
    #expect(out.refuseToStart && !out.stopped)
    #expect(try FS.readText(w.pidFile) == "\(p.pid)", "the pid file is left as it was")
    #expect(logs.lines == ["[boot] poll.pid의 poll.ts(\(p.pid))는 어느 데이터 폴더의 봇인지 알 수 없음 (환경 변수를 읽을 수 없음) — 그대로 두고 시작하지 않음"])
    _ = await finished(p)
  }

  @Test("C1: the bot's main exits 1 before anything is built when poll.pid's bot cannot be placed; that bot keeps running")
  func mainRefuses() async throws {
    let w = try World()
    defer { w.remove() }
    let node = try await Dummy.compile("node", in: w.bin)
    let p = try await Dummy.spawn(node, ["--import", "tsx", "src/poll.ts"], env: [:], cwd: w.data)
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
    for name in ["node", "slackme-bot"] {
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
    let node = try await Dummy.compile("node", in: w.bin, stubborn: true)
    let p = try await Dummy.spawn(node, ["--import", "tsx", "src/poll.ts"], env: ["PATH": "/usr/bin:/bin"], cwd: w.data)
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
    let node = try await Dummy.compile("node", in: w.bin)
    let p = try await Dummy.spawn(node, ["--import", "tsx", "src/poll.ts"], env: ["PATH": "/usr/bin:/bin"], cwd: w.data)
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
    let node = try await Dummy.compile("node", in: w.bin)
    let p = try await Dummy.spawn(node, ["--import", "tsx", "src/poll.ts"], env: ["PATH": "/usr/bin:/bin"], cwd: w.data)
    try FS.writeFile(w.pidFile, "\(p.pid)")
    let logs = LogLines()
    let foreign = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: logs.log) { pid in
      ProcessSnapshot.read(pid).map { var s = $0; s.uid &+= 1; return s }
    }
    #expect(!foreign.stopped && !foreign.refuseToStart && alive(p.pid))
    #expect(logs.lines == ["[boot] poll.pid의 pid \(p.pid)는 다른 사용자의 프로세스라 그대로 둠"])
    _ = await finished(p)

    for (exe, args) in [("/bin/sh", ["-c", "read x", "src/other.ts"]), ("/bin/sh", ["-c", "read x", "src/poll.ts"])] {
      let other = try ProcessRunner.start(ProcessSpec(exe, args, environment: ["PATH": "/bin:/usr/bin"], cwd: w.data, registry: nil))
      try? await Task.sleep(for: .milliseconds(150))
      try FS.writeFile(w.pidFile, "\(other.pid)")
      let out = try await TakeOver.run(pidFile: w.pidFile, dataRoot: w.data, waitMs: 300, log: LogLines().log)
      #expect(out == TakeOver.Outcome(previous: other.pid, stopped: false), "\(args): a shell is never a bot")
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
