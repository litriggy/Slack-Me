// Agent H (private/knowledge-hub): Claude Code's compaction summaries as RECAP lines of session records. Only with the
// switch (hub.enabled && hub.collect.recaps); off, every excerpt is exactly what the reader gave before RECAP existed.
// Synthetic transcripts only (FAKE values, a fixture HOME under a temp dir).
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let RT0 = 1_768_446_245_678  // 2026-01-15T03:04:05.678Z
private let RSID = "0f1e2d3c-FAKE-4ccc-8ddd-000000000002"

/// Transcript lines with the keys Claude Code writes (this file's own helpers).
private enum RecapTx {
  static func line(_ o: JSONValue) -> String { JSONWriter.stringify(o) }
  static func base(_ type: String, _ at: String?, cwd: String, extra: JSObject = [:]) -> JSObject {
    var o: JSObject = ["type": .string(type), "sessionId": .string(RSID), "cwd": .string(cwd)]
    if let at { o["timestamp"] = .string(at) }
    for (k, v) in extra { o[k] = v }
    return o
  }
  static func owner(_ text: String, at: String?, cwd: String) -> String {
    var o = base("user", at, cwd: cwd)
    o["message"] = ["role": "user", "content": .string(text)]
    return line(.object(o))
  }
  static func assistant(_ text: String, tool: (String, String)? = nil, at: String?, cwd: String) -> String {
    var o = base("assistant", at, cwd: cwd)
    var blocks: [JSONValue] = [["type": "text", "text": .string(text)]]
    if let tool { blocks.append(["type": "tool_use", "id": .string(tool.0), "name": .string(tool.1), "input": ["command": "true"]]) }
    o["message"] = ["role": "assistant", "content": .array(blocks)]
    return line(.object(o))
  }
  /// The compaction summary entry: type user, isCompactSummary true, isVisibleInTranscriptOnly true, a string content.
  static func summary(_ text: JSONValue, at: String?, cwd: String, flag: JSONValue = true) -> String {
    var o = base("user", at, cwd: cwd, extra: ["isCompactSummary": flag, "isVisibleInTranscriptOnly": true])
    o["message"] = ["role": "user", "content": text]
    return line(.object(o))
  }
}

private let standardOpening = "This session is being continued from a previous conversation that ran out of context. The conversation is summarized below:"

@Suite("session memory: RECAP lines")
struct RecapReaderTests {
  static let root = "/Users/x/work/example-repo"
  static let cwd = "/Users/x/work/example-repo"
  static let utc = KnowledgeFixture.utc

  func lines(_ ls: [String]) -> (lines: [Knowledge.Line], end: Int) {
    var off = 0
    let out = ls.map { l -> Knowledge.Line in
      off += l.utf8.count + 1
      return Knowledge.Line(text: l, end: off)
    }
    return (out, off)
  }

  /// One transcript with every summary shape the switch must leave alone when off.
  var mixed: [String] {
    let c = Self.cwd
    return [
      RecapTx.assistant("옵션 A / 옵션 B", tool: ("t1", "Bash"), at: "2026-01-15T01:00:00Z", cwd: c),
      RecapTx.summary(.string("\(standardOpening)\nAnalysis: CANARY-RECAP-FAKE 앞부분\nSummary: 남은 일은 테스트"), at: "2026-01-15T01:10:00Z", cwd: c),
      // a summary whose text does not open the standard way: cleanOwnerText keeps it, so today it is an OWNER line
      RecapTx.summary(.string("요약: 캐시는 B안, 테스트 남음"), at: "2026-01-15T01:11:00Z", cwd: c),
      // content as blocks, and a flag that is not literally true: never a recap
      RecapTx.summary(.array([["type": "text", "text": "블록 요약 FAKE"]]), at: "2026-01-15T01:12:00Z", cwd: c),
      RecapTx.summary(.string("문자열 플래그 FAKE"), at: "2026-01-15T01:13:00Z", cwd: c, flag: "true"),
      RecapTx.owner("B로 가자", at: "2026-01-15T01:20:00Z", cwd: c),
    ]
  }

