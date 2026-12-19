import SlackMeKit

// docs.ts: review write-ups go to ONE shared Claude Docs page (an artifact link). No tool can change who sees a doc, so
// the owner shares that page once in claude.ai; every write-up added later inherits it.
//
// The docs connector is a claude.ai MCP, so it is reached through `claude -p` under the normal login (the connector
// env). That run is append-only: the only allowed tool is `update`, and the docs guard hook (`slackme-guard docs`,
// reading the DocsExpectation named by DOCS_EXPECT_FILE) lets through exactly one insert of exactly the markdown the
// code produced, into the configured doc — so text inside a PR (which ends up in the write-up) cannot make the writer
// touch any other doc.

public struct DocsWriter: Sendable {
  public static let tool = "mcp__claude_ai_Claude_Docs__"
  public let ctx: ReviewContext
  /// docs.ts runWriter's timeout.
  public var timeoutMs = 300_000

  public init(ctx: ReviewContext) { self.ctx = ctx }

  /// state/docs-writer: an empty dir (no project files or instructions).
  public var cwd: String { ctx.paths.state("docs-writer") }
  public var expectFile: String { DocsExpectation.file(stateDir: ctx.paths.stateDir) }

  /// Wave 2 (review H2): the writer may only touch the one doc because its docs-guard hook runs; it never starts when
  /// this claude's hooks are not proven (the hook gate) or the boot self-check failed. The claude to start: the file
  /// the hook canary checked.
  func clearedClaude(_ cfg: Config) async throws -> String {
    let c = await ctx.hookCheck()
    if let why = c.problem { throw BotError("문서 쓰기를 시작하지 않음 — 가드 훅을 믿을 수 없음: \(why)") }
    return c.executable ?? ClaudeCLI.executable(cfg, home: ctx.home)
  }

  /// The writer's argv (the prompt goes on stdin), byte-identical to docs.ts runWriter.
  public func argv() -> [String] {
    let settings = HookCommand.settingsJSON([
      HookCommand.guardHook(.docs, matcher: "\(DocsWriter.tool).*", binary: ctx.guardBinary, dataRoot: ctx.paths.dataRoot)
    ])
    return [
      "-p", "--model", "sonnet", "--output-format", "json", "--permission-mode", "dontAsk",
      "--allowedTools", "\(DocsWriter.tool)update", "ToolSearch",
      "--disallowedTools", "Bash", "Read", "Write", "Edit", "Grep", "Glob", "WebFetch", "WebSearch", "Agent", "Task",
      "--settings", settings, "--setting-sources", "project", "--no-session-persistence",
    ]
  }

  /// runWriter: one guarded `claude -p` run → its `result` text. Throws on a CLI error, an unreadable output (TS:
  /// "docs 호출 실패: …", the output as TS collects it: both streams in one buffer) or a child that cannot start.
  /// `claude`: the file to start, already cleared by the hook check (nil: cleared here).
  public func runWriter(_ prompt: String, cfg: Config, claude: String? = nil) async throws -> String {
    let exe: String
    if let claude { exe = claude } else { exe = try await clearedClaude(cfg) }
    try FS.mkdirp(cwd)
    let spec = ProcessSpec(
      exe, argv(), environment: ctx.connectorEnv([DocsExpectation.envVar: expectFile]), cwd: cwd,
      stdin: Array(prompt.utf8), timeout: .milliseconds(timeoutMs), registry: ctx.children)
    let r = try await ProcessRunner.run(spec)
    // TS appends both streams to one string as the data arrives; the CLI's JSON line comes last on stdout, so stderr
    // (warnings) first, then stdout.
    let out = r.stderrText + r.stdoutText
    let last = jsSplit(jsTrim(out), "\n").last ?? ""
    guard let j = try? JSONParser.parse(last) else { throw BotError("docs 호출 실패: \(jsSlice(out, 0, 300))") }
    if jsTruthy(j["is_error"]) { throw BotError(jsSlice(jsToString(j["result"]), 0, 300)) }
    guard let result = j["result"], !result.isNull else { return "" }
    return jsToString(result)
  }

  /// The update call's arguments: one inline-markdown insert after `anchorId`, else at the end of the tab.
  public static func insertArgs(_ doc: Config.ReviewDoc, content: String, anchorId: String?) -> JSONValue {
    let source: JSONValue = ["from": ["kind": "inline", "content": .string(content)], "as": "markdown"]
    let op: JSONValue = anchorId.map { a in
      ["op": "insert", "target": ["kind": "blocks", "ids": [.string(a)]], "side": "after", "source": source]
    } ?? ["op": "insert", "target": ["kind": "root"], "side": "end", "source": source]
    return [
      "ref": ["object": "node", "id": .string(doc.bodyId)], "engine": "prose", "container": ["kind": "project", "id": .string(doc.id)],
      "payload": ["ops": [op]],
    ]
  }

  /// insertOnce: writes the expectation, runs the writer, and counts it only when the model says ok AND the guard
  /// marked the expectation used.
  public func insertOnce(_ doc: Config.ReviewDoc, markdown: String, anchorId: String?, cfg: Config, claude: String? = nil) async throws -> Bool {
    let content = jsTrim(markdown)
    let exp = DocsExpectation(docId: doc.id, bodyId: doc.bodyId, anchorId: anchorId, sha: Egress.sha(content), createdAt: Double(ctx.nowMs()))
    try FS.mkdirp(ctx.paths.stateDir, mode: 0o700)
    try FS.writeFile(expectFile, JSONWriter.stringify(exp.json), mode: 0o600)
    let r = try await runWriter(ReviewPrompts.docsInsert(args: DocsWriter.insertArgs(doc, content: content, anchorId: anchorId)), cfg: cfg, claude: claude)
    let used = (try? FS.readText(expectFile)).flatMap { try? JSONParser.parse($0) }.map { jsTruthy($0["used"]) } ?? false
    let ok = DocsWriter.okTrue.test(r) && used
    if !ok { Log.write("docs", "문서 추가 실패 (\(anchorId != nil ? "anchor" : "end")): \(jsSlice(r, 0, 200))") }
    return ok
  }

  private static let okTrue = JSRegex(#""ok"\s*:\s*true"#)

  /// addToReviewDoc: newest first — right after the doc's lead paragraph; if that block is gone, at the end.
  public func addToReviewDoc(_ doc: Config.ReviewDoc, markdown: String, cfg: Config) async throws -> Bool {
    let claude = try await clearedClaude(cfg)  // before any expectation is written
    if let a = doc.anchorId, !a.isEmpty, try await insertOnce(doc, markdown: markdown, anchorId: a, cfg: cfg, claude: claude) { return true }
    return try await insertOnce(doc, markdown: markdown, anchorId: nil, cfg: cfg, claude: claude)
  }
}
