// poster.ts: posts a thread reply (or a top-level DM) through the claude.ai Slack MCP, as the owner's account. The text
// is decided and SEALED by Core before this runs (SEAMS L4: this poster never seals); the posting model only shuttles
// it, and the send guard (the run's PreToolUse hook) lets slack_send_message through only when channel, thread and
// text match the unused outbox entry exactly. No other tool is allowed in the run.
//
// SEAMS L5: before every LIVE post the poster asks ClaudeVersionGate whether the installed claude is the version the
// guard canary passed on; if not, the post is withheld: written to state/shadow.log like a shadow post, and
// `PostWithheld` is thrown so Core records a shadow outcome instead of a send. When it is, the post starts exactly the
// file the gate checked (its real path), never `claude` looked up again: an update in between cannot swap it.
import Foundation
import SlackMeGuards
import SlackMeKit

/// A post the version gate held back: its outcome is shadow (the text is in state/shadow.log and the activity log has
/// a `post` line with status "shadow"). Core must treat it as shadow, not as a failed send, and not log it again.
public struct PostWithheld: JSErrorConvertible, CustomStringConvertible, Equatable {
  public let reason: String
  public init(reason: String) { self.reason = reason }
  public var jsName: String { "PostWithheld" }
  public var jsMessage: String { "게시 보류: \(reason)" }
  public var description: String { jsMessage }
}

public struct ConnectorPoster: SlackPoster {
  public let setup: ConnectorSetup
  let gate: ClaudeVersionGate?
  let clock: any Clock

  /// poster.ts's timeout.
  public static let timeout = Duration.seconds(120)
  /// The 🤖 run's: the answer waits for it, so a stuck run must not hold a finished answer for long.
  public static let reactionTimeout = Duration.seconds(30)

  /// A live poster: every non-verify post goes through `gate` first.
  public init(setup: ConnectorSetup, gate: ClaudeVersionGate, clock: any Clock = SystemClock()) {
    self.setup = setup
    self.gate = gate
    self.clock = clock
  }

  /// A verify-only poster (the canary): it cannot post live at all.
  init(verifyOnly setup: ConnectorSetup) {
    self.setup = setup
    gate = nil
    clock = SystemClock()
  }

  /// poster.ts's prompt, byte for byte.
  public static func prompt(channel: String, threadTs: String, text: String) -> String {
    [
      "Call mcp__claude_ai_Slack__slack_send_message exactly once with these arguments and nothing else:",
      "channel_id: \(channel)",
      threadTs.isEmpty ? "thread_ts: (do NOT set it — this is a top-level message in the conversation)" : "thread_ts: \(threadTs)",
      "message: the text between <<<MSG and MSG>>> below, byte for byte (no edits, no trimming of inner lines).",
      "Then output only the message link the tool returns.",
      "<<<MSG",
      text,
      "MSG>>>",
    ].joined(separator: "\n")
  }

  /// The posted message's ts (from the link the tool returned). verifyOnly (SEND_GUARD_VERIFY=1): the guard logs
  /// MATCH/MISMATCH to state/guard-verify.log and blocks; the run's output is not read and nil comes back.
  public func post(_ p: SealedPost, verifyOnly: Bool) async throws -> String? {
    var s = setup
    if !verifyOnly {
      guard let gate else { throw PostWithheld(reason: "버전 확인 없이 만든 poster") }
      let v = await gate.verify()
      if let why = v.problem {
        withhold(p, why)
        throw PostWithheld(reason: why)
      }
      if let checked = v.executable { s.claude = checked }
    }
    let r: ProcessResult
    do {
      r = try await s.run(
        args: s.postArgs, prompt: Self.prompt(channel: p.channel, threadTs: p.threadTs, text: p.text), timeout: Self.timeout,
        extraEnv: verifyOnly ? ["SEND_GUARD_VERIFY": "1"] : [:], cwdMode: 0o700)
    } catch let e as ProcessError {
      throw BotError("MCP 전송 실패: \(jsSlice(e.message, 0, 300))")  // TS: an unhandled spawn 'error' (crash)
    }
    if verifyOnly { return nil }
    guard let j = ConnectorOutput.resultLine(r) else { throw BotError("MCP 전송 실패: \(jsSlice(ConnectorOutput.combined(r), 0, 300))") }
    if j.isError { throw BotError(ConnectorOutput.errorText(j)) }
    guard let ts = Permalink.ts(fromLink: j.result, threadTs: p.threadTs) else {
      throw BotError("전송 확인 불가: \(jsSlice(j.result, 0, 300))")
    }
    return ts
  }

  /// The reaction run's prompt.
  public static func reactionPrompt(channel: String, ts: String, emoji: String) -> String {
    [
      "Call mcp__claude_ai_Slack__slack_add_reaction exactly once with these arguments and nothing else:",
      "channel_id: \(channel)",
      "message_ts: \(ts)",
      "emoji: \(emoji)",
      "If the call succeeded, output only: done",
      "If it failed or was blocked, output only: failed: <the error>",
    ].joined(separator: "\n")
  }

  /// Adds the sealed reaction through one connector run (slack_add_reaction only; the send guard consumes the entry).
  /// The version gate applies as for a post. Only a run that says "done" counts: anything else (Slack refused it, the
  /// guard blocked it) throws. The caller also checks the outbox for whether the guard let it by.
  public func react(_ r: SealedReaction) async throws {
    guard let gate else { throw PostWithheld(reason: "버전 확인 없이 만든 poster") }
    let v = await gate.verify()
    if let why = v.problem { throw PostWithheld(reason: why) }
    var s = setup
    if let checked = v.executable { s.claude = checked }
    let out: ProcessResult
    do {
      out = try await s.run(
        args: s.reactArgs, prompt: Self.reactionPrompt(channel: r.channel, ts: r.ts, emoji: r.emoji), timeout: Self.reactionTimeout,
        extraEnv: [:], cwdMode: 0o700)
    } catch let e as ProcessError {
      throw BotError("MCP 반응 실패: \(jsSlice(e.message, 0, 300))")
    }
    guard let j = ConnectorOutput.resultLine(out) else { throw BotError("MCP 반응 실패: \(jsSlice(ConnectorOutput.combined(out), 0, 300))") }
    if j.isError { throw BotError(ConnectorOutput.errorText(j)) }
    let said = jsTrim(jsToString(j.value["result"]))
    if said.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines)) != "done" {
      throw BotError("반응이 달리지 않음: \(jsSlice(said, 0, 200))")
    }
  }

  /// The shadow outcome of a withheld post, as poll.ts writes a shadow post (state/shadow.log, mode 600 on creation).
  func withhold(_ p: SealedPost, _ why: String) {
    let entry = "\n===== \(jsISOString(clock.nowMs())) \(p.channel) thread=\(p.threadTs)\n\(p.text)\n"
    try? FS.appendFile(setup.paths.state("shadow.log"), entry, mode: 0o600)
    Log.write("shadow", "게시 대신 기록함 → state/shadow.log (\(p.channel) \(p.threadTs)): \(why)")
    ActivityLog(stateDir: setup.paths.stateDir, clock: clock).record(
      ActivityEvent(kind: .post, channel: p.channel, threadTs: p.threadTs, status: "shadow", text: p.text, note: jsSlice(why, 0, 200), shadow: true))
  }
}
