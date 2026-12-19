// Wave-2 security fixes for session memory (REVIEW-W2 M9, M10, L4, L5, L6): synthetic transcripts in a fixture HOME
// under a temp dir (never ~/.claude), a fake text engine, a fake clock. Invented data only.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let T0 = 1_768_446_245_678  // 2026-01-15T03:04:05.678Z

private let RECORD = SessionRecord(
  title: "캐시 전략을 매번 조회로 변경", decisions: [.init(topic: "캐시", decision: "매번 조회", why: "정합성")], results: [], process: [], open: [])

/// One owner line of a Claude Code transcript (the fields TranscriptReader reads).
private func ownerLine(_ text: String, cwd: String, at: String = "2026-01-15T01:00:00Z") -> String {
  KnowledgeFixture.line([
    "type": "user", "sessionId": "0f1e2d3c-FAKE-4aaa-8bbb-000000000009", "cwd": .string(cwd), "timestamp": .string(at),
    "message": ["role": "user", "content": .string(text)],
  ])
}

@BotActor
private struct SecWorld {
  var w: KnowledgeFixture.World
  var cwd: String { JSPath.join(w.home, "work", "example-repo") }
  var projects: String { JSPath.join(w.home, ".claude", "projects") }

  init(roots: [String] = ["~/work/example-repo"]) throws {
    w = try KnowledgeFixture.World(nowMs: T0) { cfg in
      cfg.sessionMemory.enabled = true
      cfg.knowledge.chatDecisions = .init(projects: roots, intervalMin: 30, model: "sonnet")
    }
    try FS.mkdirp(cwd)
  }

  /// Claude Code's folder for a cwd.
  func folder(_ cwd: String) -> String { JSPath.join(projects, JSRegex("[^A-Za-z0-9]", "g").replace(cwd, with: "-")) }

  func memory() -> SessionMemory { SessionMemory(ctx: w.ctx, text: w.llm, projectsDir: projects, log: { _ in }) }

  @discardableResult
  func transcript(_ name: String, cwd: String, _ texts: [String], folder: String? = nil, mtime: Double? = nil) throws -> String {
    let file = JSPath.join(folder ?? self.folder(cwd), name)
    try KnowledgeFixture.writeJSONL(file, texts.map { ownerLine($0, cwd: cwd) })
    if let mtime { KnowledgeFixture.setMtime(file, mtime) }
    return file
  }

  func queue(_ transcript: String, cwd: String, at: Int = 1_768_446_000) throws {
    let p = SessionPointer(sessionId: "x", transcriptPath: transcript, cwd: cwd, hookEventName: "SessionEnd", reason: "exit", at: at)
    try FS.appendFile(w.paths.claudeSessionsQueue, p.queueLine + "\n", mode: 0o600)
  }

  func reply() { w.llm.onText { _ in ModelOutput(text: "", structured: RECORD.json) } }

  var prompts: [String] { w.textRequests.map(\.prompt) }
  var stateFile: String { JSPath.join(w.state, "session-memory.json") }
  var stateJSON: JSONValue { (try? JSONParser.parse(try FS.readText(stateFile))) ?? .null }
  func session(_ key: String) -> JSONValue? { stateJSON["sessions"]?[key] }
  func remove() { w.remove() }
}

