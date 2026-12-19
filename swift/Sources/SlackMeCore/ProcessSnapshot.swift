// What the kernel says about another process, for the takeover guard: owner, start time, executable, argv, environment
// and working directory — read with sysctl (KERN_PROC_PID, KERN_PROCARGS2) and proc_pidinfo, never by parsing `ps`
// text (argument and variable boundaries are exact here; a data root path may hold spaces).
//
// macOS shows another process's argv and environment only to its own user, and hides the environment of platform
// (Apple-signed system) binaries entirely: `env` is then nil — "not readable", never "empty".
import Darwin
import Foundation
import SlackMeKit

public struct ProcessSnapshot: Sendable, Equatable {
  public var pid: Int32
  public var uid: UInt32
  /// p_comm, the short command name (≤ 16 bytes; readable for any user's process).
  public var comm: String
  /// Start time in µs since 1970: a pid reused by another program has a different one.
  public var startedUs: Int64
  /// KERN_PROCARGS2's executable path (nil: not readable).
  public var executable: String?
  /// argv including argv[0] (nil: not readable).
  public var argv: [String]?
  /// nil: not readable (another user's process, a platform binary, or a process started with no environment at all).
  public var env: [String: String]?
  /// The working directory (nil: not readable).
  public var cwd: String?

  public init(
    pid: Int32, uid: UInt32, comm: String, startedUs: Int64, executable: String?, argv: [String]?, env: [String: String]?, cwd: String?
  ) {
    self.pid = pid
    self.uid = uid
    self.comm = comm
    self.startedUs = startedUs
    self.executable = executable
    self.argv = argv
    self.env = env
    self.cwd = cwd
  }

  /// The process `pid` as it is now; nil when there is no such process, or it has exited and only its kernel entry is
  /// left for a parent that has not reaped it (a zombie: no argv or env to read, nothing that runs — TS reads it as no
  /// bot too).
  public static func read(_ pid: Int32) -> ProcessSnapshot? {
    guard pid > 0, let basic = kinfo(pid) else { return nil }
    let args = procArgs(pid)
    return ProcessSnapshot(
      pid: pid, uid: basic.uid, comm: basic.comm, startedUs: basic.startedUs, executable: args?.executable, argv: args?.argv,
      env: args?.env, cwd: cwd(pid))
  }

  /// Owner, short name and start time (KERN_PROC_PID); nil for a zombie.
  static func kinfo(_ pid: Int32) -> (uid: UInt32, comm: String, startedUs: Int64)? {
    var kp = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size, kp.kp_proc.p_pid == pid else { return nil }
    guard Int32(kp.kp_proc.p_stat) != SZOMB else { return nil }  // exited, not yet reaped: gone
    let comm = withUnsafeBytes(of: kp.kp_proc.p_comm) { raw -> String in
      let bytes = raw.prefix { $0 != 0 }
      return String(decoding: bytes, as: UTF8.self)
    }
    let t = kp.kp_proc.p_starttime
    return (kp.kp_eproc.e_ucred.cr_uid, comm, Int64(t.tv_sec) * 1_000_000 + Int64(t.tv_usec))
  }

  /// KERN_PROCARGS2: argc, the executable path, padding, argv[argc], then the environment up to an empty string.
  static func procArgs(_ pid: Int32) -> (executable: String, argv: [String], env: [String: String]?)? {
    var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
    var argmax: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard sysctl(&mib, 2, &argmax, &size, nil, 0) == 0, argmax > 0 else { return nil }
    var buf = [UInt8](repeating: 0, count: Int(argmax))
    mib = [CTL_KERN, KERN_PROCARGS2, pid]
    size = buf.count
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
    return parseProcArgs(Array(buf[0..<size]))
  }

  /// The KERN_PROCARGS2 layout (pure; tests feed it bytes).
  static func parseProcArgs(_ buf: [UInt8]) -> (executable: String, argv: [String], env: [String: String]?)? {
    guard buf.count > 4 else { return nil }
    let argc = Int(Int32(littleEndian: buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
    var i = 4
    func string() -> String? {
      guard i < buf.count else { return nil }
      let start = i
      while i < buf.count && buf[i] != 0 { i += 1 }
      let s = String(decoding: buf[start..<i], as: UTF8.self)
      i += 1  // the NUL
      return s
    }
    guard argc >= 0, let exe = string() else { return nil }
    while i < buf.count && buf[i] == 0 { i += 1 }  // padding after the executable path
    var argv: [String] = []
    for _ in 0..<argc {
      guard let a = string() else { return nil }
      argv.append(a)
    }
    var env: [String: String] = [:]
    var any = false
    while i < buf.count && buf[i] != 0, let e = string() {
      any = true
      guard let eq = e.firstIndex(of: "=") else { continue }
      let k = String(e[..<eq])
      if env[k] == nil { env[k] = String(e[e.index(after: eq)...]) }  // getenv: the first one
    }
    return (exe, argv, any ? env : nil)
  }

  /// The working directory (PROC_PIDVNODEPATHINFO).
  static func cwd(_ pid: Int32) -> String? {
    var info = proc_vnodepathinfo()
    let want = Int32(MemoryLayout<proc_vnodepathinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, want) == want else { return nil }
    let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw -> String in
      String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
    return path.isEmpty ? nil : path
  }
}

/// realpath(3), else the path as given (normalised): two paths name the same folder only when this says so.
public func canonicalPath(_ p: String) -> String {
  guard let r = realpath(p, nil) else { return JSPath.normalize(p) }
  defer { free(r) }
  return String(cString: r)
}
