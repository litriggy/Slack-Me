// The rex CLI as the bot runs it (the Rex MCP server's tools, and onboard's host list): which executable, exactly which
// environment, the argv of each use, and what comes back — streamed, capped, and through the bot's egress filter before
// a model or a Slack post sees any of it.
//
// Every call starts with `--autostart=false` (never start a local Rex server as a side effect) and `--color=never`; a
// remote host is named with `--server=<value>` from the config only, never from a model; values a model gives (session,
// block, cwd) go as `--name=value` single words, and a command's own argv only after `--`.
import Darwin
import Foundation
import SlackMeKit

public enum RexCLI {
  /// Where Rex keeps its CLI on a Mac (inside its server app), under the owner's home.
  public static let appRelative = "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
  /// Searched after PATH (`~/` is the owner's home).
  public static let commonDirs = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]

  /// The rex to run: the configured `rex.bin` (only that one when it is set), else `rex` in PATH's absolute folders,
  /// `dirs`, then the Rex app under `home`. nil: none.
  public static func executable(configured: String?, path: String?, home: String, dirs: [String] = commonDirs) -> String? {
    func ok(_ p: String) -> Bool {
      var dir: ObjCBool = false
      return FileManager.default.fileExists(atPath: p, isDirectory: &dir) && !dir.boolValue && FileManager.default.isExecutableFile(atPath: p)
    }
    if let c = configured.map(jsTrim), !c.isEmpty {
      let p = expandHome(c, home: home)
      return ok(p) ? p : nil
    }
    let folders = (path ?? "").split(separator: ":").map(String.init).filter { jsStartsWith($0, "/") } + dirs.map { expandHome($0, home: home) }
    for d in folders where ok(JSPath.join(d, "rex")) { return JSPath.join(d, "rex") }
    let app = JSPath.join(home, appRelative)
    return ok(app) ? app : nil
  }

  /// Exactly what a rex child gets: the owner's HOME (Rex finds its local server and host list there; a sandbox HOME
  /// does not reach them), PATH with rex's own folder first, LANG, and the owner's USER, LOGNAME and SSH_AUTH_SOCK when
  /// known (ssh:// hosts). Nothing else: no token, no REX_* variable (REX_SERVER would quietly pick another server).
  public static func environment(home: String, executable: String, from env: [String: String]) -> [String: String] {
    var e = ["HOME": home, "LANG": "en_US.UTF-8"]
    let rest = env["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    e["PATH"] = "\(JSPath.dirname(executable)):\(rest)"
    for k in ["USER", "LOGNAME", "SSH_AUTH_SOCK"] {
      if let v = env[k], !v.isEmpty { e[k] = v }
    }
    return e
  }

  // MARK: argv

  /// What goes before every subcommand.
  public static func global(server: String?) -> [String] {
    ["--autostart=false", "--color=never"] + (server.map { ["--server=\($0)"] } ?? [])
  }

  /// The owner's hosts (onboard): labels, as JSON.
  public static func hostsArgs() -> [String] { global(server: nil) + ["hosts", "list", "--json"] }

  /// A host's sessions, as JSON.
  public static func sessionsArgs(server: String) -> [String] { global(server: server) + ["ls", "--json"] }

  /// A terminal's screen and scrollback as plain text (soft wraps joined, trailing blank lines dropped).
  public static func captureArgs(server: String, session: String?, block: String?) -> [String] {
    global(server: server) + ["capture"] + (session.map { ["--session=\($0)"] } ?? []) + (block.map { ["--block=\($0)"] } ?? []) + ["--trim", "--unwrap"]
  }

  /// One command in a new block on the host: started directly (no shell), the creation result as JSON, then rex waits
  /// and exits with the command's status. The block stays open afterwards (its output can be captured, and the owner can
  /// read it in Rex), and it does not take focus on the owner's screen.
  public static func runArgs(server: String, label: String, session: String?, cwd: String?, argv: [String]) -> [String] {
    global(server: server) + ["run", "--wait", "--shell=none", "--json", "--keep-open", "--focus=false", "--label=\(label)"]
      + (session.map { ["--session=\($0)"] } ?? []) + (cwd.map { ["--cwd=\($0)"] } ?? []) + ["--"] + argv
  }

  // MARK: running

  /// What one rex run came to: its stdout lines through the filter, only the last `keep` of them (a capture prints the
  /// whole scrollback, up to ~64 MiB: it is streamed, never held), its last stderr lines (filtered too), how it ended.
  public struct Output: Sendable, Equatable {
    public var lines: [String]
    /// stdout lines before those.
    public var dropped: Int
    public var stderr: [String]
    /// Lines the filter hid (stdout and stderr).
    public var hidden: Int
    public var exitCode: Int32?
    public var signal: Int32?
    public var timedOut: Bool
    public init(lines: [String] = [], dropped: Int = 0, stderr: [String] = [], hidden: Int = 0, exitCode: Int32? = nil, signal: Int32? = nil, timedOut: Bool = false) {
      self.lines = lines
      self.dropped = dropped
      self.stderr = stderr
      self.hidden = hidden
      self.exitCode = exitCode
      self.signal = signal
      self.timedOut = timedOut
    }
    public var ok: Bool { exitCode == 0 && !timedOut }
    /// "rex 종료 코드 N · <last stderr line>" for an error message.
    public var why: String {
      let end = timedOut ? "시간 초과" : exitCode.map { "rex 종료 코드 \($0)" } ?? signal.map { "rex 신호 \($0)" } ?? "rex 종료"
      return ([end] + stderr.suffix(1).map { jsSlice($0, 0, 200) }).joined(separator: " · ")
    }
  }

  /// Runs rex to its end (stdin closed at once), filtering every line as it comes. Throws only when it cannot start.
  public static func run(
    _ executable: String, _ args: [String], env: [String: String], cwd: String, timeout: Duration, keep: Int, filter: RexFilter
  ) async throws -> Output {
    let rp = try ProcessRunner.start(ProcessSpec(
      executable, args, environment: env, cwd: cwd, timeout: timeout, killGrace: .seconds(2), stdoutLimit: 0, stderrLimit: 0))
    rp.closeStdin()
    var out = filter
    var err = filter
    var kept: [String] = []
    var total = 0
    var errs: [String] = []
    for await (fd, line) in rp.lines {
      if fd == 1 {
        kept.append(out.line(line))
        total += 1
        if kept.count >= 2 * max(keep, 1) { kept.removeFirst(kept.count - keep) }  // amortised: never holds more than 2×keep
      } else if fd == 2, !jsTrim(line).isEmpty {
        errs.append(err.line(jsTrim(line)))
        if errs.count > 5 { errs.removeFirst() }
      }
    }
    let r = await rp.wait()
    let lines = Array(kept.suffix(keep))
    return Output(
      lines: lines, dropped: total - lines.count, stderr: errs, hidden: out.hidden + err.hidden, exitCode: r.exitCode, signal: r.signal,
      timedOut: r.timedOut)
  }

  /// At most `max` UTF-16 units of `lines`, keeping the END (the newest output); how many lines were dropped.
  public static func tail(_ lines: [String], max: Int) -> (lines: [String], dropped: Int) {
    var out: [String] = []
    var n = 0
    for l in lines.reversed() {
      let len = jsLength(l) + 1
      if n + len > max { break }
      out.append(l)
      n += len
    }
    return (out.reversed(), lines.count - out.count)
  }
}

