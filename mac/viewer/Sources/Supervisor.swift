// The app runs the whole system. When it starts, it starts the bot (node src/poll.ts, or slackme-bot) and the Slack-notification
// watcher (its watcher app); it restarts either one when it stops; 종료 stops both. One login item instead of three
// LaunchAgents.
//
// - The bot leads its own process group, so when launchd restarts this app (a crash, a redeploy) the bot keeps
//   running: the next start finds it through state/poll.pid and takes it over.
// - When the bot exits, whatever it left in its group (claude -p, the review worker) is stopped with it, as launchd did.
// - The watcher is opened through LaunchServices from its own path, so macOS still sees it as itself and its Full Disk
//   Access grant holds. It is found with libproc (a copy launchd started is invisible to LaunchServices).
// - While an old LaunchAgent is installed (before the switch, or after a rollback) the app only watches.
// - Until setup has written the data root's config, nothing runs (the app shows its setup page instead).
// - Test runs (snapshots, fixtures, --supervise-test) never touch the real bot: see Supervisor.live().

import AppKit
import Darwin
import os

private let slog = Logger(subsystem: AppInfo.bundleID, category: "supervisor")

/// What the status page says about the app's own supervision; nil when there is nothing to say. Main thread only.
struct SupervisorNote {
  let value: String
  let level: Level
  var detail: String = ""
}
var supervisorNote: SupervisorNote?

/// How a dev build starts the bot: its checkout's config/bot-launch.json {"node": …, "path": …}, else the newest nvm
/// node, else Homebrew's. A shared build uses its own node or slackme-bot (AppPaths.botCommand). The Swift bot:
/// {"engine": "swift", "bin": "<…>/slackme-bot", "path": …} (it runs no Node, so "node" is not needed; one left in an
/// older file is ignored). No "engine": node, exactly as before (the rollback).
struct BotLaunch: Decodable, Equatable {
  let node: String
  let path: String
  /// "swift" runs `bin`; anything else (or absent) runs node src/poll.ts.
  var engine: String? = nil
  /// slackme-bot (slackme-save and slackme-guard sit beside it).
  var bin: String? = nil

  init(node: String, path: String, engine: String? = nil, bin: String? = nil) {
    self.node = node
    self.path = path
    self.engine = engine
    self.bin = bin
  }

  private enum Keys: String, CodingKey { case node, path, engine, bin }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    engine = try c.decodeIfPresent(String.self, forKey: .engine)
    bin = try c.decodeIfPresent(String.self, forKey: .bin)
    // node and path stay required for the node engine (as before); the Swift engine needs neither.
    if engine == "swift" {
      node = try c.decodeIfPresent(String.self, forKey: .node) ?? ""
      path = try c.decodeIfPresent(String.self, forKey: .path) ?? BotLaunch.defaultPath(home: NSHomeDirectory())
    } else {
      node = try c.decode(String.self, forKey: .node)
      path = try c.decode(String.self, forKey: .path)
    }
  }

  /// The PATH a launch without one gets (the nvm fallback's, without a node folder).
  static func defaultPath(home: String) -> String { "\(home)/.local/bin:/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin" }

  static let file = AppPaths.codeRoot.map { URL(fileURLWithPath: $0).appendingPathComponent("config/bot-launch.json") }

  /// The file as configured, nothing filled in.
  static func configured() -> BotLaunch? {
    file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(BotLaunch.self, from: $0) }
  }

  /// nil: no node anywhere. `fallback`: the configured node is gone (an nvm upgrade) and another one is used. The Swift
  /// engine is returned as configured (it needs no node to start).
  static func resolve() -> (launch: BotLaunch, fallback: Bool)? {
    let fm = FileManager.default
    let configured = configured()
    if let c = configured, c.engine == "swift" { return (c, false) }
    if let c = configured, fm.isExecutableFile(atPath: c.node) { return (c, false) }
    let home = NSHomeDirectory()
    let nvm = home + "/.nvm/versions/node"
    let versions = ((try? fm.contentsOfDirectory(atPath: nvm)) ?? []).filter { $0.hasPrefix("v") }
      .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    let candidates = versions.map { "\(nvm)/\($0)/bin/node" } + ["/opt/homebrew/bin/node", "/usr/local/bin/node"]
    guard let node = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else { return nil }
    let dir = (node as NSString).deletingLastPathComponent
    return (BotLaunch(node: node, path: "\(dir):\(home)/.local/bin:/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin"), configured != nil)
  }
}

