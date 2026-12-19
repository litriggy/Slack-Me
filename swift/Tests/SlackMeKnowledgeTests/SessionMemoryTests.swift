// Session memory (plan §11.C–H, Swift only): the vectors are these Swift fixtures — synthetic transcripts in a fixture
// HOME under a temp dir (never ~/.claude), a fake text engine, a fake clock.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let T0 = 1_768_446_245_678  // 2026-01-15T03:04:05.678Z
private let SID = "0f1e2d3c-FAKE-4aaa-8bbb-000000000001"

/// Synthetic Claude Code transcript lines (the field names TranscriptReader assumes).
private enum Tx {
  static func line(_ o: JSONValue) -> String { JSONWriter.stringify(o) }
  static func base(_ type: String, _ at: String?, cwd: String, extra: JSObject = [:]) -> JSObject {
    var o: JSObject = ["type": .string(type), "sessionId": .string(SID), "cwd": .string(cwd)]
    if let at { o["timestamp"] = .string(at) }
    for (k, v) in extra { o[k] = v }
    return o
  }
  static func owner(_ text: String, at: String?, cwd: String, extra: JSObject = [:]) -> String {
    var o = base("user", at, cwd: cwd, extra: extra)
    o["message"] = ["role": "user", "content": .string(text)]
    return line(.object(o))
  }
  static func assistant(_ blocks: [JSONValue], at: String?, cwd: String, extra: JSObject = [:]) -> String {
    var o = base("assistant", at, cwd: cwd, extra: extra)
    o["message"] = ["role": "assistant", "content": .array(blocks)]
    return line(.object(o))
  }
  static func text(_ t: String) -> JSONValue { ["type": "text", "text": .string(t)] }
  static func tool(_ id: String, _ name: String, _ input: JSONValue) -> JSONValue { ["type": "tool_use", "id": .string(id), "name": .string(name), "input": input] }
  static func results(_ rs: [(String, Bool, String)], at: String?, cwd: String) -> String {
    var o = base("user", at, cwd: cwd)
    o["message"] = [
      "role": "user",
      "content": .array(rs.map { ["type": "tool_result", "tool_use_id": .string($0.0), "is_error": .bool($0.1), "content": .string($0.2)] }),
    ]
    return line(.object(o))
  }
  static func prLink(_ url: String, at: String?) -> String {
    line(["type": "pr-link", "prUrl": .string(url), "prNumber": 7, "prRepository": "example-org/example-repo", "timestamp": at.map { .string($0) } ?? nil])
  }
  static func title(_ t: String) -> String { line(["type": "ai-title", "aiTitle": .string(t), "sessionId": .string(SID)]) }
}

/// A record the fake model returns.
private func record(_ title: String = "캐시 전략을 매번 조회로 변경", decisions: [(String, String, String)] = [("캐시", "매번 조회", "정합성")],
                    results: [(String, String)] = [("cache.ts 수정", "PR #7")], process: [String] = ["처음엔 TTL을 검토"], open: [String] = ["통합 테스트 추가"]) -> SessionRecord {
  SessionRecord(
    title: title, decisions: decisions.map { .init(topic: $0.0, decision: $0.1, why: $0.2) }, results: results.map { .init(what: $0.0, evidence: $0.1) },
    process: process, open: open)
}

/// A world with session memory on and ~/work/example-repo allowlisted.
@BotActor
private struct SMWorld {
  var w: KnowledgeFixture.World
  let logs = LogLines()
  var cwd: String { JSPath.join(w.home, "work", "example-repo") }
  var projects: String { JSPath.join(w.home, ".claude", "projects") }
  /// Claude Code's folder for a cwd: the path with every separator as "-".
  var folder: String { JSPath.join(projects, JSRegex("[^A-Za-z0-9]", "g").replace(cwd, with: "-")) }
  var transcript: String { JSPath.join(folder, "\(SID).jsonl") }

  init(terms: [String] = [], configure: (inout Config) -> Void = { _ in }) throws {
    w = try KnowledgeFixture.World(nowMs: T0, env: terms.isEmpty ? [:] : ["PRIVATE_TERMS": terms.joined(separator: ",")]) { cfg in
      cfg.sessionMemory.enabled = true
      cfg.knowledge.chatDecisions = .init(projects: ["~/work/example-repo"], intervalMin: 30, model: "sonnet")
      configure(&cfg)
    }
    try FS.mkdirp(cwd)
  }

  func memory(_ text: (any TextEngine)? = nil) -> SessionMemory {
    let logs = logs
    return SessionMemory(ctx: w.ctx, text: text ?? w.llm, projectsDir: projects, log: { logs.add($0) })
  }

  func writeTranscript(_ lines: [String], tail: String = "") throws {
    try FS.mkdirp(JSPath.dirname(transcript))
    try FS.writeFile(transcript, lines.map { $0 + "\n" }.joined() + tail)
  }

  func appendTranscript(_ lines: [String]) throws { try FS.appendFile(transcript, lines.map { $0 + "\n" }.joined()) }

  func queue(event: String = "SessionEnd", at: Int = 1_768_446_000, cwd: String? = nil, transcript: String? = nil) throws {
    let p = SessionPointer(sessionId: SID, transcriptPath: transcript ?? self.transcript, cwd: cwd ?? self.cwd, hookEventName: event, reason: "exit", at: at)
    try FS.appendFile(w.paths.claudeSessionsQueue, p.queueLine + "\n", mode: 0o600)
  }

  func reply(_ r: SessionRecord = record()) { w.llm.onText { _ in ModelOutput(text: "", structured: r.json) } }

  var prompts: [String] { w.textRequests.map(\.prompt) }
  var stateJSON: JSONValue { (try? JSONParser.parse(try FS.readText(JSPath.join(w.state, "session-memory.json")))) ?? .null }
  func remove() { w.remove() }
}

final class LogLines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  func add(_ l: String) { lock.withLock { lines.append(l) } }
  var all: [String] { lock.withLock { lines } }
}

/// A text engine that waits until released (the overlap test).
private actor Gate {
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private var open = false
  private(set) var entered = 0
  func wait() async {
    entered += 1
    if open { return }
    await withCheckedContinuation { waiting.append($0) }
  }
  func release() {
    open = true
    for c in waiting { c.resume() }
    waiting = []
  }
}

