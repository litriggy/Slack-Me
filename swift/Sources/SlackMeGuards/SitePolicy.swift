// hooks/site-guard.ts and hooks/site-result.ts: the review-site publisher session may look up the configured artifact
// and publish exactly the rendered page file to it (by sha), at most twice (a version-conflict retry) within 15 minutes;
// nothing else. The expectation file (Kit's SiteExpectation, written by E) is the guard's argument; it is read as raw
// JSON so JS semantics (`uses ?? 0`, `{...exp, uses: n + 1}`) match TS exactly.
import SlackMeKit

public enum SitePolicy {
  /// An expectation older than this is stale (site-guard.ts: 15 minutes).
  public static let ttlMs = 15 * 60_000
  /// Publishes allowed per expectation (the first may be refused with a version conflict, then the session retries).
  public static let maxUses = 2
  private static let prefix = JSRegex("^mcp__claude-artifacts__")

  public enum Text {
    public static let lookupOther = "정해진 artifact만 조회할 수 있습니다."
    public static func notAllowed(_ tool: String) -> String { "\(tool) 은(는) 허용되지 않습니다." }
    public static let noPublish = "예정된 게시가 없습니다."
    public static let otherArtifact = "다른 artifact에는 게시할 수 없습니다."
    public static let oneFile = "정해진 파일(index.html) 하나만 게시할 수 있습니다."
    public static let fileOnly = "파일 외의 변경(remove/mode/title/icon/contract)은 허용되지 않습니다."
    public static let changed = "게시할 파일이 렌더링 이후 바뀌었습니다."
  }

  /// hooks/site-guard.ts on a parsed event. `expectationFile` = the guard's argument (argv[2] in TS); a missing or
  /// unparsable file throws (→ block), as in TS. An allowed publish rewrites it with `uses` + 1 (mode 600 on creation).
  public static func decide(event ev: JSONValue, expectationFile file: String, nowMs: Int) throws -> GuardDecision {
    let exp = try JSONParser.parse(utf8: try FS.readFile(file))
    let tool = try JSProp.stripPrefix(try JSProp.read(ev, "tool_name"), prefix, expr: "ev.tool_name")
    let i = JSProp.coalesce(JSProp.get(ev, "tool_input"), .object([:]))
    let slug = JSONValue.string(jsToString(JSProp.coalesce(JSProp.get(i, "slug"), "")))
    if jsStrictEquals(tool, "guide") { return .allow }
    if jsStrictEquals(tool, "get_artifact") || jsStrictEquals(tool, "list_files") {
      return JSProp.strictEquals(slug, try JSProp.read(exp, "slug")) ? .allow : .block(Text.lookupOther)
    }
    if !jsStrictEquals(tool, "publish_files") { return .block(Text.notAllowed(tool)) }
    let uses = JSProp.coalesce(try JSProp.read(exp, "uses"), 0)
    let createdAt = try JSProp.read(exp, "createdAt")
    if jsToNumber(uses) >= Double(maxUses) || Double(nowMs) - jsToNumber(createdAt) > Double(ttlMs) {
      return .block(Text.noPublish)
    }
    if !JSProp.strictEquals(slug, try JSProp.read(exp, "slug")) { return .block(Text.otherArtifact) }
    let files: [JSONValue] = JSProp.get(i, "files")?.arrayValue ?? []
    let first = files.first
    let expPath = try JSProp.read(exp, "path")
    if files.count != 1 || !JSProp.isString(JSProp.get(first, "as"), "index.html") || !JSProp.strictEquals(JSProp.get(first, "path"), expPath) {
      return .block(Text.oneFile)
    }
    let mode = JSProp.get(i, "mode")
    if JSProp.get(i, "remove") != nil || (mode != nil && !JSProp.isString(mode, "patch")) || JSProp.get(i, "title") != nil
      || JSProp.get(i, "icon") != nil || JSProp.get(i, "contract") != nil
    {
      return .block(Text.fileOnly)
    }
    guard case let .string(page)? = expPath else {
      throw TypeError("The \"path\" argument must be of type string or an instance of Buffer or URL. Received \(nodeReceived(expPath))")
    }
    let now = sha256Hex(bytes: try FS.readFile(page))
    if !JSProp.strictEquals(.string(now), try JSProp.read(exp, "sha")) { return .block(Text.changed) }
    // Stricter than TS: the file must also be a complete SiteExpectation (CONTRACTS §5: nil = no expectation), so a
    // hand-made file without createdAt (NaN never expires in TS) cannot open the guard.
    guard SiteExpectation(json: exp) != nil, case var .object(o) = exp else { return .block(Text.noPublish) }
    o["uses"] = jsPlusOne(uses)
    try FS.writeFile(file, JSONWriter.stringify(.object(o)), mode: 0o600)
    return .allow
  }

  /// hooks/site-result.ts (PostToolUse on publish_files): records `{at, response}` (what publish_files returned) in
  /// the result file so the bot learns the new version without reading the session. Never blocks, prints nothing,
  /// and any failure just leaves the file unwritten (the bot then times out and reports the publish as failed).
  public static func recordResult(stdin: [UInt8], resultFile: String, nowMs: Int) {
    // `ev.tool_response` on a null event throws in TS (caught: nothing written).
    guard let ev = try? JSONParser.parse(utf8: stdin), !ev.isNull else { return }
    let response = JSProp.coalesce(JSProp.get(ev, "tool_response"), .null)
    try? FS.writeFile(resultFile, JSONWriter.stringify(["at": .number(Double(nowMs)), "response": response]), mode: 0o600)
  }

  /// JS `x + 1` for the `uses` counter (`(exp.uses ?? 0) + 1`): numbers add, anything else concatenates as a string.
  static func jsPlusOne(_ v: JSONValue) -> JSONValue {
    switch v {
    case let .number(n): return .number(n + 1)
    case let .bool(b): return .number((b ? 1 : 0) + 1)
    case .null: return .number(1)
    default: return .string(jsToString(v) + "1")
    }
  }

  /// How Node's ERR_INVALID_ARG_TYPE describes the received value (only reached with a hand-made expectation file).
  private static func nodeReceived(_ v: JSONValue?) -> String {
    switch v {
    case nil: return "undefined"
    case .null?: return "null"
    case let .number(n)?: return "type number (\(jsNumberToString(n)))"
    case let .bool(b)?: return "type boolean (\(b))"
    case .array?: return "an instance of Array"
    default: return "an instance of Object"
    }
  }
}