@Suite("session memory: wave-2 security", .serialized)
struct SecSessionMemoryTests {
  // M9
  @Test("a chunk the model keeps failing on is given up after 3 tries once distils elsewhere work; the other sessions are never held up") @BotActor
  func badChunkSkipped() async throws {
    let s = try SecWorld()
    defer { s.remove() }
    let bad = try s.transcript("a-FAKE.jsonl", cwd: s.cwd, ["POISON-FAKE 이 줄에서 모델이 매번 실패"])
    let good = try s.transcript("b-FAKE.jsonl", cwd: s.cwd, ["캐시 바꾸자"])
    try s.queue(bad, cwd: s.cwd)
    try s.queue(good, cwd: s.cwd)
    s.w.llm.onText { r in
      if r.prompt.contains("POISON-FAKE") { throw BotError("claude error: FAKE refusal") }
      return ModelOutput(text: "", structured: RECORD.json)
    }
    let r1 = await s.memory().run(secrets: [], force: true)
    #expect(r1.problems == ["distill-failed"] && r1.written.count == 1, "the failing session did not stop the next one")
    #expect(s.session("a-FAKE")?["failures"] == 1 && s.session("a-FAKE")?["offset"] == 0 && s.session("b-FAKE")?["file"] != nil)
    #expect(await s.memory().run(secrets: [], force: true).problems == ["distill-failed"])
    #expect(s.session("a-FAKE")?["failures"] == 2)
    let r3 = await s.memory().run(secrets: [], force: true)
    #expect(r3.problems == ["distill-failed", "chunk-skipped"])
    let size = Double(try FS.stat(bad).size)
    #expect(s.session("a-FAKE")?["offset"] == .number(size) && s.session("a-FAKE")?["failures"] == nil, "given up: the cursor moved past it")
    #expect(s.stateJSON["skipped"] == 1 && s.stateJSON["warning"]?["kind"] == "distill-failed")
    #expect(s.prompts.filter { $0.contains("POISON-FAKE") }.count == 3, "three tries, no more")
    // The session goes on from there.
    try FS.appendFile(bad, ownerLine("TTL 버리자", cwd: s.cwd) + "\n")
    try s.queue(bad, cwd: s.cwd, at: 1_768_447_000)
    let r4 = await s.memory().run(secrets: [], force: true)
    #expect(r4.problems.isEmpty && r4.written.count == 1 && s.session("a-FAKE")?["file"] != nil)
    #expect(!s.prompts.last!.contains("POISON-FAKE"))
  }

  // M9
  @Test("chunks the model answers without a record are given up at the third try, never stop the pass, never hold up a good session") @BotActor
  func noRecordRepliesSkipped() async throws {
    let s = try SecWorld()
    defer { s.remove() }
    let bad1 = try s.transcript("a-FAKE.jsonl", cwd: s.cwd, ["NORECORD-FAKE 하나"])
    let bad2 = try s.transcript("b-FAKE.jsonl", cwd: s.cwd, ["NORECORD-FAKE 둘"])
    for t in [bad1, bad2, try s.transcript("c-FAKE.jsonl", cwd: s.cwd, ["캐시 바꾸자"])] { try s.queue(t, cwd: s.cwd) }
    s.w.llm.onText { r in
      if r.prompt.contains("NORECORD-FAKE") { throw BotError("claude: no structured_output for --json-schema") }
      return ModelOutput(text: "", structured: RECORD.json)
    }
    let r1 = await s.memory().run(secrets: [], force: true)
    #expect(r1.chunks == 3 && r1.written.count == 1 && s.session("c-FAKE")?["file"] != nil, "two bad chunks first, the good one still ran")
    _ = await s.memory().run(secrets: [], force: true)
    let r3 = await s.memory().run(secrets: [], force: true)
    #expect(r3.problems == ["distill-failed", "chunk-skipped", "distill-failed", "chunk-skipped"])
    #expect(s.stateJSON["skipped"] == 2 && s.session("a-FAKE")?["failures"] == nil && s.session("b-FAKE")?["failures"] == nil)
    #expect(s.prompts.filter { $0.contains("NORECORD-FAKE") }.count == 6)

    // One session alone, its chunk answered with something that is no record: given up all the same.
    let t = try SecWorld()
    defer { t.remove() }
    let only = try t.transcript("a-FAKE.jsonl", cwd: t.cwd, ["캐시"])
    try t.queue(only, cwd: t.cwd)
    t.w.llm.onText { _ in ModelOutput(text: "not a record") }
    for _ in 1...3 { _ = await t.memory().run(secrets: [], force: true) }
    let size = Double(try FS.stat(only).size)
    #expect(t.stateJSON["skipped"] == 1 && t.session("a-FAKE")?["offset"] == .number(size))
    #expect(await t.memory().run(secrets: [], force: true).chunks == 0, "nothing left to retry")
  }