/// The bot's environment: the app's own (launchd gives both the same set: HOME, USER, SHELL, TMPDIR, SSH_AUTH_SOCK …)
/// with PATH from BotLaunch, minus the test overrides (SLACKME_TEST_*) and the app's own launchd job name.
func botEnvironment(_ base: [String: String], path: String) -> [String: String] {
  var env = base.filter { !$0.key.hasPrefix("SLACKME_TEST_") && $0.key != "XPC_SERVICE_NAME" }
  env["PATH"] = path
  return env
}

/// An old LaunchAgent that still runs the bot or the watcher (the build's SlackMeLegacyAgents labels; none by default):
/// its plist (it would load again at the next login), or, unless `quick`, a loaded job without one.
func legacyAgents(quick: Bool) -> String? {
  let dir = NSHomeDirectory() + "/Library/LaunchAgents/"
  for l in AppInfo.legacyAgents where FileManager.default.fileExists(atPath: dir + l + ".plist") { return "\(l).plist" }
  guard !quick else { return nil }
  for l in AppInfo.legacyAgents {
    // posix_spawn + a blocking waitpid: Process.waitUntilExit would spin the main run loop under us.
    guard let pid = try? spawnInOwnGroup(["/bin/launchctl", "print", "gui/\(getuid())/\(l)"], cwd: "/", env: [:], logPath: "/dev/null", disclaim: false)
    else { continue }
    var st: Int32 = 0
    waitpid(pid, &st, 0)
    if st == 0 { return l }
  }
  return nil
}

/// The watcher as this install runs it (AppPaths.watcherSpec).
struct WatcherSpec {
  let app: URL
  /// Its executable. A process is this watcher only on an exact match of it AND of the data root it was started for
  /// (isOurWatcher), so another install's watcher is never taken, tracked or stopped.
  let exe: String
  /// Passed when it is opened (--data-root, for a shared build).
  let args: [String]
  let dataRoot: String
  /// config watcher.enabled (즉시 깨우기, on unless set false).
  let enabled: Bool
}

/// What a Supervisor runs; the real app's comes from Supervisor.live(), --supervise-test builds a fake one.
struct SupervisedSetup {
  /// The bot's argv and env, resolved at every start; `note` is logged (e.g. a node fallback).
  var command: () throws -> (argv: [String], env: [String: String], note: String?)
  var cwd: String
  var logPath: String
  var pidFile: String
  var lockPath: String
  /// Whether `pid` is a running bot (poll.pid can name a dead or reused pid).
  var isBot: (pid_t) -> Bool
  /// Whether anything may run: false until setup has written the config (and while it is still saving the token).
  var ready: () -> Bool
  /// Read at every check; nil: no watcher (tests).
  var watcher: () -> WatcherSpec?
  var legacy: (_ quick: Bool) -> String?
}

@MainActor
final class Supervisor {
  enum Mode: String { case idle, legacy, secondary, active }
  private(set) var mode: Mode = .idle
  let setup: SupervisedSetup

  // The bot: one we started (waitpid reaps it) or one we found running (adopted).
  private(set) var botPid: pid_t?
  private var botLeadsGroup = false
  private var botStartedAt = Date.distantPast
  private var botSource: DispatchSourceProcess?
  private var quickExits = 0
  private var respawn: DispatchWorkItem?
  private var restarting = false
  private var stopping = false

