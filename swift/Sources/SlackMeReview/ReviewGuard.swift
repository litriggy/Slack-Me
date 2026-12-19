import SlackMeKit

// review-guard.ts, the pure checks the review pipeline owns: diff hunks (where GitHub accepts a line comment), the repo
// allowlist and the diagram-step filter. reviewBashProblem / docsCallProblem are the guards' (SlackMeGuards);
// egressProblem / sha are Kit's `Egress`.

/// Right-side line ranges per file (review-guard.ts parseHunks' `Record<string, [number, number][]>`), in JS key order.
public struct HunkAnchors: Sendable, Equatable {
  /// file → [[start, end], …] exactly as TS builds the object (JSON.stringify of it is the vector output).
  public private(set) var object: JSObject

  public init(_ object: JSObject = JSObject()) { self.object = object }

  /// The ranges of one file ([] when it has none).
  public func ranges(_ file: String) -> [(start: Double, end: Double)] {
    (object[file]?.arrayValue ?? []).compactMap { r in
      guard let a = r.arrayValue, a.count == 2, let s = a[0].numberValue, let e = a[1].numberValue else { return nil }
      return (s, e)
    }
  }

  mutating func add(_ file: String, _ start: Double, _ end: Double) {
    var list = object[file]?.arrayValue ?? []
    list.append([.number(start), .number(end)])
    object[file] = .array(list)
  }
}

public enum ReviewGuard {
  private static let hunkHeader = JSRegex(#"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@"#)
  private static let leadingB = JSRegex(#"^b\/"#)
  private static let cjk = JSRegex(#"[\u3400-\u9FFF\uF900-\uFAFF]"#)
  private static let slug = JSRegex(#"^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$"#)

  /// parseHunks: the right-side line ranges GitHub accepts review comments on, per file, from a unified diff.
  public static func parseHunks(_ diff: String) -> HunkAnchors {
    var out = HunkAnchors()
    var file: String?
    for line in jsSplit(diff, "\n") {
      if jsStartsWith(line, "+++ ") {
        let p = jsTrim(jsSlice(line, 4))
        file = jsStrictEquals(p, "/dev/null") ? nil : leadingB.replace(p, with: "")
        continue
      }
      if let m = hunkHeader.exec(line), let file, !file.isEmpty {  // TS `if (m && file)`: "" is falsy
        let start = jsNumber(m[1] ?? "")
        let len = m[2].map(jsNumber) ?? 1
        if len > 0 { out.add(file, start, start + len - 1) }
      }
    }
    return out
  }

  /// inHunk: the line is inside a hunk of that file (no line, or line 0, is never inline).
  public static func inHunk(_ anchors: HunkAnchors, _ file: String, _ line: Int?) -> Bool {
    guard let line, line != 0 else { return false }
    let l = Double(line)
    return anchors.ranges(file).contains { l >= $0.start && l <= $0.end }
  }

  /// cleanFlow: diagram steps worth drawing — 2–6 non-empty trimmed steps, no stray Chinese characters (a model slip in
  /// Korean text); else nil.
  public static func cleanFlow(_ steps: [String]?) -> [String]? {
    let s = Array((steps ?? []).map(jsTrim).filter { !$0.isEmpty }.prefix(6))
    return s.count >= 2 && !s.contains(where: { cjk.test($0) }) ? s : nil
  }

  /// site-publish.ts goodFlow: a usable diagram — 2+ steps, Korean/Latin only.
  public static func goodFlow(_ steps: [String]?) -> Bool {
    guard let steps else { return false }
    return steps.count >= 2 && !steps.contains(where: { cjk.test($0) })
  }

  /// repoAllowed: `owner/name` (plain characters only) matching a pattern exactly or an `owner/*` prefix, ignoring case.
  public static func repoAllowed(_ slugText: String, _ patterns: [String]) -> Bool {
    guard slug.test(slugText) else { return false }
    let s = jsToLowerCase(slugText)
    return patterns.contains { p in
      let q = jsToLowerCase(p)
      return jsEndsWith(q, "/*") ? jsStartsWith(s, jsSlice(q, 0, -1)) : jsStrictEquals(s, q)
    }
  }
}
