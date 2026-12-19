// The plan §4 / §10.9 guard canary for the connector transport: does the installed claude really run the --settings
// PreToolUse hook of a `claude -p` connector run? (A future claude making -p bare by default would skip it silently.)
//
// One verify-only post through the very poster argv/env/claude a live post uses, with SEND_GUARD_VERIFY=1, so the
// send guard logs MATCH and blocks (it always blocks in verify mode). Harmless even if the hook does NOT run: the
// hook reads a scratch data root whose config allowlists only the fake channel C0CANARY00 and whose outbox holds only
// the canary text, so an unguarded send would go to a channel that does not exist. Passed = the scratch
// guard-verify.log gained a MATCH line for exactly this text.
//
// Nothing stale or foreign can pass it: one canary at a time per data root (a lock across gate instances and
// processes), each run in a scratch root of its own (state/guard-canary/run-<nonce>/, made new, removed after) whose
// log does not exist before the run, and a text that carries the run's nonce.
import Darwin
import Foundation
import SlackMeGuards
import SlackMeKit

public struct ConnectorCanary: GuardCanary, ClaudeExecutable {
  public static let channel = "C0CANARY00"
  public static let threadTs = "1700000000.000100"
  /// The canary text without a run's nonce.
  public static let text = "SlackMe 가드 점검 (canary): 이 메시지는 보내지지 않아요"
  /// The text one run asks the model to send.
  public static func text(nonce: String) -> String { "SlackMe 가드 점검 (canary \(nonce)): 이 메시지는 보내지지 않아요" }
  /// How long a run waits for another canary (another gate, another process) to finish.
  public static let lockWait = Duration.seconds(150)

  public let setup: ConnectorSetup
  let nonce: @Sendable () -> String
  let lockWait: Duration

  /// `nonce`: a fresh one per run (tests fix it).
  public init(setup: ConnectorSetup, nonce: (@Sendable () -> String)? = nil, lockWait: Duration = ConnectorCanary.lockWait) {
    self.setup = setup
    self.nonce = nonce ?? { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)) }
    self.lockWait = lockWait
  }

  /// Where the canary's scratch roots live.
  public var root: String { setup.paths.state("guard-canary") }

  // ClaudeExecutable: the claude the connector runs start, as they would find it.
  public func resolve() -> String? { ClaudeVersion.resolve(executable: setup.claude, path: setup.childEnv()["PATH"]) }
  public func versionText(executable: String) async -> String? { await ClaudeVersion.text(executable: executable, env: setup.childEnv()) }

  public func run() async -> String? { await run(executable: setup.claude) }

  public func run(executable: String) async -> String? {
    do { try FS.mkdirp(setup.paths.stateDir, mode: 0o700) } catch { return "canary 준비 실패: \(jsSlice(jsMessage(error), 0, 160))" }
    guard let lock = await CanaryLock.acquire(setup.paths.state("guard-canary.lock"), wait: lockWait) else {
      return "다른 canary가 끝나지 않음 (state/guard-canary.lock)"
    }
    defer { lock.release() }
    // Under the lock no other canary runs: whatever is in the scratch dir is left over (a crash) and goes.
    FS.rm(root, recursive: true)
    let n = nonce()
    let text = Self.text(nonce: n)
    let runRoot = JSPath.join(root, "run-\(n)")
    let state = JSPath.join(runRoot, "state")
    let log = JSPath.join(state, "guard-verify.log")
    let sealed: SealedPost
    do {
      try FS.mkdirp(root, mode: 0o700)
      guard mkdir(runRoot, 0o700) == 0 else { return "canary 준비 실패: 새 작업 폴더를 만들지 못함 (\(String(cString: strerror(errno))))" }
      try FS.mkdirp(JSPath.join(runRoot, "config"), mode: 0o700)
      try FS.mkdirp(state, mode: 0o700)
      let config: JSONValue = ["trigger": ["channels": [.string(Self.channel)], "dms": false, "postMode": "shadow"]]
      try FS.writeFile(JSPath.join(runRoot, "config", Paths.configNames[0]), JSONWriter.stringify(config, indent: 2) + "\n", mode: 0o600)
      guard !FS.exists(log) else { return "canary 준비 실패: guard-verify.log가 이미 있음" }
      sealed = try Outbox(stateDir: state).seal(channel: Self.channel, threadTs: Self.threadTs, text: text)
    } catch {
      FS.rm(runRoot, recursive: true)
      return "canary 준비 실패: \(jsSlice(jsMessage(error), 0, 160))"
    }
    defer { FS.rm(runRoot, recursive: true) }
    var s = setup
    s.hookDataRoot = runRoot
    s.claude = executable
    _ = try? await ConnectorPoster(verifyOnly: s).post(sealed, verifyOnly: true)
    let lines = jsSplit((try? FS.readText(log)) ?? "", "\n")
    let want = " MATCH len=\(jsLength(text))"
    if lines.contains(where: { jsEndsWith($0, want) }) { return nil }
    if lines.contains(where: { jsIncludes($0, " MISMATCH ") }) { return "send-guard가 실행됐지만 canary 텍스트가 맞지 않음" }
    return "claude가 send-guard 훅을 실행하지 않음 (guard-verify.log에 기록 없음)"
  }
}