  // M9
  @Test("unexplained failures ahead of a good session: it runs first on the next pass, and once it worked the failing chunks are given up") @BotActor
  func failingSessionsGoLast() async throws {
    let s = try SecWorld()
    defer { s.remove() }
    let bad1 = try s.transcript("a-FAKE.jsonl", cwd: s.cwd, ["CRASH-FAKE 하나"])
    let bad2 = try s.transcript("b-FAKE.jsonl", cwd: s.cwd, ["CRASH-FAKE 둘"])
    for t in [bad1, bad2, try s.transcript("c-FAKE.jsonl", cwd: s.cwd, ["캐시 바꾸자"])] { try s.queue(t, cwd: s.cwd) }
    s.w.llm.onText { r in
      if r.prompt.contains("CRASH-FAKE") { throw BotError("claude exited 1: FAKE crash") }
      return ModelOutput(text: "", structured: RECORD.json)
    }
    let r1 = await s.memory().run(secrets: [], force: true)
    #expect(r1.chunks == 2 && r1.written.isEmpty, "two unexplained failures in a row: the pass stops")
    let r2 = await s.memory().run(secrets: [], force: true)
    #expect(r2.written.count == 1 && s.session("c-FAKE")?["file"] != nil, "fresh work first")
    let r3 = await s.memory().run(secrets: [], force: true)
    #expect(r3.problems == ["distill-failed", "chunk-skipped", "distill-failed", "chunk-skipped"])
    #expect(s.stateJSON["skipped"] == 2)
  }

  // M9
  @Test("a model that fails for everyone never costs a chunk: two failures in a row stop the pass, nothing is skipped, recovery distils it all") @BotActor
  func outageCostsNothing() async throws {
    let s = try SecWorld()
    defer { s.remove() }
    for name in ["a-FAKE.jsonl", "b-FAKE.jsonl"] {
      try s.queue(try s.transcript(name, cwd: s.cwd, ["캐시 바꾸자 \(name)"]), cwd: s.cwd)
    }
    s.w.llm.onText { _ in throw BotError("claude exited 1: FAKE down") }
    for pass in 1...4 {
      let r = await s.memory().run(secrets: [], force: true)
      #expect(r.chunks == 2 && r.problems == ["distill-failed", "distill-failed"], "pass \(pass): stopped after two failures in a row")
    }
    #expect(s.prompts.count == 8)
    #expect(s.session("a-FAKE")?["failures"] == 4 && s.session("b-FAKE")?["failures"] == 4)
    #expect(s.session("a-FAKE")?["offset"] == 0 && s.stateJSON["skipped"] == nil, "no success anywhere: nothing given up")
    s.reply()
    let back = await s.memory().run(secrets: [], force: true)
    #expect(back.problems.isEmpty && back.written.count == 2)
    #expect(s.session("a-FAKE")?["failures"] == nil && s.session("a-FAKE")?["failMark"] == nil)
    // No claude at all (spawn ENOENT): the pass stops at once and counts nothing.
    let t = try SecWorld()
    defer { t.remove() }
    try t.queue(try t.transcript("a-FAKE.jsonl", cwd: t.cwd, ["캐시"]), cwd: t.cwd)
    try t.queue(try t.transcript("b-FAKE.jsonl", cwd: t.cwd, ["캐시"]), cwd: t.cwd)
    t.w.llm.onText { _ in throw ProcessError(code: "ENOENT", message: "spawn claude ENOENT") }
    let r = await t.memory().run(secrets: [], force: true)
    #expect(r.problems == ["distill-failed"] && t.prompts.count == 1)
    #expect(t.session("a-FAKE")?["failures"] == nil)
  }

