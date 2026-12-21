// Shared helpers for the transport tests: the built slackme-guard, a connector rig (temp data root + StubCLI claude),
// and a stub claude that does what Claude Code does with --settings: it runs the PreToolUse hook command against a
// simulated slack_send_message and only "sends" when the hook exits 0.
import Foundation
import SlackMeGuards
import SlackMeSlack
import SlackMeTesting
import Testing

enum SlackTest {
  /// The slackme-guard `swift test` built next to this test bundle; nil when it is not there.
  static var guardBinary: String? {
    TestProducts.executable("slackme-guard")
  }

  static func result(_ text: String) -> String {
    JSONWriter.stringify(["type": "result", "subtype": "success", "is_error": false, "result": .string(text), "total_cost_usd": 0.001])
  }

  static func link(_ ch: String, _ ts: String, thread: String? = nil) -> String {
    "https://example.slack.com/archives/\(ch)/p\(jsReplaceFirst(ts, ".", ""))" + (thread.map { "?thread_ts=\($0)&cid=\(ch)" } ?? "")
  }

  /// The physical path (what `pwd -P` in a stub reports).
  static func real(_ path: String) -> String {
    guard let p = realpath(path, nil) else { return path }
    defer { free(p) }
    return String(cString: p)
  }
}

/// A temp data root (fixture config) and a stub `claude` first on the connector runs' PATH.
struct ConnectorRig {
  let root: TempDataRoot
  let stub: StubCLI
  var setup: ConnectorSetup

  init(guardBinary: String = "/nonexistent/slackme-guard", responses: [StubResponse] = [.refuse], extraScript: String = "") throws {
    root = try TempDataRoot()
    stub = try StubCLI()
    try stub.install("claude", responses: responses, extraScript: extraScript)
    setup = ConnectorSetup(paths: root.paths, env: root.env(["PATH": stub.path()]), cfg: try root.config(), guardBinary: guardBinary, home: "/home/fake")
  }

  var calls: [StubCall] { stub.calls("claude") }

  /// What the hook said on recorded call `index` (nil: the hook did not run).
  func hook(_ index: Int) -> (code: String, stderr: String)? {
    let c = JSPath.join(stub.root, "calls", "claude", "\(index)")
    guard let code = try? FS.readText(JSPath.join(c, "hook.code")) else { return nil }
    return (jsTrim(code), (try? FS.readText(JSPath.join(c, "hook.err"))) ?? "")
  }

  func remove() {
    root.remove()
    stub.remove()
  }
}

/// A stub claude for end-to-end guard tests (install with `ConnectorRig(extraScript: hc.script)`). `claude --version`
/// prints <dir>/version.txt; a -p run takes the hook command from its own --settings argv (as Claude Code would), runs
/// it with /bin/sh -c on the simulated tool call (<dir>/event.json, or <dir>/canary-event.json when
/// SEND_GUARD_VERIFY=1, or built from the canary's own prompt after canaryEvent()) in its inherited env, and replies with
/// <dir>/sent.json only when the hook exits 0.
/// <dir>/skip-hook makes it a claude that silently ignores hooks.
struct HookingClaude {
  let dir: String

  init() throws { dir = try TempDataRoot.makeTempDir("slackme-hooking-") }

  var script: String {
    let d = "'" + dir.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return """
      d=\(d)
      if [ "$1" = "--version" ]; then cat "$d/version.txt"; exit 0; fi
      settings=""; prev=""
      for a in "$@"; do if [ "$prev" = "--settings" ]; then settings="$a"; fi; prev="$a"; done
      printf '%s' "$settings" > "$STUB_CALL_DIR/settings.json"
      hook=$(/usr/bin/plutil -extract hooks.PreToolUse.0.hooks.0.command raw -o - "$STUB_CALL_DIR/settings.json")
      ev="$d/event.json"; [ "${SEND_GUARD_VERIFY-}" = "1" ] && ev="$d/canary-event.json"
      if [ "${SEND_GUARD_VERIFY-}" = "1" ] && [ -f "$d/canary-echo" ]; then
        p="$STUB_CALL_DIR/stdin"; ev="$STUB_CALL_DIR/canary-event.json"; pl="$STUB_CALL_DIR/canary-event.plist"
        /usr/bin/plutil -create xml1 "$pl"
        /usr/bin/plutil -insert tool_name -string mcp__claude_ai_Slack__slack_send_message "$pl"
        /usr/bin/plutil -insert tool_input -dictionary "$pl"
        /usr/bin/plutil -insert tool_input.channel_id -string "$(/usr/bin/sed -n 's/^channel_id: //p' "$p")" "$pl"
        th=$(/usr/bin/sed -n 's/^thread_ts: //p' "$p"); case "$th" in *[!0-9.]* | "") th="" ;; esac
        [ -n "$th" ] && /usr/bin/plutil -insert tool_input.thread_ts -string "$th" "$pl"
        /usr/bin/plutil -insert tool_input.message -string "$(/usr/bin/awk '/^MSG>>>$/{f=0} f{print} /^<<<MSG$/{f=1}' "$p")" "$pl"
        /usr/bin/plutil -convert json -o "$ev" "$pl"
      fi
      if [ -f "$d/skip-hook" ]; then code=0; else
        /bin/sh -c "$hook" < "$ev" > "$STUB_CALL_DIR/hook.out" 2> "$STUB_CALL_DIR/hook.err"; code=$?
      fi
      echo "$code" > "$STUB_CALL_DIR/hook.code"
      if [ "$code" = 0 ]; then cat "$d/sent.json"; else printf '%s\\n' '{"type":"result","is_error":false,"result":"The message was blocked by a PreToolUse hook."}'; fi
      exit 0
      """
  }

  func version(_ v: String) throws { try FS.writeFile(JSPath.join(dir, "version.txt"), v + "\n") }

  /// What the simulated model sends (a slack_send_message call).
  func event(channel: String, threadTs: String?, message: String, canary: Bool = false) throws {
    var input: JSObject = ["channel_id": .string(channel), "message": .string(message)]
    if let threadTs { input["thread_ts"] = .string(threadTs) }
    try FS.writeFile(
      JSPath.join(dir, canary ? "canary-event.json" : "event.json"),
      JSONWriter.stringify(["tool_name": "mcp__claude_ai_Slack__slack_send_message", "tool_input": .object(input)]))
  }

  /// What the simulated model calls instead: a slack_add_reaction.
  func reactionEvent(channel: String, ts: String, emoji: String) throws {
    try FS.writeFile(
      JSPath.join(dir, "event.json"),
      JSONWriter.stringify([
        "tool_name": "mcp__claude_ai_Slack__slack_add_reaction",
        "tool_input": ["channel_id": .string(channel), "message_ts": .string(ts), "emoji": .string(emoji)],
      ]))
  }

  /// A faithful model for the canary: each canary run sends exactly what its prompt asks for (channel, thread and the
  /// message between <<<MSG and MSG>>>, so the run's nonce too), built from the prompt by plutil.
  func canaryEvent() throws { try FS.writeFile(JSPath.join(dir, "canary-echo"), "") }

  /// The tool's answer when the send went through.
  func sent(_ link: String) throws { try FS.writeFile(JSPath.join(dir, "sent.json"), SlackTest.result(link) + "\n") }
  func skipHooks() throws { try FS.writeFile(JSPath.join(dir, "skip-hook"), "") }
  func remove() { FS.rm(dir, recursive: true) }
}