  private(set) var watcherPid: pid_t?
  private var watcherSource: DispatchSourceProcess?
  private var watcherStartedAt = Date.distantPast
  private var watcherFailures = 0
  private var watcherNextTry = Date.distantPast
  private var watcherLaunching = false
  private var watcherLaunchAt = Date.distantPast

  /// A saved setting waiting for the bot to be idle (config is read once, at boot).
  private(set) var pendingRestart: String?

  private var timer: Timer?
  private var wakeObserver: NSObjectProtocol?
  private var lockFd: Int32 = -1
  private var lastLegacyCheck = Date.distantPast

  init(_ setup: SupervisedSetup) { self.setup = setup }

  func start() {
    guard mode == .idle else { return }
    if let why = setup.legacy(false) {
      goLegacy(why)
    } else if !takeLock() {
      mode = .secondary
      supervisorNote = SupervisorNote(value: "다른 \(AppInfo.name)가 관리 중", level: .neutral)
    } else {
      activate()
    }
    timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
      [weak self] _ in MainActor.assumeIsolated { self?.check() }
    }
  }

  /// Setup has just written the config: start now rather than at the next 10 s check.
  func kick() { check() }

  /// 봇 재시작: SIGTERM to its group; it starts again half a second after it exits.
  func restartBot() {
    guard mode == .active, !stopping else { return }
    guard let pid = botPid else {  // waiting out a backoff: start now
      respawn?.cancel()
      quickExits = 0
      startBot()
      return
    }
    restarting = true
    say("봇 재시작 요청")
    terminate(pid)
  }

  /// A saved config applies at the bot's next start: restart it as soon as nothing is in flight (a cut answer is never
  /// retried; a cut review costs one of its runs). Checked every 10 s.
  func restartWhenIdle(_ why: String) {
    guard mode == .active, !stopping else { return }
    pendingRestart = why
    say("\(why) → 봇이 쉴 때 다시 시작")
    restartIfIdle()
  }

  private func restartIfIdle() {
    guard let why = pendingRestart, mode == .active, !stopping, let pid = botPid, botIdle(pid) else { return }
    pendingRestart = nil
    say("\(why) 반영")
    restartBot()
  }

  /// Safe to restart: per the bot's own health.json (from THIS bot) nothing is busy and the next check is > 20 s away; no
  /// review is running or posting; no approved action is executing (a restart in the middle of one leaves it unknown
  /// whether it went through).
  private func botIdle(_ pid: pid_t) -> Bool {
    guard let h = Files.loadHealth(), h.pid == pid, h.busy == nil else { return false }
    if let next = h.next, next.at - Date().timeIntervalSince1970 * 1000 < 20_000 { return false }
    func items(_ file: String, _ key: String) -> [[String: Any]] {
      (try? Data(contentsOf: stateFile(file))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?[key] as? [[String: Any]] ?? []
    }
    if items("reviews.json", "jobs").contains(where: { ["running", "posting"].contains($0["status"] as? String ?? "") }) { return false }
    return !items("approvals.json", "approvals").contains { $0["status"] as? String == "executing" }
  }

  /// 종료: stops the watcher and the bot's whole group, then calls `done` (within about 9 s). Nothing restarts.
  /// `done` always runs on a LATER main-queue turn, never inside this call: the caller replies to AppKit's
  /// .terminateLater from it, and a reply sent before .terminateLater is returned would be lost (the app would hang).
  func stopAll(_ done: @escaping () -> Void) {
    let finish = { DispatchQueue.main.async { done() } }
    guard mode == .active else { return finish() }
    stopping = true
    respawn?.cancel()
    respawn = nil
    say("종료: 봇과 알림 감시를 멈춤")
    if let w = watcherPid { kill(w, SIGTERM) }
    guard let pid = botPid else { return finish() }  // between restarts: nothing running
    let group = botLeadsGroup
    terminate(pid)
    let deadline = Date().addingTimeInterval(9)
    func poll() {
      botMaybeExited(event: false)
      if botPid == nil && !(group && groupAlive(pid)) { return finish() }
      if Date() > deadline {
        if group { signalGroup(pid, SIGKILL) } else { kill(pid, SIGKILL) }
        say("종료: 제때 멈추지 않아 강제 종료")
        return finish()
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { MainActor.assumeIsolated { poll() } }
    }
    poll()
  }

  #if SLACKME_SELFTEST
  /// Lets go without stopping anything, as a crash of the app does (--supervise-test).
  func detach() {
    timer?.invalidate()
    timer = nil
    respawn?.cancel()
    respawn = nil
    botSource?.cancel()
    botSource = nil
    watcherSource?.cancel()
    watcherSource = nil
    releaseLock()
    mode = .idle
  }
  #endif

  // MARK: - Modes

  private func activate() {
    mode = .active
    supervisorNote = nil
    guard setup.ready() else { return }  // not set up yet: check() starts everything once the config exists
    if botPid == nil {
      if let pid = readPidFile(), setup.isBot(pid) { adopt(pid) } else { startBot() }
    }
    ensureWatcher()
  }

  private func goLegacy(_ why: String) {
    mode = .legacy
    lastLegacyCheck = Date()
    respawn?.cancel()
    respawn = nil
    releaseLock()
    supervisorNote = SupervisorNote(value: "예전 LaunchAgent가 실행", level: .neutral, detail: "\(why) · 앱은 지켜보기만 함")
    say("예전 LaunchAgent(\(why))가 있어 지켜보기만 함")
  }

  /// Every 10 s and after wake. Liveness comes from the pids we hold, never from poll.pid (the bot writes that only
  /// after tsx has loaded).
  private func check() {
    switch mode {
    case .idle:
      return
    case .legacy:
      botMaybeExited(event: false)  // still reap what we started before
      watcherMaybeExited(event: false)
      guard Date().timeIntervalSince(lastLegacyCheck) >= 60 else { return }
      lastLegacyCheck = Date()
      if setup.legacy(false) == nil, takeLock() {
        say("예전 LaunchAgent가 없어져 앱이 봇과 알림 감시를 맡음")
        activate()
      }
    case .secondary:
      if takeLock() { activate() }
    case .active:
      guard !stopping else { return }
      if let why = setup.legacy(true) { return goLegacy(why) }
      botMaybeExited(event: false)
      if botPid == nil, respawn == nil { startBot() }
      if botPid != nil, quickExits > 0, Date().timeIntervalSince(botStartedAt) > 30 {
        quickExits = 0
        supervisorNote = nil
      }
      watcherMaybeExited(event: false)
      ensureWatcher()
      restartIfIdle()
    }
  }

  // MARK: - The bot

  private func startBot() {
    respawn = nil
    guard mode == .active, !stopping, botPid == nil, setup.ready() else { return }
    // A bot started by hand took over (its takeOver() stopped ours): keep that one.
    if let pid = readPidFile(), setup.isBot(pid) { return adopt(pid) }
    do {
      let c = try setup.command()
      if let note = c.note { say(note) }
      let pid = try spawnInOwnGroup(c.argv, cwd: setup.cwd, env: c.env, logPath: setup.logPath)
      botPid = pid
      botLeadsGroup = true
      botStartedAt = Date()
      say("봇 시작 (pid \(pid))")
      watchBot(pid)
    } catch {
      quickExits += 1
      let delay = backoff(quickExits)
      supervisorNote = SupervisorNote(value: "봇 시작 실패", level: .bad, detail: "\(error) · \(Int(delay))초 뒤 다시 시도")
      say("봇 시작 실패: \(error) → \(Int(delay))초 뒤 다시 시도")
      scheduleBot(after: delay)
    }
  }

  private func adopt(_ pid: pid_t) {
    botPid = pid
    botLeadsGroup = getpgid(pid) == pid
    botStartedAt = Date()
    say("실행 중인 봇을 이어받음 (pid \(pid))")
    watchBot(pid)
  }

  private func watchBot(_ pid: pid_t) {
    botSource?.cancel()
    let s = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.botMaybeExited(event: true) } }
    s.resume()
    botSource = s
    botMaybeExited(event: false)  // it may have ended before the source was armed
  }

  /// `event`: the exit source fired (trusted for an adopted bot, whose zombie launchd reaps a moment later).
  private func botMaybeExited(event: Bool) {
    guard let pid = botPid else { return }
    var status: Int32 = 0
    let r = waitpid(pid, &status, WNOHANG)
    let child = !(r == -1 && errno == ECHILD)
    if child {
      guard r == pid else { return }  // still running
    } else if !event && isAlive(pid) {
      return
    }
    botSource?.cancel()
    botSource = nil
    botPid = nil
    let how = child ? exitText(status) : "끝남"
    // As launchd did: what it left in its group (claude -p, the review worker) goes with it.
    if botLeadsGroup, groupAlive(pid) {
      signalGroup(pid, SIGTERM)
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { if groupAlive(pid) { signalGroup(pid, SIGKILL) } }
    }
    guard mode == .active, !stopping else { return say("봇 정지 (\(how))") }
    if restarting {
      restarting = false
      quickExits = 0
      supervisorNote = nil
      say("봇 멈춤 (\(how)) → 다시 시작")
      return scheduleBot(after: 0.5)
    }
    let up = Date().timeIntervalSince(botStartedAt)
    quickExits = up < 30 ? quickExits + 1 : 0
    let delay = backoff(quickExits)
    say("봇 꺼짐 (\(how), \(Int(up))초 실행) → \(Int(delay))초 뒤 다시 시작")
    if quickExits >= 3 {
      supervisorNote = SupervisorNote(value: "재시작 반복 · \(how)", level: .bad, detail: "\(Int(delay))초 뒤 다시 시도 · state/\(AppInfo.logName) 확인")
    }
    scheduleBot(after: delay)
  }

  private func scheduleBot(after sec: Double) {
    respawn?.cancel()
    let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.startBot() } }
    respawn = w
    DispatchQueue.main.asyncAfter(deadline: .now() + sec, execute: w)
  }

  /// SIGTERM (the bot shuts down in about a second), SIGKILL if it is still there 8 s later.
  private func terminate(_ pid: pid_t) {
    let group = botLeadsGroup
    if group { signalGroup(pid, SIGTERM) } else { kill(pid, SIGTERM) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.botPid == pid else { return }
        if group { signalGroup(pid, SIGKILL) } else { kill(pid, SIGKILL) }
      }
    }
  }

  private func readPidFile() -> pid_t? {
    (try? String(contentsOfFile: setup.pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
  }

  // MARK: - The watcher

  private func ensureWatcher() {
    guard mode == .active, !stopping, setup.ready(), let w = setup.watcher() else { return }
    guard w.enabled else { return stopWatcher(w) }
    if let pid = watcherPid, isAlive(pid) { return }
    // LaunchServices confirms a launch only ~30 s later (the watcher never checks in as an app), so take the process
    // as soon as libproc sees it rather than waiting for the completion handler.
    if let pid = ourWatchers(w).first {
      let ours = watcherLaunching
      watcherLaunching = false
      return watchWatcher(pid, launched: ours)
    }
    if watcherLaunching && Date().timeIntervalSince(watcherLaunchAt) < 60 { return }  // in flight, not visible yet
    guard Date() >= watcherNextTry else { return }
    watcherLaunching = true
    watcherLaunchAt = Date()
    let c = NSWorkspace.OpenConfiguration()
    c.activates = false
    c.hides = true
    c.addsToRecentItems = false
    c.createsNewApplicationInstance = false
    c.promptsUserIfNeeded = false
    c.arguments = w.args
    NSWorkspace.shared.openApplication(at: w.app, configuration: c) { [weak self] running, err in
      let pid = running?.processIdentifier ?? 0
      let why = err?.localizedDescription ?? "알 수 없는 이유"
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, self.watcherLaunching else { return }  // already found through libproc
          self.watcherLaunching = false
          // LaunchServices can hand back a copy of the same bundle that is already running: track only our own.
          if pid > 0, isOurWatcher(exe: exePath(pid), args: processArgs(pid), w) { return self.watchWatcher(pid, launched: true) }
          self.watcherFailures += 1
          self.watcherNextTry = Date().addingTimeInterval(backoff(self.watcherFailures))
          self.say(pid > 0 ? "알림 감시 시작 실패: 이 설치의 감시 앱이 아님 (pid \(pid))" : "알림 감시 시작 실패: \(why)")
        }
      }
    }
  }

  /// 즉시 깨우기 turned off in settings: stop this install's watcher (exact path and data root: isOurWatcher) and start
  /// none. Nothing else is ever signalled.
  private func stopWatcher(_ w: WatcherSpec) {
    watcherSource?.cancel()
    watcherSource = nil
    watcherPid = nil
    watcherLaunching = false
    let running = ourWatchers(w)
    guard !running.isEmpty else { return }
    running.forEach { kill($0, SIGTERM) }
    say("알림 감시 끔 (설정에서 즉시 깨우기 꺼짐)")
  }

  private func watchWatcher(_ pid: pid_t, launched: Bool) {
    watcherSource?.cancel()
    watcherPid = pid
    watcherStartedAt = Date()
    let s = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
    s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.watcherMaybeExited(event: true) } }
    s.resume()
    watcherSource = s
    say(launched ? "알림 감시 시작 (pid \(pid))" : "실행 중인 알림 감시를 이어받음 (pid \(pid))")
  }

  private func watcherMaybeExited(event: Bool) {
    guard let pid = watcherPid, event || !isAlive(pid) else { return }
    watcherSource?.cancel()
    watcherSource = nil
    watcherPid = nil
    guard mode == .active, !stopping else { return }
    let up = Date().timeIntervalSince(watcherStartedAt)
    watcherFailures = up < 30 ? watcherFailures + 1 : 0
    let delay = backoff(watcherFailures)
    watcherNextTry = Date().addingTimeInterval(delay)
    say("알림 감시 꺼짐 → \(Int(delay))초 뒤 다시 시작")
    DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.1) { [weak self] in MainActor.assumeIsolated { self?.ensureWatcher() } }
    // See it as soon as it runs, not at the next 10 s check.
    DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1.5) { [weak self] in MainActor.assumeIsolated { self?.ensureWatcher() } }
  }

  // MARK: - Lock and log

  /// One supervisor per state folder (the app's single-instance check is per launch; this also covers a copy).
  private func takeLock() -> Bool {
    if lockFd >= 0 { return true }
    // A new data root has no state/ yet (setup has not run): make it, or the lock would read as another app's. What is
    // made here is the owner's only (0700); folders that exist are left as they are.
    let state = (setup.lockPath as NSString).deletingLastPathComponent
    for dir in [(state as NSString).deletingLastPathComponent, state] where !FileManager.default.fileExists(atPath: dir) {
      try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      chmod(dir, 0o700)
    }
    let fd = open(setup.lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      close(fd)
      return false
    }
    lockFd = fd
    return true
  }

  private func releaseLock() {
    guard lockFd >= 0 else { return }
    close(lockFd)  // closing releases the flock
    lockFd = -1
  }

  /// To the system log and, as "[app] …", to the bot's own log, so restarts read in order with its lines.
  private func say(_ s: String) {
    slog.notice("\(s, privacy: .public)")
    let line = "\(ISO8601DateFormatter.withFractions.string(from: Date())) [app] \(s)\n"
    let fd = open(setup.logPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    line.withCString { _ = write(fd, $0, strlen($0)) }
    close(fd)
  }
}

