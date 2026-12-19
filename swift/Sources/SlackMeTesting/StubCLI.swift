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
public struct StubCLI: Sendable {
  public let root: String
  public var binDir: String { JSPath.join(root, "bin") }

  public init(root: String? = nil) throws {
    self.root = try root ?? TempDataRoot.makeTempDir("slackme-stubs-")
    try FS.mkdirp(JSPath.join(self.root, "bin"))
  }

  /// PATH with the stubs first.
  public func path(after rest: String = "/usr/bin:/bin:/usr/sbin:/sbin") -> String { "\(binDir):\(rest)" }

  private func sq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

  public func install(_ name: String, responses: [StubResponse] = [.refuse], extraScript: String = "") throws {
    let resp = JSPath.join(root, "responses", name)
    let calls = JSPath.join(root, "calls", name)
    try FS.mkdirp(resp)
    try FS.mkdirp(calls)
    for (i, r) in responses.enumerated() {
      try FS.writeFile(JSPath.join(resp, "\(i).out"), r.stdout)
      try FS.writeFile(JSPath.join(resp, "\(i).err"), r.stderr)
      try FS.writeFile(JSPath.join(resp, "\(i).code"), "\(r.exitCode)")
      try FS.writeFile(JSPath.join(resp, "\(i).sleep"), r.sleep.map { "\($0)" } ?? "")
    }
    let script = """
      #!/bin/sh
      calls=\(sq(calls))
      resp=\(sq(resp))
      n=0
      while ! mkdir "$calls/$n" 2>/dev/null; do
        # Its test already removed the stubs (a call that outlived it), or mkdir keeps failing: end, never spin.
        [ -d "$calls" ] || exit 97
        n=$((n+1))
        [ "$n" -lt 10000 ] || exit 97
      done
      c="$calls/$n"
      for a in "$@"; do printf '%s\\0' "$a"; done > "$c/argv"
      /usr/bin/env -0 > "$c/env"
      pwd -P > "$c/cwd"
      cat > "$c/stdin"
      i=$n
      [ -e "$resp/$i.out" ] || i=\(max(responses.count - 1, 0))
      STUB_CALL_DIR="$c"; export STUB_CALL_DIR
      \(extraScript)
      s=$(cat "$resp/$i.sleep"); [ -n "$s" ] && sleep "$s"
      cat "$resp/$i.out"
      cat "$resp/$i.err" >&2
      exit $(cat "$resp/$i.code")

      """
    let file = JSPath.join(binDir, name)
    try FS.writeFile(file, script)
    chmod(file, 0o755)
  }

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