/// The bot's egress filter, line by line, for what a remote terminal prints (and what rex says on stderr): a line the
/// egress checks refuse (a known secret, a private term, a PEM header, a token shape) is hidden, and so is every line
/// from a private key's BEGIN line to its END line (the key's body has no shape of its own) and any long bare base64
/// line; control characters go and a line longer than `maxLine` is cut; what is left is redacted as posts are. It keeps
/// state, so it must see the lines in order and BEFORE they are cut to the last ones: a key whose BEGIN line falls
/// before the cut is still hidden.
public struct RexFilter: Sendable {
  public static let hiddenLine = "[가림 · 비밀값일 수 있는 줄]"
  public static let maxLine = 2000
  private static let control = JSRegex(#"[\u0000-\u0008\u000A-\u001F\u007F]"#, "g")
  private static let keyBegin = JSRegex("-----BEGIN [A-Z0-9 ]*PRIVATE KEY")
  private static let keyEnd = JSRegex("-----END [A-Z0-9 ]*PRIVATE KEY")
  private static let bareBase64 = JSRegex(#"^[A-Za-z0-9+/]{60,}={0,2}$"#)

  let secrets: [String]
  let terms: [String]
  private var inKey = false
  public private(set) var hidden = 0

  public init(secrets: [String], terms: [String]) {
    self.secrets = secrets
    self.terms = terms
  }

  /// No control characters (tabs stay), at most maxLine units.
  public static func clean(_ raw: String) -> String {
    let s = control.replace(raw, with: "")
    return jsLength(s) > maxLine ? jsSlice(s, 0, maxLine - 1) + "…" : s
  }

  public mutating func line(_ raw: String) -> String {
    let l = Self.clean(raw)
    if inKey {
      if Self.keyEnd.test(l) { inKey = false }
      hidden += 1
      return Self.hiddenLine
    }
    if Self.keyBegin.test(l) {
      inKey = !Self.keyEnd.test(l)
      hidden += 1
      return Self.hiddenLine
    }
    if Self.bareBase64.test(jsTrim(l)) || Egress.problem(l, secrets: secrets, privateTerms: terms) != nil {
      hidden += 1
      return Self.hiddenLine
    }
    return Egress.redact(l, secrets: secrets)
  }
}
