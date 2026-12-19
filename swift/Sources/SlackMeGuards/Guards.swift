// SlackMeGuards — the policies behind every Claude Code hook the bot hands to its `claude` runs, and the
// `slackme-guard` command that applies them (plan §1, §4). Pure where TS is pure; never depends on the pack.
//
//   SendPolicy     hooks/send-guard.ts: Slack writes only as exact outbox text, allowlisted channel in a thread or a
//                  1:1 DM (trigger.dms), once, within 30 min; reads pass. Also used in-process by the Web API poster.
//   DocsPolicy     review-guard.ts docsCallProblem + hooks/docs-guard.ts (DocsExpectation, DOCS_EXPECT_FILE).
//   SitePolicy     hooks/site-guard.ts + hooks/site-result.ts (SiteExpectation; the expectation/result file is the arg).
//   ReviewBash     review-guard.ts parseCommand / reviewBashProblem + hooks/review-bash-guard.ts.
//   SessionEvent   plan §11.B: the global SessionEnd/PreCompact capture (exit 0, silent, one pointer line).
//   GuardCLI       `slackme-guard <sub> --data-root '<root>' [args…]`: stdin event → exit code (2 = block) + stderr.
//   ClaudeVersion  hookcmd.ts parseClaudeVersion / versionAtLeast / MIN_CLAUDE_VERSION, `claude --version`.
//   GuardSelfChecker  hookcmd.ts selfCheckGuards + the ≥2.1.295 check + the §4 canary (state/guard-canary.json).
//
// Hook commands come from Kit's HookCommand (never built here). Every guard fails CLOSED: Claude Code blocks a call
// only on exit 2, so any error, unknown tool or mismatch exits 2 (the shell's `|| exit 2` covers a guard that cannot
// start; the entry's onFailure "block" covers a hook that times out or is killed).
import SlackMeKit

public enum Guards {
  /// `가드 오류라 막았습니다: <message>` (every TS guard's catch).
  public static func guardError(_ message: String) -> String { "가드 오류라 막았습니다: \(message)" }
}

/// JS property access on parsed JSON, exactly as the TS guards read their events (`ev.tool_input.channel_id`,
/// `t.ids?.length`, …): objects by key; arrays and strings expose `length` and index keys; everything else has no
/// properties. `nil` is JS `undefined`.
enum JSProp {
  /// `v?.[key]` (optional chaining: null/undefined give undefined).
  static func get(_ v: JSONValue?, _ key: String) -> JSONValue? {
    guard let v else { return nil }
    switch v {
    case let .object(o): return o[key]
    case let .array(a):
      if key == "length" { return .number(Double(a.count)) }
      if let i = JSObject.arrayIndex(key), Int(i) < a.count { return a[Int(i)] }
      return nil
    case let .string(s):
      let n = jsLength(s)
      if key == "length" { return .number(Double(n)) }
      if let i = JSObject.arrayIndex(key), Int(i) < n { return .string(jsCharAt(s, Int(i))) }
      return nil
    default: return nil
    }
  }

  /// `v[key]` without optional chaining: reading a property of null/undefined throws V8's TypeError.
  static func read(_ v: JSONValue?, _ key: String) throws -> JSONValue? {
    switch v {
    case nil: throw TypeError("Cannot read properties of undefined (reading '\(key)')")
    case .null?: throw TypeError("Cannot read properties of null (reading '\(key)')")
    default: return get(v, key)
    }
  }

  /// `a === b` for two values from separately parsed JSON (objects and arrays are never the same reference).
  static func strictEquals(_ a: JSONValue?, _ b: JSONValue?) -> Bool {
    switch (a, b) {
    case (nil, nil): return true
    case (.null?, .null?): return true
    case let (.bool(x)?, .bool(y)?): return x == y
    case let (.number(x)?, .number(y)?): return x == y
    case let (.string(x)?, .string(y)?): return jsStrictEquals(x, y)
    default: return false
    }
  }

  /// `v === "literal"`.
  static func isString(_ v: JSONValue?, _ s: String) -> Bool {
    if case let .string(x)? = v { return jsStrictEquals(x, s) }
    return false
  }

  /// `v ?? fallback` (null and undefined both fall back).
  static func coalesce(_ v: JSONValue?, _ fallback: JSONValue) -> JSONValue {
    switch v {
    case nil, .null?: return fallback
    case let x?: return x
    }
  }

  /// `v.replace(/^prefix/, "")` as TS calls it on `ev.tool_name` (no optional chaining): V8's TypeErrors for
  /// undefined/null, "<expr>.replace is not a function" for any other non-string.
  static func stripPrefix(_ v: JSONValue?, _ prefix: JSRegex, expr: String) throws -> String {
    switch v {
    case nil: throw TypeError("Cannot read properties of undefined (reading 'replace')")
    case .null?: throw TypeError("Cannot read properties of null (reading 'replace')")
    case let .string(s)?: return prefix.replace(s, with: "")
    default: throw TypeError("\(expr).replace is not a function")
    }
  }
}

/// A JS TypeError (message as V8 prints it).
struct TypeError: JSErrorConvertible, CustomStringConvertible {
  let message: String
  init(_ message: String) { self.message = message }
  var jsName: String { "TypeError" }
  var jsMessage: String { message }
  var description: String { message }
}