extension ISO8601DateFormatter {
  /// 2026-12-13T02:10:00.123Z, the bot's own log format.
  static let withFractions: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
}

extension Supervisor {
  /// The real app on the real state folder. nil in test runs (any SLACKME_TEST_* override: fixtures, snapshots), which
  /// must never start or stop the real bot, and in a translocated copy (it only asks to be moved).
  static func live() -> Supervisor? {
    guard !Env.isTestRun(), !AppPaths.translocated else { return nil }
    let state = stateDir.path
    return Supervisor(
      SupervisedSetup(
        command: {
          guard let c = AppPaths.botCommand() else {
            throw SpawnError(what: SwiftBot.missing(engine: AppPaths.engine, mode: AppPaths.mode, codeRoot: AppPaths.codeRoot, save: false), code: ENOENT)
          }
          return (c.argv, c.env, c.note)
        },
        cwd: AppPaths.codeRoot ?? "/",
        logPath: state + "/" + AppInfo.logName,
        pidFile: state + "/poll.pid",
        lockPath: state + "/supervisor.lock",
        // Same test as the bots' takeover: a node whose command line mentions src/poll.ts (./src/…, absolute paths), or
        // slackme-bot running (either engine may have written poll.pid).
        isBot: { pid in isAlive(pid) && isBotProcess(exe: exePath(pid), args: processArgs(pid)) },
        ready: { FileManager.default.fileExists(atPath: configURL.path) && !setupInProgress },
        watcher: { AppPaths.watcherSpec() },
        legacy: legacyAgents(quick:)))
  }
}