private struct GatedEngine: TextEngine {
  let gate: Gate
  func run(_ r: TextRequest) async throws -> ModelOutput {
    await gate.wait()
    return ModelOutput(text: "", structured: record().json)
  }
}

private struct FailingEngine: TextEngine {
  func run(_ r: TextRequest) async throws -> ModelOutput { throw BotError("claude exited 1: FAKE failure") }
}

// MARK: the reader

@Suite("session memory: reader")
struct SessionReaderTests {
  static let root = "/Users/x/work/example-repo"
  static let cwd = "/Users/x/work/example-repo/sub"
  static let utc = KnowledgeFixture.utc

  func read(_ lines: [String]) -> SessionExcerpt {
    var off = 0
    let ls = lines.map { l -> Knowledge.Line in
      off += l.utf8.count + 1
      return Knowledge.Line(text: l, end: off)
    }
    return TranscriptReader.read(ls, end: off, root: Self.root, cwd: Self.cwd, timeZone: Self.utc)
  }

  @Test("excerpt lines: TOOLS, ASSISTANT (last 800), OWNER, PR, BRANCH; tool paths project-relative only")
  func excerptLines() {
    let c = Self.cwd
    let ex = read([
      Tx.assistant([Tx.text("옵션 A: TTL 캐시 / 옵션 B: 매번 조회"), Tx.tool("t1", "Edit", ["file_path": "/Users/x/work/example-repo/src/cache.ts"]),
        Tx.tool("t2", "Edit", ["file_path": "src/cache.ts"]), Tx.tool("t3", "Read", ["file_path": "/Users/x/.zshrc"]),
        Tx.tool("t4", "Bash", ["command": "npm test"]), Tx.tool("t5", "Write", ["file_path": "/Users/x/work/example-repo/../other/x.ts"])], at: "2026-01-15T01:00:00Z", cwd: c,
        extra: ["gitBranch": "feat/cache"]),
      Tx.results([("t1", true, "error output"), ("t2", false, "ok"), ("t4", false, "")], at: "2026-01-15T01:00:01Z", cwd: c),
      Tx.owner("B로 가자. 대신 통합 테스트 추가", at: "2026-01-15T01:01:00Z", cwd: c, extra: ["gitBranch": "feat/cache"]),
      Tx.prLink("https://github.com/example-org/example-repo/pull/7", at: "2026-01-15T01:30:00Z"),
      Tx.title("캐시 전략 변경"),
      Tx.assistant([Tx.text(String(repeating: "앞", count: 900) + " 결론: B안으로 끝")], at: "2026-01-15T01:40:00Z", cwd: c),
    ])
    // the branch is noted where it is first seen; a relative path resolves against the session's cwd (…/sub)
    #expect(
      ex.lines.map(\.text) == [
        "BRANCH: feat/cache",
        "TOOLS: Edit src/cache.ts ×0 ok · 1 errors, Edit sub/src/cache.ts ×1 ok, Read ×1 ok, Bash ×1 ok, Write ×1 ok",
        "[2026-01-15 01:00] ASSISTANT: 옵션 A: TTL 캐시 / 옵션 B: 매번 조회",
        "[2026-01-15 01:01] OWNER: B로 가자. 대신 통합 테스트 추가",
        "PR: https://github.com/example-org/example-repo/pull/7",
        "[2026-01-15 01:40] ASSISTANT: " + jsSlice(String(repeating: "앞", count: 900) + " 결론: B안으로 끝", -800),
      ])
    #expect(ex.recognised == 6 && ex.unrecognised == 0)
    #expect(ex.sessionId == SID && ex.gitBranch == "feat/cache" && ex.aiTitle == "캐시 전략 변경" && ex.prs.count == 1)
    #expect(ex.firstAt == 1_768_438_800_000 && ex.lastAt == 1_768_441_200_000)
    let ends = ex.lines.map(\.end)
    #expect(ends == ends.sorted(), "line ends never decrease")
  }

  @Test("dropped: thinking, tool input and output, sidechains, isMeta, other origins, unknown types, other keys, torn lines")
  func dropped() {
    let c = Self.cwd
    let ex = read([
      Tx.assistant([["type": "thinking", "thinking": "CANARY-THINKING-FAKE"], Tx.tool("t1", "Bash", ["command": "echo CANARY-BASH-FAKE"])], at: nil, cwd: c),
      Tx.results([("t1", false, "CANARY-RESULT-FAKE")], at: nil, cwd: c),
      Tx.owner("CANARY-SIDECHAIN-FAKE", at: nil, cwd: c, extra: ["isSidechain": true]),
      Tx.owner("CANARY-META-FAKE", at: nil, cwd: c, extra: ["isMeta": true]),
      Tx.owner("CANARY-ORIGIN-FAKE", at: nil, cwd: c, extra: ["origin": ["kind": "task-notification"]]),
      Tx.owner("평범한 질문", at: nil, cwd: c, extra: ["apiKey": "CANARY-KEY-FAKE", "token": "CANARY-TOKEN-FAKE"]),
      Tx.line(["type": "file-history-snapshot", "snapshot": ["x": "CANARY-UNKNOWN-FAKE"]]),
      Tx.line(["type": "summary", "summary": "CANARY-SUMMARY-FAKE"]),
      "{\"type\":\"user\",\"message\":{\"content\":\"CANARY-TORN-FAKE",
      "null",
    ])
    let all = ex.lines.map(\.text).joined(separator: "\n")
    #expect(!all.contains("CANARY"), "\(all)")
    #expect(ex.lines.map(\.text) == ["TOOLS: Bash ×1 ok", "[?] OWNER: 평범한 질문"])
    #expect(ex.recognised == 6 && ex.unrecognised == 4)
  }

  @Test("resuming at the end of any chunk loses no excerpt line")
  func resumeAnywhere() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-resume-")
    defer { FS.rm(dir, recursive: true) }
    let f = JSPath.join(dir, "t.jsonl")
    let c = Self.cwd
    var lines: [String] = []
    for i in 0..<6 {
      lines.append(Tx.assistant([Tx.text("제안 \(i)"), Tx.tool("t\(i)", "Edit", ["file_path": .string("/Users/x/work/example-repo/f\(i).ts")])], at: "2026-01-15T01:0\(i):00Z", cwd: c,
        extra: ["gitBranch": .string("b\(i % 2)")]))
      lines.append(Tx.prLink("https://github.com/example-org/example-repo/pull/\(i)", at: "2026-01-15T01:0\(i):10Z"))
      lines.append(Tx.owner("결정 \(i)", at: "2026-01-15T01:0\(i):20Z", cwd: c))
    }
    lines.append(Tx.assistant([Tx.text("마지막 결과")], at: "2026-01-15T01:59:00Z", cwd: c))
    try KnowledgeFixture.writeJSONL(f, lines)
    let all = try Knowledge.readNewLines(f, offset: 0)
    let full = TranscriptReader.read(all.lines, end: all.end, root: Self.root, cwd: c, timeZone: Self.utc).lines
    let ends = Array(Set(full.map(\.end))).sorted()
    for cut in ends {
      let before = full.filter { $0.end <= cut }.map(\.text)
      let rest = try Knowledge.readNewLines(f, offset: cut)
      let after = TranscriptReader.read(rest.lines, end: rest.end, root: Self.root, cwd: c, timeZone: Self.utc).lines.map(\.text)
      for l in full.map(\.text) where !before.contains(l) {
        #expect(after.contains(l), "cut at \(cut) lost: \(l)")
      }
    }
    // the chunker keeps a group together
    let groups = SessionMemory.chunks(full.map { Knowledge.Line(text: String(repeating: "x", count: 9000), end: $0.end) })
    for (a, b) in zip(groups, groups.dropFirst()) { #expect(a[a.count - 1].end != b[0].end) }
  }

  @Test("toolsLine caps at 12 facts")
  func toolsCap() {
    let facts = (0..<14).map { ToolFact(tool: "T\($0)", ok: 1) }
    #expect(TranscriptReader.toolsLine(facts) == "TOOLS: " + (0..<12).map { "T\($0) ×1 ok" }.joined(separator: ", ") + ", +2 more")
  }
}

