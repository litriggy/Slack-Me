// hookcmd.ts parseClaudeVersion / versionAtLeast / MIN_CLAUDE_VERSION / claudeVersionText, and which file a claude is.
import Darwin
import SlackMeKit

public enum ClaudeVersion {
  /// The first Claude Code release that honours `onFailure` on a hook entry.
  public static let minimum: [Double] = [2, 1, 295]
  /// "2.1.295"
  public static var minimumText: String { join(minimum) }
  private static let pattern = JSRegex(#"(\d+)\.(\d+)\.(\d+)"#)

  /// "2.1.346 (Claude Code)" → [2, 1, 346]; nil when the text has no x.y.z version (Number() of each part, as TS).
  public static func parse(_ text: String?) -> [Double]? {
    guard let m = pattern.exec(text ?? ""), let a = m[1], let b = m[2], let c = m[3] else { return nil }
    return [jsNumber(a), jsNumber(b), jsNumber(c)]
  }

  /// Numeric compare, part by part: is `v` the same as or newer than `min`?
  public static func atLeast(_ v: [Double], _ min: [Double]) -> Bool {
    for i in 0..<min.count {
      let x = i < v.count ? v[i] : 0
      if x != min[i] { return x > min[i] }
    }
    return true
  }

  /// `v.join(".")` as JS prints numbers.
  public static func join(_ v: [Double]) -> String { v.map(jsNumberToString).joined(separator: ".") }

  /// `claude --version` (prints the version, no API call): stdout when it exits 0, else nil. 30 s, env as given
  /// (the connector env, as TS).
  public static func text(executable: String, env: [String: String]) async -> String? {
    guard let r = try? await ProcessRunner.run(ProcessSpec(executable, ["--version"], environment: env, timeout: .seconds(30))),
      r.exitCode == 0
    else { return nil }
    return r.stdoutText
  }

  /// The installed claude's version as the canary state stores it ("2.1.346"), nil when unreadable.
  public static func key(_ text: String?) -> String? { parse(text).map(join) }

  /// The file `executable` names right now, found the way a child with `path` as its PATH would find it (a bare name;
  /// a path as given) and with every symlink resolved — so an update that re-points `claude` afterwards cannot change
  /// what this path runs. nil when there is no such executable.
  public static func resolve(executable: String, path: String?) -> String? {
    guard let found = ProcessRunner.resolveExecutable(executable, path: path), let real = realpath(found, nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
  }
}