  // M10
  @Test("a project taken off the allowlist: its files leave knowledge/ for the owner-only archive at the next pass, records dropped; old archives under knowledge/ move too") @BotActor
  func deallowlistedLeaveKnowledge() async throws {
    var s = try SecWorld()
    defer { s.remove() }
    try s.queue(try s.transcript("a-FAKE.jsonl", cwd: s.cwd, ["캐시 바꾸자"]), cwd: s.cwd)
    s.reply()
    let r1 = await s.memory().run(secrets: [], force: true)
    let file = try #require(r1.written.first)
    #expect(FS.exists(JSPath.join(s.w.knowledge, file)))
    // An archive an earlier version left under knowledge/ (answer material), with its session.
    let oldRel = "owner-sessions/archive/2025-12/2025-12-01-work-example-repo-oldFAKE0.md"
    try FS.mkdirp(JSPath.dirname(JSPath.join(s.w.knowledge, oldRel)))
    try FS.writeFile(JSPath.join(s.w.knowledge, oldRel), "# 예전 기록\n")
    let oldTranscript = try s.transcript("old-FAKE.jsonl", cwd: s.cwd, [])
    var st = s.stateJSON.objectValue!
    var sessions = st["sessions"]!.objectValue!
    sessions["old-FAKE"] = [
      "transcript": .string(oldTranscript), "project": "work-example-repo", "offset": 0, "file": .string(oldRel), "cwd": .string(s.cwd), "archived": true,
    ]
    st["sessions"] = .object(sessions)
    try FS.writeFile(s.stateFile, JSONWriter.stringify(.object(st), indent: 2))

    s.w.ctx.cfg.knowledge.chatDecisions = .init(projects: ["~/work/other"], intervalMin: 30, model: "sonnet")
    _ = await s.memory().run(secrets: [], force: true)
    let left = KnowledgeFixture.tree(s.w.knowledge).filter { jsIncludes($0.path, "/owner-sessions/") }
    #expect(left.isEmpty, "nothing of the records is answer material any more: \(left.map(\.path))")
    let a = try #require(s.session("a-FAKE"))
    #expect(a["archived"] == true && a["record"] == nil)
    let archivedRel = try #require(a["file"]?.stringValue)
    #expect(jsStartsWith(archivedRel, "archive/2026-01/") && FS.exists(JSPath.join(s.w.state, "session-memory", archivedRel)))
    #expect(s.session("old-FAKE")?["file"] == "archive/2025-12/2025-12-01-work-example-repo-oldFAKE0.md")
    #expect(try FS.readText(JSPath.join(s.w.state, "session-memory", "archive", "2025-12", "2025-12-01-work-example-repo-oldFAKE0.md")) == "# 예전 기록\n")
    #expect(!(try FS.readText(JSPath.join(s.w.knowledge, "owner-sessions.md"))).contains("- ("))
  }

  // M10
  @Test("every project taken off the allowlist: no pass runs, yet the records leave knowledge/ for the owner-only archive") @BotActor
  func allProjectsRemoved() async throws {
    var s = try SecWorld()
    defer { s.remove() }
    try s.queue(try s.transcript("a-FAKE.jsonl", cwd: s.cwd, ["캐시 바꾸자"]), cwd: s.cwd)
    s.reply()
    let file = try #require(await s.memory().run(secrets: [], force: true).written.first)
    s.w.ctx.cfg.knowledge.chatDecisions = nil
    #expect(await s.memory().run(secrets: [], force: false).outcome == .noProjects)
    #expect(!FS.exists(JSPath.join(s.w.knowledge, file)))
    #expect(KnowledgeFixture.tree(s.w.knowledge).filter { jsIncludes($0.path, "/owner-sessions/") }.isEmpty)
    #expect(s.session("a-FAKE")?["archived"] == true && s.session("a-FAKE")?["record"] == nil)
    #expect(s.prompts.count == 1, "no model run for it")
  }

  // L4
  @Test("the idle scan opens only folders named exactly after an allowlisted root (non-ASCII roots too): another project's folder is never read") @BotActor
  func exactFolderOnly() async throws {
    let s = try SecWorld()
    defer { s.remove() }
    s.reply()
    _ = await s.memory().run(secrets: [], force: true)  // `since` = now
    s.w.clock.set(T0 + 45 * 60_000)
    let idle = Double(T0 + 10 * 60_000)
    // Another project whose folder name starts with the root's; its transcript claims the allowlisted cwd.
    try s.transcript("sib-FAKE.jsonl", cwd: s.cwd, ["SIBLING-FAKE 다른 프로젝트"], folder: s.folder(s.cwd + "-private"), mtime: idle)
    try s.transcript("ok-FAKE.jsonl", cwd: s.cwd, ["캐시 바꾸자"], mtime: idle)
    let r = await s.memory().run(secrets: [], force: true)
    #expect(r.chunks == 1 && s.session("ok-FAKE") != nil)
    #expect(s.session("sib-FAKE") == nil && !s.prompts.contains { $0.contains("SIBLING-FAKE") })

    // A non-ASCII root no longer opens every folder.
    let u = try SecWorld(roots: ["~/work/예제-repo"])
    defer { u.remove() }
    let root = JSPath.join(u.w.home, "work", "예제-repo")
    try FS.mkdirp(root)
    u.reply()
    _ = await u.memory().run(secrets: [], force: true)
    u.w.clock.set(T0 + 45 * 60_000)
    try u.transcript("other-FAKE.jsonl", cwd: root, ["OTHER-FAKE 다른 폴더"], folder: JSPath.join(u.projects, "-Users-someone-zzside"), mtime: idle)
    try u.transcript("mine-FAKE.jsonl", cwd: root, ["캐시 바꾸자"], mtime: idle)
    let r2 = await u.memory().run(secrets: [], force: true)
    #expect(r2.chunks == 1 && u.session("mine-FAKE") != nil)
    #expect(u.session("other-FAKE") == nil && !u.prompts.contains { $0.contains("OTHER-FAKE") })
  }