#if SLACKME_SELFTEST
// MARK: - --supervise-test

/// `SlackMe --supervise-test <empty dir>`: the supervisor against a fake bot (sh with a sleeping child: the same
/// group layout as node with claude -p) in `dir`. Checks start, crash (group swept, restarted after the backoff),
/// restart, a second app (lock), takeover by a restarted app, legacy mode and stop. Never touches the real bot.
@MainActor
func superviseTest(_ dir: String) -> Bool {
  var ok = true
  func check(_ name: String, _ cond: Bool) {
    print("\(cond ? "PASS" : "FAIL") \(name)")
    ok = ok && cond
  }
  func wait(_ sec: Double, until: () -> Bool = { false }) {
    let end = Date().addingTimeInterval(sec)
    while Date() < end && !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  }
  let pidFile = dir + "/poll.pid", log = dir + "/bot.log"
  // Writes poll.pid as the bot does, keeps a child in its group (like claude -p), then waits.
  let script = "echo $$ > '\(pidFile)'; echo \"fake bot $$ up\"; sleep 300 & wait"
  var ready = true
  func setup(legacy: String? = nil) -> SupervisedSetup {
    SupervisedSetup(
      command: { (["/bin/sh", "-c", script, "src/poll.ts"], ["PATH": "/usr/bin:/bin"], nil) },
      cwd: dir, logPath: log, pidFile: pidFile, lockPath: dir + "/supervisor.lock",
      isBot: { pid in isAlive(pid) && processArgs(pid)?.contains("src/poll.ts") == true },
      ready: { ready }, watcher: { nil }, legacy: { _ in legacy })
  }

  // Not set up yet: nothing starts, and the wait costs no backoff; once ready, a check starts the bot.
  ready = false
  let n = Supervisor(setup())
  n.start()
  wait(2.5)
  check("before setup: nothing starts", n.mode == .active && n.botPid == nil && !FileManager.default.fileExists(atPath: pidFile))
  ready = true
  n.kick()
  wait(3) { n.botPid != nil }
  check("after setup: started at once (\(n.botPid.map { String($0) } ?? "none"))", n.botPid.map(isAlive) == true)
  var gone = false
  n.stopAll { gone = true }
  wait(10) { gone }
  check("before-setup supervisor stopped", gone && n.botPid == nil)
  n.detach()
  try? FileManager.default.removeItem(atPath: pidFile)

  let a = Supervisor(setup())
  a.start()
  wait(3) { a.botPid != nil && FileManager.default.fileExists(atPath: pidFile) }
  guard let p1 = a.botPid else {
    check("bot started", false)
    return false
  }
  wait(0.5)
  check("bot started (pid \(p1))", isAlive(p1))
  check("bot leads its own process group", getpgid(p1) == p1 && p1 != getpgrp())
  let resp = responsiblePid(p1)
  check("bot is its own responsible process (\(resp.map { String($0) } ?? "n/a"))", resp == nil || resp == p1)
  check("bot output appended to the log", (try? String(contentsOfFile: log, encoding: .utf8))?.contains("fake bot \(p1) up") == true)
  let kids = groupMembers(p1).filter { $0 != p1 }
  check("bot has a child in its group (\(kids.count))", !kids.isEmpty)

  // Crash: kill only the leader. The group is swept and a new bot starts after the quick-exit backoff (2 s).
  kill(p1, SIGKILL)
  wait(6) { a.botPid != nil && a.botPid != p1 }
  check("crash: a new bot started (\(a.botPid.map { String($0) } ?? "none"))", a.botPid != nil && a.botPid != p1)
  wait(1)
  check("crash: the old group was swept", kids.allSatisfy { !isAlive($0) } && !groupAlive(p1))

  // 봇 재시작
  let p2 = a.botPid ?? 0
  a.restartBot()
  wait(5) { a.botPid != nil && a.botPid != p2 }
  check("restart: a new bot", a.botPid != nil && a.botPid != p2 && !isAlive(p2))

  // A bot started by hand runs takeOver() (src/poll.ts): SIGTERM the pid in poll.pid, wait until it is gone, write its
  // own pid. The app must keep that one, not start a third that would fight it.
  let old = a.botPid ?? 0
  let hand =
    "old=$(cat '\(pidFile)'); kill -TERM $old; while kill -0 $old 2>/dev/null; do sleep 0.2; done; "
    + "echo $$ > '\(pidFile)'; echo \"hand bot $$ up\"; sleep 300 & wait"
  let h = (try? spawnInOwnGroup(["/bin/sh", "-c", hand, "src/poll.ts"], cwd: dir, env: ["PATH": "/usr/bin:/bin"], logPath: log)) ?? 0
  wait(6) { a.botPid == h }
  wait(3)  // past the 1 s respawn: nothing else may start
  check("a hand-started bot is kept, not fought (\(h))", a.botPid == h && isAlive(h) && !isAlive(old))

  // A second copy of the app: the lock keeps it to watching.
  let b = Supervisor(setup())
  b.start()
  check("second app only watches", b.mode == .secondary && b.botPid == nil)
  b.detach()

  // The app crashes (nothing stopped); the restarted app takes the same bot over.
  let p3 = a.botPid ?? 0
  wait(0.5)
  a.detach()
  let c = Supervisor(setup())
  c.start()
  check("restarted app takes the running bot over", c.mode == .active && c.botPid == p3 && isAlive(p3))

  // With an old LaunchAgent installed, a fresh app only watches.
  let d = Supervisor(setup(legacy: "example.legacy-agent.plist"))
  d.start()
  check("legacy: only watches", d.mode == .legacy && d.botPid == nil)
  d.detach()

  // 종료: the whole group goes and nothing starts again.
  var stopped = false
  c.stopAll { stopped = true }
  wait(10) { stopped }
  wait(2)
  check("stop: bot and its group gone", stopped && !isAlive(p3) && !groupAlive(p3))
  check("stop: nothing started again", c.botPid == nil)
  let lines = ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("[app]") }
  print(lines.joined(separator: "\n"))
  return ok
}
#endif
