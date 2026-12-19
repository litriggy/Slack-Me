// Process control for the supervisor (Supervisor.swift) and the setup's onboard runs (SetupClaude.swift), in plain
// Darwin: no AppKit and no app state, so a probe program can compile this file on its own.

import Darwin
import Foundation

struct SpawnError: Error, CustomStringConvertible {
  let what: String
  let code: Int32
  var description: String { "\(what): \(String(cString: strerror(code)))" }
}

// Two private libSystem calls (Chromium, LLDB and Qt Creator use the same ones), looked up at run time. If a future
// macOS drops them, spawning still works; only the privacy attribution described below changes.
private let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
private typealias DisclaimFn = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
private let disclaimFn = dlsym(rtldDefault, "responsibility_spawnattrs_setdisclaim").map { unsafeBitCast($0, to: DisclaimFn.self) }
private let responsibleFn = dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid").map { unsafeBitCast($0, to: ResponsibleFn.self) }

/// The process macOS charges `pid`'s privacy (TCC) requests to; nil if the call is unavailable.
func responsiblePid(_ pid: pid_t) -> pid_t? { responsibleFn.map { $0(pid) } }

/// Starts argv[0] (an absolute path) as the leader of a NEW process group (pgid = its pid):
/// - stdin /dev/null; stdout and stderr appended to `logPath` through a plain file, never a pipe, so the child cannot
///   hit EPIPE when this app exits or crashes;
/// - exactly `env`, in `cwd`, every other descriptor closed, signal dispositions and mask reset (the app ignores
///   USR1/USR2/INFO for its test hooks; the child must not inherit that);
/// - `disclaim`: the child is its own responsible process for privacy prompts, as it was when launchd started it,
///   not this ad-hoc-signed app whose identity changes with every rebuild.
func spawnInOwnGroup(_ argv: [String], cwd: String, env: [String: String], logPath: String, disclaim: Bool = true) throws -> pid_t {
  let logFd = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
  guard logFd >= 0 else { throw SpawnError(what: logPath, code: errno) }
  defer { close(logFd) }
  return try spawnGroupLeader(argv, cwd: cwd, env: env, stdout: logFd, stderr: logFd, disclaim: disclaim)
}

/// Starts argv[0] the same way (a NEW process group, stdin /dev/null, exactly `env`, in `cwd`, every other descriptor
/// closed, signals reset), with stdout and stderr on two pipes instead of a log: their read ends are returned
/// (close-on-exec here), for the caller to read to their end and to reap the child. Not disclaimed: a privacy prompt the
/// child raises (a folder scan) is the app's, the program the owner is using.
func spawnPiped(_ argv: [String], cwd: String, env: [String: String]) throws -> (pid: pid_t, out: Int32, err: Int32) {
  var o: [Int32] = [-1, -1], e: [Int32] = [-1, -1]
  guard pipe(&o) == 0 else { throw SpawnError(what: "pipe", code: errno) }
  guard pipe(&e) == 0 else {
    let code = errno
    close(o[0])
    close(o[1])
    throw SpawnError(what: "pipe", code: code)
  }
  _ = fcntl(o[0], F_SETFD, FD_CLOEXEC)
  _ = fcntl(e[0], F_SETFD, FD_CLOEXEC)
  defer {  // the child has its own copies of the write ends
    close(o[1])
    close(e[1])
  }
  do {
    let pid = try spawnGroupLeader(argv, cwd: cwd, env: env, stdout: o[1], stderr: e[1], disclaim: false)
    return (pid, o[0], e[0])
  } catch {
    close(o[0])
    close(e[0])
    throw error
  }
}

