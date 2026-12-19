// Plan §11.B: the global Claude Code user hook (SessionEnd + PreCompact, no matcher) runs
//   '<abs>/slackme-guard' session-event --data-root '<abs>' || true      (timeout 5)
// in place of today's jq one-liner. It appends the same pointer line jq wrote to state/claude-sessions.queue —
// {session_id, transcript_path, cwd, hook_event_name, reason, trigger, at} — pointers only, never content.
// It MUST exit 0 (exit 2 on PreCompact blocks compaction), print nothing (PreCompact stdout becomes compaction
// instructions), be fast and touch no network (SessionEnd hooks share a 1.5 s budget). Events outside the work
// projects (knowledge.chatDecisions.projects) are dropped early; when the config can't be read the event is queued
// anyway (the reader's allowlist is the authority).
import SlackMeKit

public enum SessionEvent {
  /// The most stdin read (an event is a few hundred bytes; PreCompact adds custom instructions).
  public static let maxEventBytes = 4 << 20

  /// The queue line for an event, or nil when it names no transcript and cwd (the reader would skip it).
  /// `at` = floor(now) in unix seconds, as jq's `now|floor`.
  public static func pointer(event: JSONValue, nowMs: Int) -> SessionPointer? {
    guard case let .object(o) = event, case let .string(transcript)? = o["transcript_path"], !transcript.isEmpty,
      case let .string(cwd)? = o["cwd"], !cwd.isEmpty
    else { return nil }
    let seconds = Int((Double(nowMs) / 1000).rounded(.down))
    return SessionPointer(
      sessionId: o["session_id"]?.stringValue, transcriptPath: transcript, cwd: cwd, hookEventName: o["hook_event_name"]?.stringValue,
      reason: o["reason"]?.stringValue, trigger: o["trigger"]?.stringValue, at: seconds)
  }

  /// Whether to queue a session in `cwd`: only work projects, but when the config can't be read, yes (fails open).
  public static func wanted(cwd: String, configFile: String, home: String, currentDirectory: String) -> Bool {
    guard let cfg = try? ConfigLoader.load(file: configFile) else { return true }
    let roots = cfg.knowledge.chatDecisions?.projects ?? []
    return SessionProjects.workProject(cwd: cwd, roots: roots, home: home, currentDirectory: currentDirectory) != nil
  }

  /// The whole hook: never throws, never prints. True when a line was appended (mode 600 on creation, one write).
  @discardableResult
  public static func capture(stdin: [UInt8], paths: Paths, home: String, nowMs: Int, currentDirectory: String) -> Bool {
    guard stdin.count <= maxEventBytes, let event = try? JSONParser.parse(utf8: stdin), let p = pointer(event: event, nowMs: nowMs),
      wanted(cwd: p.cwd, configFile: paths.configFile, home: home, currentDirectory: currentDirectory)
    else { return false }
    do {
      try FS.appendFile(paths.claudeSessionsQueue, p.queueLine + "\n", mode: 0o600)
      return true
    } catch {
      return false  // unwritable state: drop it silently (exit 0 regardless)
    }
  }
}