  @Test("switch off (the default and false): the excerpt is exactly today's, summaries included")
  func off() {
    let (ls, end) = lines(mixed)
    let byDefault = TranscriptReader.read(ls, end: end, root: Self.root, cwd: Self.cwd, timeZone: Self.utc)
    let off = TranscriptReader.read(ls, end: end, root: Self.root, cwd: Self.cwd, timeZone: Self.utc, recaps: false)
    #expect(byDefault == off)
    // Today's reader: the standard summary is dropped by cleanOwnerText; the others read as the owner's turns.
    #expect(
      off.lines.map(\.text) == [
        "TOOLS: Bash ×1 ok",
        "[2026-01-15 01:00] ASSISTANT: 옵션 A / 옵션 B",
        "[2026-01-15 01:11] OWNER: 요약: 캐시는 B안, 테스트 남음",
        "[2026-01-15 01:12] OWNER: 블록 요약 FAKE",
        "[2026-01-15 01:13] OWNER: 문자열 플래그 FAKE",
        "[2026-01-15 01:20] OWNER: B로 가자",
      ])
    // The skipped summary still moves the resume point: the first group is complete where it ends.
    #expect(off.lines.map(\.end) == [ls[1].end, ls[1].end, ls[2].end, ls[3].end, ls[4].end, ls[5].end])
    #expect(off.recognised == 6 && off.unrecognised == 0)
    #expect(off.firstAt == 1_768_438_800_000 && off.lastAt == 1_768_440_000_000)
    #expect(!off.lines.contains { $0.text.contains("RECAP") || $0.text.contains("CANARY") })
  }

  @Test("switch on: a summary is one RECAP line, its last 6,000 units, in its own group; other shapes as today")
  func on() {
    let c = Self.cwd
    let long = standardOpening + " CANARY-HEAD-FAKE " + String(repeating: "가나다 ", count: 3000) + " 다음 단계: 통합 테스트 추가"
    let ls0 = [
      RecapTx.assistant("옵션 A / 옵션 B", tool: ("t1", "Bash"), at: "2026-01-15T01:00:00Z", cwd: c),
      RecapTx.summary(.string(long), at: "2026-01-15T01:10:00Z", cwd: c),
    ] + Array(mixed.dropFirst(2))
    let (ls, end) = lines(ls0)
    let ex = TranscriptReader.read(ls, end: end, root: Self.root, cwd: Self.cwd, timeZone: Self.utc, recaps: true)
    let expectedRecap = "[2026-01-15 01:10] RECAP: " + jsSlice(jsTrim(JSRegex(#"\s+"#, "g").replace(long, with: " ")), -TranscriptReader.maxRecapChars)
    #expect(
      ex.lines.map(\.text) == [
        "TOOLS: Bash ×1 ok",
        "[2026-01-15 01:00] ASSISTANT: 옵션 A / 옵션 B",
        expectedRecap,
        "[2026-01-15 01:11] RECAP: 요약: 캐시는 B안, 테스트 남음",
        "[2026-01-15 01:12] OWNER: 블록 요약 FAKE",
        "[2026-01-15 01:13] OWNER: 문자열 플래그 FAKE",
        "[2026-01-15 01:20] OWNER: B로 가자",
      ])
    let recap = ex.lines[2].text
    #expect(jsLength(recap) == jsLength("[2026-01-15 01:10] RECAP: ") + TranscriptReader.maxRecapChars)
    #expect(!recap.contains("CANARY-HEAD-FAKE") && recap.hasSuffix("다음 단계: 통합 테스트 추가"))
    // The segment before it is flushed where the summary starts; the RECAP line is complete where its entry ends.
    #expect(ex.lines[0].end == ls[0].end && ex.lines[1].end == ls[0].end && ex.lines[2].end == ls[1].end && ex.lines[3].end == ls[2].end)
    let ends = ex.lines.map(\.end)
    #expect(ends == ends.sorted())
    #expect(ex.recognised == 6 && ex.unrecognised == 0)
    #expect(!ex.lines.contains { jsStartsWith($0.text, "[2026-01-15 01:10] OWNER") })
  }

  @Test("an empty summary gives no line; the reader version moved on")
  func emptyAndVersion() {
    let (ls, end) = lines([RecapTx.summary(.string("   "), at: "2026-01-15T01:10:00Z", cwd: Self.cwd)])
    let ex = TranscriptReader.read(ls, end: end, root: Self.root, cwd: Self.cwd, timeZone: Self.utc, recaps: true)
    #expect(ex.lines.isEmpty && ex.recognised == 1)
    #expect(TranscriptReader.version == 2)
  }

  @Test("the distil prompt explains RECAP lines as Claude's summary, not the owner's words")
  func prompt() throws {
    let r = try TempDataRoot()
    defer { r.remove() }
    let p = try PersonaContext(cfg: r.config(), env: r.env(), pack: .none).render(SessionRecordText.template)
    #expect(jsStartsWith(p, "You keep a short work record of ONE of Alex's own Claude Code work sessions"))
    #expect(p.contains("A RECAP line is Claude Code's own summary") && p.contains("Claude's words, not\nthe OWNER's"))
    #expect(!p.contains("{{"))
  }
}

@Suite("session memory: RECAP in a pass", .serialized)
struct RecapPassTests {
  /// Session memory on, ~/work/example-repo allowlisted, one ended session holding a compaction summary.
  @BotActor
  static func world(_ configure: (inout Config) -> Void) throws -> (w: KnowledgeFixture.World, projects: String) {
    let w = try KnowledgeFixture.World(nowMs: RT0) { cfg in
      cfg.sessionMemory.enabled = true
      cfg.knowledge.chatDecisions = .init(projects: ["~/work/example-repo"], intervalMin: 30, model: "sonnet")
      configure(&cfg)
    }
    let cwd = JSPath.join(w.home, "work", "example-repo")
    try FS.mkdirp(cwd)
    let projects = JSPath.join(w.home, ".claude", "projects")
    let transcript = JSPath.join(projects, HubFiles.encode(cwd), "\(RSID).jsonl")
    try KnowledgeFixture.writeJSONL(
      transcript,
      [
        RecapTx.summary(.string("\(standardOpening)\nSummary: 캐시는 B안으로 정함, 테스트 남음"), at: "2026-01-15T01:00:00Z", cwd: cwd),
        RecapTx.owner("이어서 테스트 추가하자", at: "2026-01-15T01:05:00Z", cwd: cwd),
      ])
    let p = SessionPointer(sessionId: RSID, transcriptPath: transcript, cwd: cwd, hookEventName: "SessionEnd", reason: "exit", at: 1_768_446_000)
    try FS.appendFile(w.paths.claudeSessionsQueue, p.queueLine + "\n", mode: 0o600)
    w.llm.onText { _ in ModelOutput(text: "", structured: SessionRecord(title: "캐시 작업").json) }
    return (w, projects)
  }

  @Test("hub off → no RECAP sent; hub on with recaps → RECAP sent; hub on without recaps → none") @BotActor
  func passes() async throws {
    for (enabled, recaps, expectRecap) in [(false, true, false), (true, true, true), (true, false, false)] {
      let (w, projects) = try Self.world { cfg in
        cfg.hub.enabled = enabled
        cfg.hub.collect.recaps = recaps
      }
      defer { w.remove() }
      let r = await SessionMemory(ctx: w.ctx, text: w.llm, projectsDir: projects, log: { _ in }).run(secrets: [], force: true)
      #expect(r.outcome == .ran && r.chunks == 1, "\(r)")
      let prompt = w.textRequests.map(\.prompt).joined(separator: "\n")
      #expect(prompt.contains("RECAP: ") == expectRecap, "hub=\(enabled) recaps=\(recaps)")
      #expect(prompt.contains("[2026-01-15 01:05] OWNER: 이어서 테스트 추가하자"))
      #expect(!prompt.contains("OWNER: This session is being continued"))
      if expectRecap { #expect(prompt.contains("[2026-01-15 01:00] RECAP: \(standardOpening) Summary: 캐시는 B안으로 정함, 테스트 남음")) }
    }
  }
}