  // L5
  @Test("only .jsonl files under the transcripts root are read: a queue line naming another file, a symlink out of the root or a .txt is refused") @BotActor
  func transcriptsRootOnly() async throws {
    let s = try SecWorld()
    defer { s.remove() }
    let outside = JSPath.join(s.cwd, "notes-FAKE.jsonl")
    try KnowledgeFixture.writeJSONL(outside, [ownerLine("OUTSIDE-FAKE 비밀 메모", cwd: s.cwd)])
    try s.queue(outside, cwd: s.cwd)
    let link = JSPath.join(s.folder(s.cwd), "link-FAKE.jsonl")
    try FS.mkdirp(s.folder(s.cwd))
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: outside)
    try s.queue(link, cwd: s.cwd)
    try s.queue(try s.transcript("plain-FAKE.txt", cwd: s.cwd, ["TXT-FAKE 다른 파일"]), cwd: s.cwd)
    try s.queue(try s.transcript("ok-FAKE.jsonl", cwd: s.cwd, ["캐시 바꾸자"]), cwd: s.cwd)
    s.reply()
    let r = await s.memory().run(secrets: [], force: true)
    #expect(r.chunks == 1 && s.prompts.count == 1)
    #expect(!s.prompts[0].contains("OUTSIDE-FAKE") && !s.prompts[0].contains("TXT-FAKE"))
    let keys = (s.stateJSON["sessions"]?.objectValue ?? JSObject()).keys
    #expect(Array(keys) == ["ok-FAKE"])
  }

  // L6
  @Test("own runs: a cwd under the data root through a symlink, or in other letter case, is still the bot's own and never read") @BotActor
  func ownRunsResolved() async throws {
    var s = try SecWorld()
    defer { s.remove() }
    let workspace = JSPath.join(s.w.paths.dataRoot, "workspace")
    try FS.mkdirp(workspace)
    let link = JSPath.join(s.w.home, "data-link")
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: s.w.paths.dataRoot)
    let viaLink = JSPath.join(link, "workspace")
    let upper = s.w.paths.dataRoot.uppercased()
    let viaCase = JSPath.join(upper, "workspace")
    // Both spellings are allowlisted, so only the own-run check can keep them out.
    s.w.ctx.cfg.knowledge.chatDecisions = .init(projects: ["~/work/example-repo", link, upper], intervalMin: 30, model: "sonnet")
    try s.queue(try s.transcript("link-FAKE.jsonl", cwd: viaLink, ["LINK-FAKE 봇 실행"]), cwd: viaLink)
    try s.queue(try s.transcript("case-FAKE.jsonl", cwd: viaCase, ["CASE-FAKE 봇 실행"]), cwd: viaCase)
    try s.queue(try s.transcript("ok-FAKE.jsonl", cwd: s.cwd, ["캐시 바꾸자"]), cwd: s.cwd)
    s.reply()
    let r = await s.memory().run(secrets: [], force: true)
    #expect(r.chunks == 1 && s.prompts.count == 1 && s.prompts[0].contains("캐시 바꾸자"))
    #expect(s.session("link-FAKE") == nil && s.session("case-FAKE") == nil)
  }
}
