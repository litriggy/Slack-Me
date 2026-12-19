import Foundation
import SlackMeKit

/// A canned reply of a stub CLI.
public struct StubResponse: Sendable {
  public var stdout: String
  public var stderr: String
  public var exitCode: Int32
  /// Seconds to sleep before answering (timeouts).
  public var sleep: Double?
  public init(stdout: String = "", stderr: String = "", exitCode: Int32 = 0, sleep: Double? = nil) {
    self.stdout = stdout
    self.stderr = stderr
    self.exitCode = exitCode
    self.sleep = sleep
  }
  /// The stub every vector run uses for claude/codex/agy/gemini: nothing, exit 99.
  public static let refuse = StubResponse(exitCode: 99)
}

/// What one call of a stub received.
public struct StubCall: Sendable, Equatable {
  /// argv[1…] exactly (each argument as given).
  public var arguments: [String]
  public var environment: [String: String]
  /// The working directory (physical path).
  public var cwd: String
  public var stdin: [UInt8]
  public var stdinText: String { String(decoding: stdin, as: UTF8.self) }
}

/// Fake model CLIs (claude, codex, agy, gemini, gh, git…): executables in `binDir` that record every call and reply
/// with canned output. Put `binDir` FIRST on the child's PATH. Call n gets responses[n] (the last one repeats).
/// `extraScript` runs before the reply with $STUB_CALL_DIR set (e.g. a stub claude can run the --settings hook
/// command against a simulated slack_send_message).
///
/// Every stub is a hard link to ONE script (`script`), which finds its calls and responses from the path it runs as.
/// macOS checks a new executable file on its first exec (about half a second, many seconds when the machine is busy),
/// and a link is the same file: only the first stub a test run starts pays for that check, so a call never comes near
/// the 15 s the bot allows `claude --version` and `claude auth status`.
public struct StubCLI: Sendable {
  public let root: String
  public var binDir: String { JSPath.join(root, "bin") }

  public init(root: String? = nil) throws {
    self.root = try root ?? TempDataRoot.makeTempDir("slackme-stubs-")
    try FS.mkdirp(JSPath.join(self.root, "bin"))
  }

  /// PATH with the stubs first.
  public func path(after rest: String = "/usr/bin:/bin:/usr/sbin:/sbin") -> String { "\(binDir):\(rest)" }

  public func install(_ name: String, responses: [StubResponse] = [.refuse], extraScript: String = "") throws {
    let resp = JSPath.join(root, "responses", name)
    try FS.mkdirp(resp)
    try FS.mkdirp(JSPath.join(root, "calls", name))
    for (i, r) in responses.enumerated() {
      try FS.writeFile(JSPath.join(resp, "\(i).out"), r.stdout)
      try FS.writeFile(JSPath.join(resp, "\(i).err"), r.stderr)
      try FS.writeFile(JSPath.join(resp, "\(i).code"), "\(r.exitCode)")
      try FS.writeFile(JSPath.join(resp, "\(i).sleep"), r.sleep.map { "\($0)" } ?? "")
    }
    try FS.writeFile(JSPath.join(resp, "last"), "\(max(responses.count - 1, 0))")
    let extra = JSPath.join(resp, "extra.sh")
    if extraScript.isEmpty { FS.rm(extra) } else { try FS.writeFile(extra, extraScript + "\n") }
    let file = JSPath.join(binDir, name)
    unlink(file)
    if let shared = Self.shared, link(shared, file) == 0 { return }
    // Another volume, or the shared file could not be written: a copy of its own (checked on its first exec).
    try FS.writeFile(file, Self.script)
    chmod(file, 0o755)
  }

  /// What every stub runs. `<root>/bin/<name>` is a link to it (a symlink to a stub, as an installer leaves `claude`,
  /// is followed back to the stub); its calls go to `<root>/calls/<name>/<n>/`, its replies come from
  /// `<root>/responses/<name>/`.
  static let script = #"""
    #!/bin/sh
    self=$0
    case $self in /*) ;; *) self=$(pwd)/$self ;; esac
    while [ -L "$self" ]; do
      t=$(/usr/bin/readlink "$self")
      case $t in /*) self=$t ;; *) self=${self%/*}/$t ;; esac
    done
    bin=$(cd "${self%/*}" && pwd)
    name=${self##*/}
    calls="${bin%/*}/calls/$name"
    resp="${bin%/*}/responses/$name"
    n=0
    while ! mkdir "$calls/$n" 2>/dev/null; do
      # Its test already removed the stubs (a call that outlived it), or mkdir keeps failing: end, never spin.
      [ -d "$calls" ] || exit 97
      n=$((n+1))
      [ "$n" -lt 10000 ] || exit 97
    done
    c="$calls/$n"
    for a in "$@"; do printf '%s\0' "$a"; done > "$c/argv"
    /usr/bin/env -0 > "$c/env"
    pwd -P > "$c/cwd"
    cat > "$c/stdin"
    i=$n
    [ -e "$resp/$i.out" ] || i=$(cat "$resp/last")
    STUB_CALL_DIR="$c"; export STUB_CALL_DIR
    [ -f "$resp/extra.sh" ] && . "$resp/extra.sh"
    s=$(cat "$resp/$i.sleep"); [ -n "$s" ] && sleep "$s"
    cat "$resp/$i.out"
    cat "$resp/$i.err" >&2
    exit $(cat "$resp/$i.code")

    """#

  /// `script` in the temp folder, one file per text, kept between test runs (macOS has checked it by then); nil when it
  /// cannot be written. A test process never changes it: tests that need a different program write their own file.
  static let shared: String? = {
    let dir = JSPath.join(NSTemporaryDirectory(), "slackme-test-stub-\(jsSlice(sha256Hex(script), 0, 16))")
    let file = JSPath.join(dir, "stub")
    if (try? FS.readText(file)) == script && access(file, X_OK) == 0 { return file }
    do {
      try FS.mkdirp(dir)
      let tmp = "\(file).\(getpid()).tmp"
      try FS.writeFile(tmp, script)
      guard chmod(tmp, 0o755) == 0, rename(tmp, file) == 0 else { return nil }
      return file
    } catch {
      return nil
    }
  }()

  /// Every recorded call of `name`, in order.
  public func calls(_ name: String) -> [StubCall] {
    let dir = JSPath.join(root, "calls", name)
    let names = ((try? FS.readdir(dir)) ?? []).compactMap(Int.init).sorted()
    return names.map { n in
      let c = JSPath.join(dir, "\(n)")
      func nulSplit(_ b: [UInt8]) -> [String] {
        var out: [String] = []
        var cur: [UInt8] = []
        for x in b {
          if x == 0 {
            out.append(String(decoding: cur, as: UTF8.self))
            cur = []
          } else {
            cur.append(x)
          }
        }
        return out
      }
      var env: [String: String] = [:]
      for kv in nulSplit((try? FS.readFile(JSPath.join(c, "env"))) ?? []) {
        if let eq = kv.firstIndex(of: "=") { env[String(kv[..<eq])] = String(kv[kv.index(after: eq)...]) }
      }
      let cwd = ((try? FS.readText(JSPath.join(c, "cwd"))) ?? "").trimmingCharacters(in: .newlines)
      return StubCall(
        arguments: nulSplit((try? FS.readFile(JSPath.join(c, "argv"))) ?? []), environment: env, cwd: cwd,
        stdin: (try? FS.readFile(JSPath.join(c, "stdin"))) ?? [])
    }
  }

  public func remove() { FS.rm(root, recursive: true) }
}