// MARK: written formats (Swift fixtures)

@Suite("session memory: formats")
struct SessionFormatTests {
  @Test("session file, index line, prompt and file name are fixed formats")
  func formats() {
    let meta = SessionRecordText.Meta(
      project: "work-example-repo", sessionId: SID, startedAt: 1_768_438_800_000, lastAt: 1_768_441_200_000, branch: "feat/cache",
      prs: ["https://github.com/example-org/example-repo/pull/7"])
    let file = SessionRecordText.file(record(), meta: meta, timeZone: KnowledgeFixture.utc) { _ in true }
    #expect(
      file == """
        # 캐시 전략을 매번 조회로 변경
        - 기간: 2026-01-15 01:00 ~ 2026-01-15 01:40 · 프로젝트: work-example-repo · 세션: 0f1e2d3c
        - 브랜치: feat/cache
        - PR: https://github.com/example-org/example-repo/pull/7

        ## 결정
        - 캐시 → 매번 조회 — 정합성

        ## 결과
        - cache.ts 수정 — PR #7

        ## 과정
        - 처음엔 TTL을 검토

        ## 남은 일
        - 통합 테스트 추가

        """)
    let refused = SessionRecordText.file(record("zz 제목"), meta: meta, timeZone: KnowledgeFixture.utc) { !$0.contains("zz") && !$0.contains("브랜치") }
    #expect(jsStartsWith(refused, "# work-example-repo 작업 세션\n- 기간:"))
    #expect(!refused.contains("브랜치"))
    #expect(
      SessionRecordText.indexLine(day: "2026-01-15", project: "work-example-repo", title: "캐시\n변경", decisions: 1, results: 2, file: "owner-sessions/2026-01/x.md")
        == "- (2026-01-15 · work-example-repo) 캐시 변경 — 결정 1 · 결과 2 (owner-sessions/2026-01/x.md)")
    #expect(
      SessionRecordText.fileName(startedAt: 1_768_438_800_000, project: "work-예제 repo!", sessionId: SID, timeZone: KnowledgeFixture.utc)
        == "owner-sessions/2026-01/2026-01-15-work-예제-repo--0f1e2d3c.md")
    var off = Config.SessionMemory.Record()
    off.results = false
    #expect(
      SessionRecordText.prompt(existing: nil, project: "work-\"x\"", lines: ["[?] OWNER: a"], record: off)
        == "<existing_record>\n(none)\n</existing_record>\n\n<session project=\"work-x\">\n[?] OWNER: a\n</session>\nLeave these lists empty: results.")
  }

  @Test("the distill system prompt renders through persona() with only principal tokens")
  func template() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let p = try PersonaContext(cfg: root.config(), env: root.env(), pack: .none).render(SessionRecordText.template)
    #expect(jsStartsWith(p, "You keep a short work record of ONE of Alex's own Claude Code work sessions"))
    #expect(!p.contains("{{"))
  }
}

// MARK: the pass

