// The JSON line `claude -p --output-format json` ends with (review.ts lastJson, claude.ts runClaude, mcpfetch.ts,
// poster.ts, docs.ts). Call sites keep their own TS error texts.

public struct ClaudeResultLine: Sendable, Equatable {
  /// The parsed line (any JSON value: TS reads fields off whatever JSON.parse returned).
  public let value: JSONValue

  public init(_ value: JSONValue) { self.value = value }

  /// The last non-empty line of the trimmed stdout, parsed as JSON; nil when there is none or it does not parse.
  public static func last(in stdout: String) -> ClaudeResultLine? {
    guard let line = jsSplit(jsTrim(stdout), "\n").last(where: { !$0.isEmpty }), let v = try? JSONParser.parse(line) else { return nil }
    return ClaudeResultLine(v)
  }

  /// `j.is_error` (truthy).
  public var isError: Bool { jsTruthy(value["is_error"]) }
  /// `String(j.result ?? "")`.
  public var result: String {
    guard let r = value["result"], !r.isNull else { return "" }
    return jsToString(r)
  }
  /// `String(j.result ?? j.subtype)` (error texts).
  public var resultOrSubtype: String {
    if let r = value["result"], !r.isNull { return jsToString(r) }
    return jsToString(value["subtype"])
  }
  /// `j.total_cost_usd` when a number.
  public var costUsd: Double? { value["total_cost_usd"]?.numberValue }
  /// `j.duration_ms` when a number.
  public var durationMs: Double? { value["duration_ms"]?.numberValue }
  /// `j.structured_output` (--json-schema runs).
  public var structured: JSONValue? { value["structured_output"] }
}
