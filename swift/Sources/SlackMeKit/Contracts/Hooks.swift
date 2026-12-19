// Claude Code hook commands for the native guard (hookcmd.ts, for `slackme-guard` instead of `node --import tsx`).
// Every part is an absolute, single-quoted path, so a hook starts from a folder with spaces (the app bundle). A guard
// (PreToolUse) fails CLOSED: Claude Code blocks only on exit 2, so the shell turns any other failure into 2, and the
// entry carries onFailure "block" so a timed-out or killed hook blocks too. Users: B (connector runs, self-check),
// E (Docs writer, site publisher), A (review stage B), F (the claude-hooks save op).

public enum HookCommand {
  /// `slackme-guard <sub>`.
  public enum Sub: String, Sendable, CaseIterable {
    case send, docs, site
    case siteResult = "site-result"
    case reviewBash = "review-bash"
    case sessionEvent = "session-event"
    /// The hook canary's hook (S's HookCanary, review H2): logs MATCH/MISMATCH for its nonce under its own --data-root
    /// and always blocks.
    case verify
    /// The knowledge folder's SessionStart pointer (private/knowledge-hub §3.3): at most one JSON object on stdout,
    /// always exit 0. Last, so the earlier cases keep their places.
    case sessionStart = "session-start"
  }

  /// The §11 session hook's timeout (seconds).
  public static let sessionEventTimeout = 5
  /// The knowledge folder's SessionStart hook's timeout (seconds).
  public static let sessionStartTimeout = 5
  /// Every guard entry's timeout (seconds; hookcmd.ts guardHook).
  public static let guardTimeout = 120

  /// hookcmd.ts shq: POSIX shell single quotes.
  public static func shq(_ s: String) -> String { "'" + jsSplit(s, "'").joined(separator: "'\\''") + "'" }

  /// slackme-guard next to the running executable (both live in the app's Contents/MacOS, or in .build/<cfg>).
  public static func binary(besides executablePath: String) -> String {
    JSPath.join(JSPath.dirname(executablePath), "slackme-guard")
  }

  /// `'<bin>' <sub> --data-root '<root>' ['<arg>'…]`.
  public static func command(_ sub: Sub, binary: String, dataRoot: String, args: [String] = []) -> String {
    ([shq(binary), sub.rawValue, "--data-root", shq(dataRoot)] + args.map(shq)).joined(separator: " ")
  }

  /// A PreToolUse guard: the call goes through only if the guard itself exits 0 (hookcmd.ts guardCommand).
  public static func guardCommand(_ sub: Sub, binary: String, dataRoot: String, args: [String] = []) -> String {
    command(sub, binary: binary, dataRoot: dataRoot, args: args) + " || exit 2"
  }

  /// The settings entry for a PreToolUse guard (hookcmd.ts guardHook): timeout 120, onFailure "block".
  public static func guardHook(_ sub: Sub, matcher: String, binary: String, dataRoot: String, args: [String] = []) -> HookSpec {
    HookSpec(event: "PreToolUse", matcher: matcher, command: guardCommand(sub, binary: binary, dataRoot: dataRoot, args: args), timeout: guardTimeout, onFailure: "block")
  }

  /// The §11 SessionEnd/PreCompact command: must never block (exit 2 on PreCompact would stop compaction).
  public static func sessionEvent(binary: String, dataRoot: String) -> String {
    command(.sessionEvent, binary: binary, dataRoot: dataRoot) + " || true"
  }

  /// `JSON.stringify({ hooks })` exactly as the TS call sites build it: per spec one
  /// `{matcher, hooks: [{type: "command", command, timeout, onFailure?}]}` under its event, events in first-seen order,
  /// an EMPTY matcher left out (the §11 session hook has none).
  public static func settingsJSON(_ specs: [HookSpec]) -> String {
    var hooks = JSObject()
    for s in specs {
      var entry: JSObject = ["type": "command", "command": .string(s.command), "timeout": .number(Double(s.timeout))]
      if let f = s.onFailure { entry["onFailure"] = .string(f) }
      var group = JSObject()
      if !s.matcher.isEmpty { group["matcher"] = .string(s.matcher) }
      group["hooks"] = .array([.object(entry)])
      var list = hooks[s.event]?.arrayValue ?? []
      list.append(.object(group))
      hooks[s.event] = .array(list)
    }
    return JSONWriter.stringify(["hooks": .object(hooks)])
  }

  /// What `command(…)` (with or without ` || exit 2` / ` || true`) was made from; nil when it is not one of ours.
  public struct Parsed: Sendable, Equatable {
    public var binary: String
    public var sub: Sub
    public var dataRoot: String?
    public var args: [String]
    public init(binary: String, sub: Sub, dataRoot: String?, args: [String]) {
      self.binary = binary
      self.sub = sub
      self.dataRoot = dataRoot
      self.args = args
    }
  }

  /// The inverse of `command` (F: "the hook points at a missing binary"; tests: argv normalisation).
  public static func parse(_ command: String) -> Parsed? {
    var words: [String] = []
    var cur = ""
    var inWord = false
    let u = Array(command.unicodeScalars)
    var i = 0
    while i < u.count {
      let c = u[i]
      if c == "'" {
        guard let close = u[(i + 1)...].firstIndex(of: "'") else { return nil }
        cur.unicodeScalars.append(contentsOf: u[(i + 1)..<close])
        inWord = true
        i = close + 1
      } else if c == "\\", i + 1 < u.count {
        cur.unicodeScalars.append(u[i + 1])
        inWord = true
        i += 2
      } else if c == " " {
        if inWord { words.append(cur) }
        cur = ""
        inWord = false
        i += 1
      } else {
        cur.unicodeScalars.append(c)
        inWord = true
        i += 1
      }
    }
    if inWord { words.append(cur) }
    if let bar = words.firstIndex(of: "||") { words = Array(words[..<bar]) }
    guard words.count >= 2, let sub = Sub(rawValue: words[1]) else { return nil }
    var rest = Array(words.dropFirst(2))
    var root: String?
    if rest.count >= 2, rest[0] == "--data-root" {
      root = rest[1]
      rest.removeFirst(2)
    }
    return Parsed(binary: words[0], sub: sub, dataRoot: root, args: rest)
  }
}
