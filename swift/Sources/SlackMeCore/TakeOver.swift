// The takeover: a single instance. Two pollers sharing state/ would double-answer and could race on approvals, so a
// new bot takes over: it stops the bot state/poll.pid names, then records itself.
//
// The bot is stopped only when it is PROVABLY a bot for OUR data root (a copied data root carries the live bot's
// poll.pid). A bot is slackme-bot running `run` (the executable from the kernel, not its name in ps); its data root is
// its --data-root argument, else SLACKME_DATA_ROOT from its environment. Relative paths resolve against its working
// directory; both sides are compared as real paths.
//   same root        → stopped (SIGTERM, up to waitMs, then SIGKILL — each signal only while the pid still names the
//                      process that was inspected)
//   another root     → left running, logged; we record our pid and start (it serves another data root)
//   undeterminable   → left running, logged, and we do NOT start (two pollers that might share one state dir is the
//                      worse failure); the pid file is left as it was
// A process of another user, or anything that is not a bot, is left alone.
import Darwin
import Foundation
import SlackMeKit

public enum TakeOver {
  /// What happened.
  public struct Outcome: Sendable, Equatable {
    /// The other pid the file named (nil: no file, not a pid, or ours).
    public var previous: Int32?
    /// It was a bot for our data root and it was stopped.
    public var stopped: Bool
    /// A bot left running, and why (another data root, or its data root could not be determined).
    public var leftAlone: String?
    /// Do not start: the pid file names a bot whose data root could not be determined (the pid file is unchanged).
    public var refuseToStart: Bool
    public init(previous: Int32? = nil, stopped: Bool = false, leftAlone: String? = nil, refuseToStart: Bool = false) {
      self.previous = previous
      self.stopped = stopped
      self.leftAlone = leftAlone
      self.refuseToStart = refuseToStart
    }
  }

  /// A bot's data root as far as it can be proven.
  public enum Root: Sendable, Equatable {
    case known(String)
    case unknown(String)
  }

  /// The pid file of a state dir.
  public static func pidFile(stateDir: String) -> String { JSPath.join(stateDir, "poll.pid") }

  /// The file's pid when it is a usable one: a positive integer (0, negatives, fractions and junk are not).
  public static func parsePid(_ text: String) -> Int32? {
    let n = jsNumber(jsTrim(text))
    guard n.isFinite, n == n.rounded(.towardZero), n > 0, n <= Double(Int32.max) else { return nil }
    return Int32(n)
  }

  /// The data root the bot `p` provably serves; nil when it is not a bot (left alone without a word).
  public static func identify(_ p: ProcessSnapshot) -> Root? {
    guard let exe = p.executable, let argv = p.argv else {
      // argv not readable: only the kernel's short name is left
      return p.comm == "slackme-bot" ? .unknown("명령줄을 읽을 수 없음") : nil
    }
    guard JSPath.basename(exe) == "slackme-bot" else { return nil }
    guard let launch = try? LaunchArgs.parse(Array(argv.dropFirst())) else { return .unknown("--data-root를 읽을 수 없음") }
    guard launch.command == "run" else { return nil }  // ask, doctor, …: a one-off command, not a poller
    if let r = launch.dataRoot { return resolve(r, cwd: p.cwd) }
    guard let env = p.env else { return .unknown("환경 변수를 읽을 수 없음") }
    guard let r = env["SLACKME_DATA_ROOT"], !r.isEmpty else { return .unknown("데이터 폴더가 지정되지 않음") }
    return resolve(r, cwd: p.cwd)
  }

  /// A path as the target resolves it (relative → against its cwd).
  static func resolve(_ path: String, cwd: String?) -> Root {
    if JSPath.isAbsolute(path) { return .known(JSPath.normalize(path)) }
    guard let cwd else { return .unknown("작업 폴더를 읽을 수 없음") }
    return .known(JSPath.resolve([path], cwd: cwd))
  }

  /// Both name the same folder (real paths).
  public static func sameRoot(_ a: String, _ b: String) -> Bool { canonicalPath(a) == canonicalPath(b) }

  /// Takes over from the bot `pidFile` names when it serves `dataRoot`, then writes our pid (not when the outcome says
  /// refuseToStart). Never signals anything that is not provably such a bot, never pid ≤ 0, never ourselves.
  public static func run(
    pidFile: String, dataRoot: String, selfPid: Int32 = getpid(), selfUid: UInt32 = getuid(), waitMs: Int = 5000, log: CoreLog = .standard,
    inspect: @Sendable (Int32) -> ProcessSnapshot? = { ProcessSnapshot.read($0) }
  ) async throws -> Outcome {
    var outcome = Outcome()
    if let text = try? FS.readText(pidFile), let old = parsePid(text), old != selfPid {
      outcome.previous = old
      if let snap = inspect(old) {
        if snap.uid != selfUid {
          // Not ours to stop (and macOS would not let us read or signal it); it cannot be a bot we started.
          if identify(snap) != nil { log.write("boot", "poll.pid의 pid \(old)는 다른 사용자의 프로세스라 그대로 둠") }
        } else if let root = identify(snap) {
          switch root {
          case let .known(theirs) where sameRoot(theirs, dataRoot):
            outcome.stopped = await stop(snap, inspect: inspect, waitMs: waitMs)
            if outcome.stopped { log.write("boot", "이전 slackme-bot(\(old))를 종료하고 이어받음") }
          case let .known(theirs):
            let why = "다른 데이터 폴더(\(theirs))의 봇"
            log.write("boot", "poll.pid의 slackme-bot(\(old))는 \(why)이라 그대로 둠")
            outcome.leftAlone = why
          case let .unknown(reason):
            let why = "어느 데이터 폴더의 봇인지 알 수 없음 (\(reason))"
            log.write("boot", "poll.pid의 slackme-bot(\(old))는 \(why) — 그대로 두고 시작하지 않음")
            outcome.leftAlone = why
            outcome.refuseToStart = true
            return outcome
          }
        }
      }
    }
    try FS.mkdirp(JSPath.dirname(pidFile))
    try FS.writeFile(pidFile, String(selfPid))
    return outcome
  }

  /// SIGTERM, wait up to waitMs for it to go, then SIGKILL if it is still there. Each signal only while the pid still
  /// names the process that was inspected (same start time): a pid reused meanwhile is never signalled.
  static func stop(_ snap: ProcessSnapshot, inspect: (Int32) -> ProcessSnapshot?, waitMs: Int) async -> Bool {
    let pid = snap.pid
    func same() -> Bool { inspect(pid)?.startedUs == snap.startedUs }
    guard same() else { return false }
    kill(pid, SIGTERM)
    let until = Date().addingTimeInterval(Double(waitMs) / 1000)
    while Date() < until {
      if kill(pid, 0) != 0 || !same() { return true }  // gone
      try? await Task.sleep(for: .milliseconds(200))
    }
    if same() { kill(pid, SIGKILL) }
    return true
  }

  /// On shutdown: remove the pid file if it still names us (a newer bot may have taken over).
  public static func release(pidFile: String, selfPid: Int32 = getpid()) {
    if let text = try? FS.readText(pidFile), jsStrictEquals(jsTrim(text), String(selfPid)) { FS.rm(pidFile) }
  }
}
