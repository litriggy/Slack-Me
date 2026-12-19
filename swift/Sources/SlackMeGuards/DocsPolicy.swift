// review-guard.ts docsCallProblem + hooks/docs-guard.ts: the review write-up's model only shuttles text the code
// produced. One `update` that inserts exactly that markdown into the shared review doc gets through, once; any other
// Docs call, doc, position or text is refused. The expectation (Kit's DocsExpectation, written by E right before the
// run) is read as raw JSON so JS truthiness and property access match TS exactly (e.g. `"used": 1` counts as used).
import SlackMeKit

public enum DocsPolicy {
  public static let updateTool = "mcp__claude_ai_Claude_Docs__update"
  /// An expectation older than this is stale (review-guard.ts: 10 minutes).
  public static let ttlMs = 10 * 60_000

  public enum Text {
    public static func notUpdate(_ tool: String) -> String { "\(tool) 은(는) 허용되지 않습니다 (update 한 번만)." }
    public static let noExpectation = "예정된 문서 쓰기가 없습니다."
    public static let wrongRef = "다른 문서/탭에는 쓸 수 없습니다 (ref)."
    public static let wrongContainer = "다른 문서에는 쓸 수 없습니다 (container)."
    public static let payloadJSON = "payload JSON 파싱 실패"
    public static let oneOp = "op 는 정확히 하나(insert)여야 합니다."
    public static let insertOnly = "insert 만 허용됩니다."
    public static let wrongTarget = "삽입 위치가 예정과 다릅니다."
    public static let wrongSource = "source 형식이 예정과 다릅니다 (inline markdown, chips 없음)."
    public static let wrongText = "본문이 주어진 텍스트와 다릅니다. 한 글자도 바꾸지 말고 그대로 보내세요."
  }

  /// docsCallProblem(toolName, input, exp) on raw JSON (nil = JS undefined): the reason to block, or nil to allow.
  /// Throws V8's TypeError where TS would (e.g. a null op), which the hook turns into a block.
  public static func problem(toolName: JSONValue?, input: JSONValue?, expectation exp: JSONValue?, nowMs: Int) throws -> String? {
    if !JSProp.isString(toolName, updateTool) { return Text.notUpdate(jsToString(toolName)) }
    if !jsTruthy(exp) || jsTruthy(JSProp.get(exp, "used")) || Double(nowMs) - jsToNumber(JSProp.get(exp, "createdAt")) > Double(ttlMs) {
      return Text.noExpectation
    }
    let ref = try JSProp.read(input, "ref")
    let container = JSProp.get(input, "container")
    if !JSProp.isString(JSProp.get(ref, "object"), "node") || !JSProp.strictEquals(JSProp.get(ref, "id"), JSProp.get(exp, "bodyId")) {
      return Text.wrongRef
    }
    if !JSProp.isString(JSProp.get(container, "kind"), "project")
      || !JSProp.strictEquals(JSProp.get(container, "id"), JSProp.get(exp, "docId"))
    {
      return Text.wrongContainer
    }
    var payload = JSProp.get(input, "payload")
    if case let .string(s)? = payload {
      guard let parsed = try? JSONParser.parse(s) else { return Text.payloadJSON }
      payload = parsed
    }
    guard case let .array(ops)? = JSProp.get(payload, "ops"), ops.count == 1 else { return Text.oneOp }
    let op = ops[0]
    if !JSProp.isString(try JSProp.read(op, "op"), "insert") { return Text.insertOnly }
    let t = JSProp.get(op, "target")
    let okTarget: Bool
    if jsTruthy(JSProp.get(exp, "anchorId")) {
      let ids = JSProp.get(t, "ids")
      okTarget = JSProp.isString(JSProp.get(t, "kind"), "blocks") && JSProp.strictEquals(JSProp.get(ids, "length"), .number(1))
        && JSProp.strictEquals(JSProp.get(ids, "0"), JSProp.get(exp, "anchorId")) && JSProp.isString(JSProp.get(op, "side"), "after")
    } else {
      okTarget = JSProp.isString(JSProp.get(t, "kind"), "root") && JSProp.isString(JSProp.get(op, "side"), "end")
    }
    if !okTarget { return Text.wrongTarget }
    let source = JSProp.get(op, "source")
    let from = JSProp.get(source, "from")
    if !JSProp.isString(JSProp.get(source, "as"), "markdown") || !JSProp.isString(JSProp.get(from, "kind"), "inline")
      || JSProp.get(source, "blocks") != nil
    {
      return Text.wrongSource
    }
    let content = jsTrim(jsToString(JSProp.coalesce(JSProp.get(from, "content"), "")))
    if !JSProp.strictEquals(.string(Egress.sha(content)), JSProp.get(exp, "sha")) { return Text.wrongText }
    return nil
  }

  /// The same with Kit's typed expectation (nil = no expectation).
  public static func problem(toolName: String, input: JSONValue, expectation: DocsExpectation?, nowMs: Int) throws -> String? {
    try problem(toolName: .string(toolName), input: input, expectation: expectation?.json, nowMs: nowMs)
  }

  /// hooks/docs-guard.ts on a parsed event: reads the expectation from `file` (unreadable or not JSON = none), and on
  /// an allowed call rewrites it as `{...exp, used: true}` (mode 600 on creation), so the insert goes through once.
  public static func decide(event ev: JSONValue, expectationFile file: String, nowMs: Int) throws -> GuardDecision {
    let toolName = try JSProp.read(ev, "tool_name")
    let exp: JSONValue? = (try? FS.readFile(file)).flatMap { try? JSONParser.parse(utf8: $0) }
    // TS passes JSON.parse's result through `?? null`-free: a file holding `null` is an expectation of null.
    if let why = try problem(toolName: toolName, input: JSProp.coalesce(JSProp.get(ev, "tool_input"), .object([:])), expectation: exp ?? .null, nowMs: nowMs) {
      return .block(why)
    }
    // Stricter than TS: the file must also be a complete DocsExpectation (CONTRACTS §5: nil = no expectation), so a
    // hand-made file without createdAt (NaN never expires in TS) or with a non-boolean `used` cannot open the guard.
    guard let exp, let typed = DocsExpectation(json: exp), typed.used != true, case var .object(o) = exp else {
      return .block(Text.noExpectation)
    }
    o["used"] = true
    try FS.writeFile(file, JSONWriter.stringify(.object(o)), mode: 0o600)
    return .allow
  }
}