@Suite("session memory: pass", .serialized)
struct SessionPassTests {
  @Test("a queued session → one record file, the index, the cursor; never the chat-decision files") @BotActor
  func recordsOneSession() async throws {
    var s = try SMWorld()
    defer { s.remove() }
    let decisionsFile = JSPath.join(s.w.knowledge, "owner-chat-decisions.md")
    let chatState = JSPath.join(s.w.state, "chat-decisions.json")
    try FS.mkdirp(s.w.knowledge)
    try FS.writeFile(decisionsFile, "- (2026-01-01 · work-example-repo) 기존 → 유지\n")
    try FS.writeFile(chatState, #"{"offsets":{},"lastRunAt":5}"#)
    try s.writeTranscript([
      Tx.assistant([Tx.text("옵션 A / 옵션 B"), Tx.tool("t1", "Edit", ["file_path": .string(JSPath.join(s.cwd, "src/cache.ts"))])], at: "2026-01-15T01:00:00Z", cwd: s.cwd,
        extra: ["gitBranch": "feat/cache"]),
      Tx.owner("B로 가자", at: "2026-01-15T01:01:00Z", cwd: s.cwd),
      Tx.prLink("https://github.com/example-org/example-repo/pull/7", at: "2026-01-15T01:30:00Z"),
    ])
    try s.queue()
    s.reply()
    let r = await s.memory().run(secrets: [], force: false)
    #expect(r.outcome == .ran && r.chunks == 1 && r.problems.isEmpty)
    #expect(r.written == ["owner-sessions/2026-01/2026-01-15-work-example-repo-0f1e2d3c.md"])
    let req = try #require(s.w.textRequests.first)
    #expect(req.schema == SessionRecord.jsonSchema && req.model == "sonnet" && req.timeoutSec == 300)
    #expect(jsStartsWith(req.prompt, "<existing_record>\n(none)\n</existing_record>\n\n<session project=\"work-example-repo\">\n"))
    #expect(req.prompt.contains("[2026-01-15 01:01] OWNER: B로 가자") && req.prompt.contains("TOOLS: Edit src/cache.ts ×1 ok"))
    let file = try FS.readText(JSPath.join(s.w.knowledge, r.written[0]))
    #expect(jsStartsWith(file, "# 캐시 전략을 매번 조회로 변경\n- 기간: 2026-01-15 01:00 ~ 2026-01-15 01:30 · 프로젝트: work-example-repo · 세션: 0f1e2d3c\n"))
    let index = try FS.readText(JSPath.join(s.w.knowledge, "owner-sessions.md"))
    #expect(index.contains("- (2026-01-15 · work-example-repo) 캐시 전략을 매번 조회로 변경 — 결정 1 · 결과 1 (owner-sessions/2026-01/2026-01-15-work-example-repo-0f1e2d3c.md)"))
    #expect(jsStartsWith(index, "# Alex의 작업 세션 기록 (최신순)\n"))
    let st = s.stateJSON
    #expect(st["v"] == 1 && st["lastRunAt"] == .number(Double(T0)) && st["since"] == .number(Double(T0)))
    let sess = try #require(st["sessions"]?[SID])
    #expect(sess["transcript"]?.stringValue == s.transcript && sess["project"] == "work-example-repo")
    #expect(sess["offset"]?.numberValue == Double(try FS.stat(s.transcript).size))
    #expect(sess["startedAt"] == .number(1_768_438_800_000) && sess["lastAt"] == .number(1_768_440_600_000))
    #expect(sess["file"]?.stringValue == r.written[0] && sess["record"]?["title"] == "캐시 전략을 매번 조회로 변경")
    #expect(st["warning"] == nil)
    #expect((try FS.stat(JSPath.join(s.w.knowledge, r.written[0]))).mode & 0o777 == 0o600)
    // single writer: the chat-decision files are untouched
    #expect(try FS.readText(decisionsFile) == "- (2026-01-01 · work-example-repo) 기존 → 유지\n")
    #expect(try FS.readText(chatState) == #"{"offsets":{},"lastRunAt":5}"#)
    // the next pass is not due; a forced one with nothing new makes no model run
    #expect(await s.memory().run(secrets: [], force: false).outcome == .notDue)
    #expect(await s.memory().run(secrets: [], force: true).chunks == 0)
    #expect(s.w.textRequests.count == 1)
  }

  @Test("incremental: appended lines are distilled with the existing record; the file is updated") @BotActor
  func incremental() async throws {
    let s = try SMWorld()
    defer { s.remove() }
    try s.writeTranscript([Tx.owner("캐시 바꾸자", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    try s.queue()
    s.reply()
    _ = await s.memory().run(secrets: [], force: true)
    try s.appendTranscript([Tx.owner("TTL은 버리자", at: "2026-01-15T02:00:00Z", cwd: s.cwd)])
    s.reply(record("캐시 전략 최종", results: [("TTL 제거", ""), ("cache.ts 수정", "PR #7")]))
    // still active, no new event: it waits (idle scan) …
    #expect(await s.memory().run(secrets: [], force: true).chunks == 0)
    // … until the session ends again (a newer SessionEnd/PreCompact pointer)
    try s.queue(event: "PreCompact", at: 1_768_446_100)
    let r = await s.memory().run(secrets: [], force: true)
    #expect(r.chunks == 1)
    try #require(s.w.textRequests.count == 2)
    let second = s.w.textRequests[1].prompt
    #expect(second.contains(JSONWriter.stringify(record().json)), "the existing record goes back in")
    #expect(second.contains("OWNER: TTL은 버리자") && !second.contains("캐시 바꾸자"), "only the new lines")
    let file = try FS.readText(JSPath.join(s.w.knowledge, "owner-sessions/2026-01/2026-01-15-work-example-repo-0f1e2d3c.md"))
    #expect(jsStartsWith(file, "# 캐시 전략 최종\n- 기간: 2026-01-15 01:00 ~ 2026-01-15 02:00"))
    #expect(file.contains("## 결과\n- TTL 제거\n- cache.ts 수정 — PR #7\n"))
  }

  @Test("privacy canaries: nothing outside the allowlist reaches the model, a file or the log") @BotActor
  func canaries() async throws {
    let s = try SMWorld(terms: ["zzsideproj"])
    defer { s.remove() }
    let c = s.cwd
    let secret = "FAKEknownsecretvalue0001"
    try s.writeTranscript(
      [
        Tx.assistant([["type": "thinking", "thinking": "CANARY-THINKING-FAKE"], ["type": "redacted_thinking", "data": "CANARY-REDACTED-FAKE"],
          Tx.text("CANARY-ASSISTANT-HEAD-FAKE " + String(repeating: "가", count: 900) + " 결론: B안"),
          Tx.tool("t1", "Bash", ["command": "cat ~/.env # CANARY-BASH-FAKE"]),
          Tx.tool("t2", "mcp__claude_ai_Slack__slack_send_message", ["text": "CANARY-MCP-FAKE", "channel": "C0FAKE"]),
          Tx.tool("t3", "Read", ["file_path": .string(JSPath.join(s.w.home, ".ssh", "CANARY-OUTSIDE-PATH-FAKE"))]),
          Tx.tool("t4", "Edit", ["file_path": .string(JSPath.join(c, "src", "cache.ts")), "old_string": "CANARY-EDIT-INPUT-FAKE", "new_string": "x"])],
          at: "2026-01-15T01:00:00Z", cwd: c, extra: ["gitBranch": "feat/cache"]),
        Tx.results([("t1", false, "CANARY-RESULT-FAKE"), ("t4", true, "CANARY-ERROR-OUTPUT-FAKE")], at: "2026-01-15T01:00:05Z", cwd: c),
        Tx.owner("CANARY-SIDECHAIN-FAKE", at: "2026-01-15T01:00:06Z", cwd: c, extra: ["isSidechain": true]),
        Tx.assistant([Tx.text("CANARY-SIDECHAIN-ASSISTANT-FAKE")], at: "2026-01-15T01:00:07Z", cwd: c, extra: ["isSidechain": true]),
        Tx.owner("<command-name>CANARY-META-FAKE</command-name>", at: nil, cwd: c, extra: ["isMeta": true]),
        Tx.owner("CANARY-ORIGIN-FAKE", at: nil, cwd: c, extra: ["origin": ["kind": "task-notification"]]),
        Tx.line(["type": "file-history-snapshot", "snapshot": ["CANARY-UNKNOWN-KEY-FAKE": "CANARY-UNKNOWN-FAKE"]]),
        Tx.line(["type": "summary", "summary": "CANARY-SUMMARY-FAKE", "leafUuid": "x"]),
        Tx.owner("B로 가자 <system-reminder>CANARY-REMINDER-FAKE</system-reminder>", at: "2026-01-15T01:01:00Z", cwd: c,
          extra: ["apiKey": "sk-ant-FAKECANARYKEY0000000000", "password": "CANARY-PASSWORD-FAKE"]),
        Tx.owner("<pasted_content id=\"1\">CANARY-PASTE-FAKE</pasted_content> 이 로그 봐줘", at: "2026-01-15T01:02:00Z", cwd: c),
        Tx.owner("토큰은 xoxb-FAKECANARYTOKEN0001 이거 써", at: "2026-01-15T01:03:00Z", cwd: c),
        Tx.owner("zzsideproj 얘기 CANARY-PRIVATE-FAKE", at: "2026-01-15T01:04:00Z", cwd: c),
        Tx.owner("값은 \(secret) 이야 CANARY-SECRET-FAKE", at: "2026-01-15T01:05:00Z", cwd: c),
        Tx.prLink("https://github.com/example-org/example-repo/pull/7", at: "2026-01-15T01:30:00Z"),
        Tx.prLink("https://github.com/example-org/zzsideproj/pull/CANARY-PR-FAKE", at: "2026-01-15T01:31:00Z"),
        Tx.title("zzsideproj CANARY-AITITLE-FAKE"),
        Tx.assistant([Tx.text("브랜치를 옮겼어요")], at: "2026-01-15T01:32:00Z", cwd: c, extra: ["gitBranch": "feat/zzsideproj-CANARY-BRANCH-FAKE"]),
      ], tail: "{\"type\":\"user\",\"message\":{\"content\":\"CANARY-TORN-FAKE")
    try s.queue()
    s.reply()
    let r = await s.memory().run(secrets: [secret], force: true)
    #expect(r.outcome == .ran && r.chunks == 1, "\(r)")
    #expect(r.dropped["token-pattern"] == 1 && r.dropped["private-term"] == 3 && r.dropped["known-secret"] == 1, "\(r.dropped)")
    let sent = s.w.textRequests.map { $0.prompt + "\n" + $0.system }.joined(separator: "\n")
    #expect(!sent.contains("CANARY"), "\(sent)")
    #expect(sent.contains("OWNER: B로 가자") && sent.contains("OWNER: [붙여넣은 내용] 이 로그 봐줘"))
    #expect(
      sent.contains("TOOLS: Bash ×1 ok, mcp__claude_ai_Slack__slack_send_message ×1 ok, Read ×1 ok, Edit src/cache.ts ×0 ok · 1 errors"), "\(sent)")
    for (p, t) in KnowledgeFixture.tree(s.w.paths.dataRoot) + KnowledgeFixture.tree(s.w.state) {
      #expect(!t.contains("CANARY"), "\(p)")
      #expect(!t.contains(secret) && !t.contains("zzsideproj"), "\(p)")
    }
    #expect(!s.logs.all.joined().contains("CANARY"), "\(s.logs.all)")
    #expect(s.logs.all.contains { $0 == "걸러낸 줄: known-secret 1, private-term 3, token-pattern 1" }, "\(s.logs.all)")
    let dropped = s.stateJSON["dropped"]
    #expect(dropped?["token-pattern"] == 1 && dropped?["private-term"] == 3 && dropped?["known-secret"] == 1 && dropped?.objectValue?.count == 3)
    let sess = s.stateJSON["sessions"]?[SID]
    #expect(sess?["branch"] == "feat/cache" && sess?["prs"] == ["https://github.com/example-org/example-repo/pull/7"] && sess?["aiTitle"] == nil)
  }

  @Test("record fields failing the egress filter are dropped before they are stored or written") @BotActor
  func recordEgress() async throws {
    let s = try SMWorld(terms: ["zzsideproj"])
    defer { s.remove() }
    try s.writeTranscript([Tx.owner("캐시 바꾸자", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    try s.queue()
    s.reply(record("zzsideproj 제목", decisions: [("캐시", "매번 조회", ""), ("키", "ghp_FAKEaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 사용", "")], open: ["zzsideproj 정리"]))
    let r = await s.memory().run(secrets: [], force: true)
    #expect(r.dropped == ["private-term": 2, "token-pattern": 1], "\(r.dropped)")
    let st = s.stateJSON["sessions"]?[SID]?["record"]
    #expect(st?["title"] == "" && st?["decisions"]?.arrayValue?.count == 1 && st?["open"]?.arrayValue?.count == 0)
    let file = try FS.readText(JSPath.join(s.w.knowledge, r.written[0]))
    #expect(jsStartsWith(file, "# work-example-repo 작업 세션\n"))
    #expect(!file.contains("zzsideproj") && !file.contains("ghp_"))
  }

  @Test("record toggles: switched-off sections are asked empty and never written") @BotActor
  func toggles() async throws {
    let s = try SMWorld { $0.sessionMemory.record.results = false; $0.sessionMemory.record.process = false }
    defer { s.remove() }
    try s.writeTranscript([Tx.owner("캐시 바꾸자", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    try s.queue()
    s.reply()
    let r = await s.memory().run(secrets: [], force: true)
    #expect(s.w.textRequests[0].prompt.hasSuffix("\nLeave these lists empty: results, process."))
    let file = try FS.readText(JSPath.join(s.w.knowledge, r.written[0]))
    #expect(file.contains("## 결정") && file.contains("## 남은 일") && !file.contains("## 결과") && !file.contains("## 과정"))
  }

  @Test("off, no projects, own runs, other projects: no model run, nothing written") @BotActor
  func negatives() async throws {
    // disabled
    var s = try SMWorld { $0.sessionMemory.enabled = false }
    try s.writeTranscript([Tx.owner("캐시", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    try s.queue()
    #expect(await s.memory().run(secrets: [], force: true).outcome == .disabled)
    #expect(s.w.textRequests.isEmpty && !FS.exists(JSPath.join(s.w.state, "session-memory.json")) && !FS.exists(JSPath.join(s.w.knowledge, "owner-sessions")))
    s.remove()
    // no projects
    s = try SMWorld { $0.knowledge.chatDecisions = nil }
    try s.writeTranscript([Tx.owner("캐시", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    try s.queue()
    #expect(await s.memory().run(secrets: [], force: true).outcome == .noProjects)
    s.remove()
    // the bot's own run (cwd under the data root, even when a project root contains it) and a side project
    s = try SMWorld()
    defer { s.remove() }
    s.w.ctx.cfg.knowledge.chatDecisions = .init(projects: ["~/work/example-repo", s.w.paths.dataRoot], intervalMin: 30, model: "sonnet")
    let own = JSPath.join(s.w.paths.dataRoot, "workspace")
    try s.writeTranscript([Tx.owner("봇 실행", at: "2026-01-15T01:00:00Z", cwd: own)])
    try s.queue(cwd: own)
    let side = JSPath.join(s.w.home, "work", "zzside", "x.jsonl")
    try KnowledgeFixture.writeJSONL(side, [Tx.owner("사이드", at: "2026-01-15T01:00:00Z", cwd: JSPath.join(s.w.home, "work", "zzside"))])
    try s.queue(cwd: JSPath.join(s.w.home, "work", "zzside"), transcript: side)
    s.reply()
    let r = await s.memory().run(secrets: [], force: true)
    #expect(r.outcome == .ran && r.chunks == 0 && s.w.textRequests.isEmpty)
    #expect(!FS.exists(JSPath.join(s.w.knowledge, "owner-sessions")) && !FS.exists(JSPath.join(s.w.knowledge, "owner-sessions.md")))
  }

  @Test("audience owner: records under state/session-memory, nothing under knowledge/; switching moves them") @BotActor
  func audience() async throws {
    var s = try SMWorld()
    defer { s.remove() }
    try s.writeTranscript([Tx.owner("캐시", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    try s.queue()
    s.reply()
    let r1 = await s.memory().run(secrets: [], force: true)
    #expect(FS.exists(JSPath.join(s.w.knowledge, r1.written[0])))
    s.w.ctx.cfg.sessionMemory.audience = .owner
    try s.appendTranscript([Tx.owner("TTL 버리자", at: "2026-01-15T02:00:00Z", cwd: s.cwd)])
    _ = await s.memory().run(secrets: [], force: true)
    let ownerBase = JSPath.join(s.w.state, "session-memory")
    #expect(FS.exists(JSPath.join(ownerBase, r1.written[0])) && FS.exists(JSPath.join(ownerBase, "owner-sessions.md")))
    #expect(!FS.exists(JSPath.join(s.w.knowledge, "owner-sessions")) && !FS.exists(JSPath.join(s.w.knowledge, "owner-sessions.md")))
    #expect(KnowledgeFixture.tree(s.w.knowledge).allSatisfy { !$0.path.contains("owner-sessions") })
    // a project taken off the allowlist is no longer listed
    s.w.ctx.cfg.knowledge.chatDecisions = .init(projects: ["~/work/other"], intervalMin: 30, model: "sonnet")
    _ = await s.memory().run(secrets: [], force: true)
    #expect(!(try FS.readText(JSPath.join(ownerBase, "owner-sessions.md"))).contains("- ("))
  }

  @Test("a transcript with no recognised entries: warning, nothing written; a failing model: warning, offset kept, no throw") @BotActor
  func warnings() async throws {
    var s = try SMWorld()
    defer { s.remove() }
    try s.writeTranscript([Tx.line(["type": "future-format", "x": 1]), "not json"])
    try s.queue()
    let r = await s.memory().run(secrets: [], force: true)
    #expect(r.problems == ["unrecognised"] && s.w.textRequests.isEmpty)
    #expect(s.stateJSON["warning"]?["kind"] == "unrecognised" && s.stateJSON["warning"]?["count"] == 1 && s.stateJSON["warning"]?["at"] == .number(Double(T0)))
    let size = Double(try FS.stat(s.transcript).size)
    #expect(s.stateJSON["sessions"]?[SID]?["unrecognised"] == .number(size) && s.stateJSON["sessions"]?[SID]?["file"] == nil)
    #expect(!FS.exists(JSPath.join(s.w.knowledge, "owner-sessions")))
    // warned once: the next pass does not read it again (the warning stays until a clean pass)
    #expect(await s.memory().run(secrets: [], force: true).problems.isEmpty)
    #expect(s.stateJSON["warning"]?["kind"] == "unrecognised")
    // a real session now, with a model that fails
    try s.writeTranscript([Tx.owner("캐시", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    let r2 = await s.memory(FailingEngine()).run(secrets: [], force: true)
    #expect(r2.problems == ["distill-failed"])
    #expect(s.stateJSON["warning"]?["kind"] == "distill-failed")
    #expect(s.stateJSON["sessions"]?[SID]?["offset"] == 0)
    // a reply that is no record
    s.w.llm.onText { _ in ModelOutput(text: "not a record") }
    #expect(await s.memory().run(secrets: [], force: true).problems == ["distill-failed"])
    // structured missing but the text is the record: accepted; a clean pass clears the warning
    s.w.llm.onText { _ in ModelOutput(text: JSONWriter.stringify(record().json)) }
    let ok = await s.memory().run(secrets: [], force: true)
    #expect(ok.problems.isEmpty && ok.chunks == 1)
    #expect(s.stateJSON["warning"] == nil)
  }

  @Test("overlap: a second call returns at once while a pass runs; a pass in another process (the lock) too") @BotActor
  func overlap() async throws {
    let s = try SMWorld()
    defer { s.remove() }
    try s.writeTranscript([Tx.owner("캐시", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    try s.queue()
    let gate = Gate()
    let m = s.memory(GatedEngine(gate: gate))
    let first = Task { @BotActor in await m.run(secrets: [], force: true) }
    while await gate.entered == 0 { await Task.yield() }
    #expect(await m.run(secrets: [], force: true).outcome == .busy)
    await m.maybeRun(secrets: [])  // returns at once
    await gate.release()
    #expect(await first.value.outcome == .ran)
    // another process holding the pass lock
    let fd = open(JSPath.join(s.w.state, "session-memory.lock"), O_RDWR | O_CREAT, 0o600)
    defer { close(fd) }
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(await s.memory().run(secrets: [], force: true).outcome == .busy)
    flock(fd, LOCK_UN)
  }

  @Test("budget: maxChunksPerRun cuts a long session; the next pass continues where it stopped") @BotActor
  func budget() async throws {
    let s = try SMWorld { $0.sessionMemory.maxChunksPerRun = 1 }
    defer { s.remove() }
    let filler = String(repeating: "설명 ", count: 200)
    try s.writeTranscript((0..<60).map { Tx.owner("턴 \($0) \(filler)", at: "2026-01-15T01:\(jsPadStart(String($0), 2, "0")):00Z", cwd: s.cwd) })
    try s.queue()
    s.reply()
    let r1 = await s.memory().run(secrets: [], force: true)
    #expect(r1.chunks == 1)
    let off1 = s.stateJSON["sessions"]?[SID]?["offset"]?.numberValue ?? 0
    let size = Double(try FS.stat(s.transcript).size)
    #expect(off1 > 0 && off1 < size)
    _ = await s.memory().run(secrets: [], force: true)
    let off2 = s.stateJSON["sessions"]?[SID]?["offset"]?.numberValue ?? 0
    #expect(off2 > off1)
    try #require(s.w.textRequests.count == 2)
    let p1 = s.w.textRequests[0].prompt
    let p2 = s.w.textRequests[1].prompt
    #expect(p1.contains("OWNER: 턴 0 ") && !p2.contains("OWNER: 턴 0 ") && p2.contains(JSONWriter.stringify(record().json)))
  }

  @Test("idle scan: an allowlisted transcript idle for idleMin with no SessionEnd is picked up; an active one waits; seed widens the window") @BotActor
  func idleScan() async throws {
    let s = try SMWorld()
    defer { s.remove() }
    s.reply()
    // first pass: `since` = now; nothing yet
    #expect(await s.memory().run(secrets: [], force: true).chunks == 0)
    try s.writeTranscript([Tx.owner("캐시", at: "2026-01-15T03:10:00Z", cwd: s.cwd)])
    let clock = s.w.clock
    KnowledgeFixture.setMtime(s.transcript, Double(T0 + 10 * 60_000))
    clock.set(T0 + 20 * 60_000)  // active 10 minutes ago: waits
    #expect(await s.memory().run(secrets: [], force: true).chunks == 0)
    clock.set(T0 + 45 * 60_000)  // idle for 35 minutes ≥ idleMin 30
    #expect(await s.memory().run(secrets: [], force: true).chunks == 1)
    // an old transcript (before `since`) only after `seed`
    let old = JSPath.join(s.folder, "old-FAKE.jsonl")
    try KnowledgeFixture.writeJSONL(old, [Tx.owner("예전 작업", at: "2025-12-20T01:00:00Z", cwd: s.cwd)])
    KnowledgeFixture.setMtime(old, Double(T0 - 20 * 86_400_000))
    #expect(await s.memory().run(secrets: [], force: true).chunks == 0)
    // a folder named for another project is never opened, whatever its transcripts claim
    let elsewhere = JSPath.join(s.projects, "-Users-someone-zzside", "x-FAKE.jsonl")
    try KnowledgeFixture.writeJSONL(elsewhere, [Tx.owner("사이드", at: "2025-12-20T01:00:00Z", cwd: s.cwd)])
    KnowledgeFixture.setMtime(elsewhere, Double(T0 - 20 * 86_400_000))
    #expect(try s.memory().seed() == 2)
    #expect(await s.memory().run(secrets: [], force: true).chunks == 1)
    #expect(s.stateJSON["sessions"]?["old-FAKE"]?["project"] == "work-example-repo")
  }

  @Test("retention: past keepDays files are archived (or deleted), records dropped, the index skips them; keepSessions caps the index") @BotActor
  func retention() async throws {
    var s = try SMWorld { $0.sessionMemory.keepDays = 10; $0.sessionMemory.keepSessions = 1 }
    defer { s.remove() }
    let second = JSPath.join(s.folder, "second-FAKE.jsonl")
    try s.writeTranscript([Tx.owner("첫 세션", at: "2026-01-15T01:00:00Z", cwd: s.cwd)])
    try KnowledgeFixture.writeJSONL(second, [Tx.owner("둘째 세션", at: "2026-01-15T02:00:00Z", cwd: s.cwd)])
    try s.queue()
    try s.queue(transcript: second)
    s.reply()
    let r = await s.memory().run(secrets: [], force: true)
    #expect(r.written.count == 2)
    let index = try FS.readText(JSPath.join(s.w.knowledge, "owner-sessions.md"))
    #expect(jsSplit(index, "\n").filter { jsStartsWith($0, "- (") }.count == 1, "keepSessions 1")
    #expect(index.contains("second-F"), "newest first")
    s.w.clock.set(T0 + 11 * 86_400_000)
    _ = await s.memory().run(secrets: [], force: true)
    // Archived owner-only (REVIEW-W2 M10, lead decision): state/session-memory/archive/, nothing left under knowledge/.
    let archived = JSPath.join(s.w.state, "session-memory", "archive", "2026-01")
    #expect(((try? FS.readdir(archived)) ?? []).count == 2)
    #expect(!FS.exists(JSPath.join(s.w.knowledge, "owner-sessions", "archive")))
    #expect(s.stateJSON["sessions"]?[SID]?["file"]?.stringValue.map { jsStartsWith($0, "archive/2026-01/") } == true)
    #expect(s.stateJSON["sessions"]?[SID]?["archived"] == true && s.stateJSON["sessions"]?[SID]?["record"] == nil)
    #expect(!(try FS.readText(JSPath.join(s.w.knowledge, "owner-sessions.md"))).contains("- ("))
    // delete instead of archive
    s.w.ctx.cfg.sessionMemory.retention = .delete
    try s.appendTranscript([Tx.owner("재개", at: "2026-01-26T05:00:00Z", cwd: s.cwd)])
    try s.queue(at: (T0 + 11 * 86_400_000) / 1000)  // resumed, ended again
    _ = await s.memory().run(secrets: [], force: true)
    let resumed = s.stateJSON["sessions"]?[SID]
    #expect(resumed?["archived"] == nil && resumed?["file"]?.stringValue == "owner-sessions/2026-01/2026-01-26-work-example-repo-0f1e2d3c.md")
    s.w.clock.set(T0 + 30 * 86_400_000)
    _ = await s.memory().run(secrets: [], force: true)
    #expect(!FS.exists(JSPath.join(s.w.knowledge, "owner-sessions/2026-01/2026-01-26-work-example-repo-0f1e2d3c.md")))
    #expect(s.stateJSON["sessions"]?[SID]?["archived"] == true && s.stateJSON["sessions"]?[SID]?["file"] == nil)
  }
}

// MARK: the CLI

@Suite("session memory: CLI", .serialized)
struct SessionCommandTests {
  final class Out: @unchecked Sendable {
    private let lock = NSLock()
    private var o: [String] = []
    private var e: [String] = []
    func out(_ s: String) { lock.withLock { o.append(s) } }
    func err(_ s: String) { lock.withLock { e.append(s) } }
    var stdout: String { lock.withLock { o.joined(separator: "\n") } }
    var stderr: String { lock.withLock { e.joined(separator: "\n") } }
  }

  @Test("session-memory status | seed | dry --excerpt | run, and the usage") @BotActor
  func cli() async throws {
    let s = try SMWorld()
    defer { s.remove() }
    try s.writeTranscript([Tx.owner("캐시 바꾸자", at: "2026-01-15T01:00:00Z", cwd: s.cwd), Tx.owner("토큰 xoxb-FAKEabcdefghijk", at: nil, cwd: s.cwd)])
    let k = BotKnowledge(ctx: s.w.ctx, text: s.w.llm, projectsDir: s.projects)
    var o = Out()
    #expect(await KnowledgeCommands.sessionMemory(k, args: ["status"], secrets: [], out: o.out, err: o.err) == 0)
    #expect(jsStartsWith(o.stdout, "enabled=true · audience=answer · projects=1 · record=decisions,results,process\nlastRunAt=- · since=- · sessions=0"))
    o = Out()
    #expect(await KnowledgeCommands.sessionMemory(k, args: ["dry", s.transcript, s.cwd, "--excerpt"], secrets: [], out: o.out, err: o.err) == 0)
    #expect(o.stdout == "project=work-example-repo · 항목 2개 (모르는 줄 0개) · 발췌 1줄 · 걸러냄 token-pattern 1\n\n[2026-01-15 01:00] OWNER: 캐시 바꾸자")
    #expect(s.w.textRequests.isEmpty && !FS.exists(JSPath.join(s.w.state, "session-memory.json")), "dry writes nothing")
    o = Out()
    s.reply()
    #expect(await KnowledgeCommands.sessionMemory(k, args: ["dry", s.transcript, s.cwd], secrets: [], out: o.out, err: o.err) == 0)
    #expect(o.stdout.contains("\n\n# 캐시 전략을 매번 조회로 변경\n") && !FS.exists(JSPath.join(s.w.knowledge, "owner-sessions")))
    o = Out()
    #expect(await KnowledgeCommands.sessionMemory(k, args: ["dry", s.transcript, "/tmp/elsewhere"], secrets: [], out: o.out, err: o.err) == 0)
    #expect(o.stdout == "project=(업무 프로젝트 아님 → 건너뜀)")
    o = Out()
    #expect(await KnowledgeCommands.sessionMemory(k, args: ["seed"], secrets: [], out: o.out, err: o.err) == 0)
    #expect(o.stdout == "최근 180일의 업무 세션 1개를 다음 회차부터 기록해요")
    o = Out()
    KnowledgeFixture.setMtime(s.transcript, Double(T0 - 3_600_000))  // idle for an hour
    #expect(await KnowledgeCommands.sessionMemory(k, args: ["run"], secrets: [], out: o.out, err: o.err) == 0)
    #expect(o.stdout == "요약 1회 · 기록 1개 갱신")
    o = Out()
    #expect(await KnowledgeCommands.sessionMemory(k, args: ["dry"], secrets: [], out: o.out, err: o.err) == 1)
    #expect(o.stderr == KnowledgeCommands.sessionMemoryUsage)
    #expect(await KnowledgeCommands.sessionMemory(k, args: [], secrets: [], out: o.out, err: o.err) == 1)
  }

  @Test("session-memory run when off; chat-decisions-dry usage") @BotActor
  func offAndUsage() async throws {
    let s = try SMWorld { $0.sessionMemory.enabled = false }
    defer { s.remove() }
    let k = BotKnowledge(ctx: s.w.ctx, text: s.w.llm, projectsDir: s.projects)
    let o = Out()
    #expect(await KnowledgeCommands.sessionMemory(k, args: ["run"], secrets: [], out: o.out, err: o.err) == 1)
    #expect(o.stderr == "작업 기록이 꺼져 있어요 (config sessionMemory.enabled)")
    let o2 = Out()
    #expect(await KnowledgeCommands.chatDecisionsDry(k, args: ["only-one"], out: o2.out, err: o2.err) == 1)
    #expect(o2.stderr == "사용법: chat-decisions-dry <transcript.jsonl> <session cwd> [lastTurns]")
  }
}