private func spawnGroupLeader(_ argv: [String], cwd: String, env: [String: String], stdout: Int32, stderr: Int32, disclaim: Bool) throws -> pid_t {
  var fa: posix_spawn_file_actions_t?
  posix_spawn_file_actions_init(&fa)
  defer { posix_spawn_file_actions_destroy(&fa) }
  posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
  posix_spawn_file_actions_adddup2(&fa, stdout, 1)
  posix_spawn_file_actions_adddup2(&fa, stderr, 2)
  posix_spawn_file_actions_addchdir_np(&fa, cwd)

  var attr: posix_spawnattr_t?
  posix_spawnattr_init(&attr)
  defer { posix_spawnattr_destroy(&attr) }
  posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
  posix_spawnattr_setpgroup(&attr, 0)  // 0: a new group whose id is the child's pid
  var none = sigset_t()
  sigemptyset(&none)
  posix_spawnattr_setsigmask(&attr, &none)
  var all = sigset_t()
  sigfillset(&all)
  posix_spawnattr_setsigdefault(&attr, &all)
  if disclaim, let f = disclaimFn { _ = f(&attr, 1) }

  let cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
  let cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
  defer {
    cArgs.forEach { free($0) }
    cEnv.forEach { free($0) }
  }
  var pid: pid_t = 0
  let rc = posix_spawn(&pid, argv[0], &fa, &attr, cArgs, cEnv)
  guard rc == 0 else { throw SpawnError(what: argv[0], code: rc) }
  return pid
}

/// A process's argument list (KERN_PROCARGS2: our own user's processes, no entitlement needed).
func processArgs(_ pid: pid_t) -> [String]? {
  var argmax: Int32 = 0
  var size = MemoryLayout<Int32>.size
  var mibMax: [Int32] = [CTL_KERN, KERN_ARGMAX]
  guard sysctl(&mibMax, 2, &argmax, &size, nil, 0) == 0, argmax > 0 else { return nil }
  var buf = [UInt8](repeating: 0, count: Int(argmax))
  var len = buf.count
  var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
  guard sysctl(&mib, 3, &buf, &len, nil, 0) == 0, len > 4 else { return nil }
  let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
  var i = 4
  while i < len && buf[i] != 0 { i += 1 }  // the executable path
  while i < len && buf[i] == 0 { i += 1 }  // its padding
  var args: [String] = []
  while args.count < argc && i < len {
    let start = i
    while i < len && buf[i] != 0 { i += 1 }
    args.append(String(decoding: buf[start..<i], as: UTF8.self))
    i += 1
  }
  return args
}

func isAlive(_ pid: pid_t) -> Bool { pid > 1 && kill(pid, 0) == 0 }

/// Whether any process is left in group `pgid`.
func groupAlive(_ pgid: pid_t) -> Bool { pgid > 1 && kill(-pgid, 0) == 0 }

/// Signals a process group the supervisor started (pgid = the pid it spawned), as launchd does for its jobs. A pid is
/// never reused while a group of that id still has members, so this cannot reach an unrelated process. Never our own
/// group.
@discardableResult
func signalGroup(_ pgid: pid_t, _ sig: Int32) -> Bool {
  guard pgid > 1, pgid != getpgrp() else { return false }
  return kill(-pgid, sig) == 0
}

/// The pids in group `pgid` (tests and logs).
func groupMembers(_ pgid: pid_t) -> [pid_t] {
  let n = proc_listallpids(nil, 0)
  guard n > 0 else { return [] }
  var list = [pid_t](repeating: 0, count: Int(n) + 64)
  let got = proc_listallpids(&list, Int32(list.count * MemoryLayout<pid_t>.size))
  return list.prefix(Int(max(got, 0))).filter { $0 > 0 && getpgid($0) == pgid }
}

/// "종료 코드 1", "신호 9" from a waitpid status.
func exitText(_ status: Int32) -> String {
  let sig = status & 0x7f
  return sig == 0 ? "종료 코드 \((status >> 8) & 0xff)" : "신호 \(sig)"
}

/// Seconds before the next start after `n` quick exits in a row: 1 s, then 2, 4, 8 … up to 5 minutes.
func backoff(_ n: Int) -> Double { n <= 0 ? 1 : min(300, pow(2, Double(min(n, 9)))) }
