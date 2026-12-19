// Ported TS tests (agent D, 9): test/core.test.ts owner memory + knowledge (2), test/style.test.ts voice samples (2),
// test/chat-decisions.test.ts (5). Each keeps its TS name.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let OWNER = KnowledgeFixture.owner

@Suite("core (knowledge)")
struct CoreKnowledgeTests {
  // TS: core.test.ts "owner memory learns only from the owner's own channel messages"
  @Test("owner memory learns only from the owner's own channel messages")
  func ownerMemoryEligible() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let posted = PostedLog(stateDir: root.paths.stateDir, clock: FakeClock(1_768_446_245_678))
    func m(_ user: String, _ channel: String, _ text: String) -> SlackMessage { SlackMessage(channel: channel, ts: "", user: user, text: text) }
    #expect(OwnerMemoryText.voiceEligible(m(OWNER, "C0FAKECHAN1", "회의는 목요일 오후가 좋을 것 같아요"), owner: OWNER, posted: posted))
    #expect(!OwnerMemoryText.voiceEligible(m(OWNER, "D0FAKEDM001", "DM 내용"), owner: OWNER, posted: posted), "DM")
    #expect(!OwnerMemoryText.voiceEligible(m(OWNER, "C0FAKECHAN1", ":robot_face: **결론**"), owner: OWNER, posted: posted), "bot reply")
    #expect(!OwnerMemoryText.voiceEligible(m(OWNER, "C0FAKECHAN1", "<@\(OWNER)|Alex> 이거 해줘"), owner: OWNER, posted: posted), "command to the bot")
    #expect(!OwnerMemoryText.voiceEligible(m("U0FAKECOLL2", "C0FAKECHAN1", "x"), owner: OWNER, posted: posted), "someone else")
  }

  // TS: core.test.ts "knowledge: parse, dedupe by link, compaction to archive"
  @Test("knowledge: parse, dedupe by link, compaction to archive")
  func knowledgeParseDedupeCompact() {
    let e = DecisionLogText.parseEntries(#"blah [{"kind":"결정","summary":"주간 회의는 목요일","ts":"1.2"},{"kind":"잡담","summary":"x","ts":"1.3"}]"#)
    #expect(e.count == 1)
    var doc = "# H\n"
    doc = DecisionLogText.appendEntries(doc, day: "2026-01-01", lines: ["- [결정] a — u · #c · https://x/p1"])
    doc = DecisionLogText.appendEntries(doc, day: "2026-01-01", lines: ["- [결정] a again — u · #c · https://x/p1", "- [사실] b — u · #c · https://x/p2"])
    #expect(jsSplit(doc, "https://x/p1").count - 1 == 1)
    #expect(jsSplit(doc, "## 2026-01-01").count - 1 == 1)
    doc = DecisionLogText.appendEntries(doc, day: "2026-01-02", lines: ["- [할일] c — u · #c · https://x/p3"])
    var archived: [String] = []
    let small = DecisionLogText.compact(doc, maxBytes: 60) { m, t in archived.append("\(m):\(t)") }
    #expect(!small.contains("## 2026-01-01"))
    #expect(small.contains("## 2026-01-02"))
    #expect(jsStartsWith(archived[0], "2026-01:## 2026-01-01"))
  }
}

private func msg(_ text: String, _ channel: String = "C0FAKECHAN1", _ ts: String = "1700000000.000100") -> OwnerMessage {
  OwnerMessage(ts: ts, channel: channel, text: text, link: "")
}

@Suite("style (voice samples)")
struct VoiceSampleTests {
  // TS: style.test.ts "voice samples: tone only — links, mentions, code, hex and numbers stripped; DMs, private terms, long lines dropped"
  @Test("voice samples: tone only — links, mentions, code, hex and numbers stripped; DMs, private terms, long lines dropped")
  func toneOnly() throws {
    let voice = [
      msg("넵 회의록은 <https://example.com/notes/7|여기> 보시면 될 것 같아요 <@U0FAKEUSER1>"),
      msg("일단 `service.ts` 0x0000000000000000000000000000000000000001 1.2.3 버전으로 올렸어요"),
      msg("DM 내용은 절대 안 됨", "D0FAKEDM001"),
      msg("zzplaceholderzz 얘기는 여기서"),
      msg(String(repeating: "a", count: 200)),
      msg("ok"),
      msg("네네"),
    ]
    let out = OwnerMemoryText.voiceSamples(voice, n: 10, seed: 42, terms: ["zzplaceholderzz"])
    #expect(out.contains("넵 회의록은 보시면 될 것 같아요"), "\(out)")
    #expect(out.contains("일단 버전으로 올렸어요"), "\(out)")
    #expect(out.contains("네네"))
    let banned = JSRegex(#"https?:|<@|`|0x|\d"#)
    for s in out {
      #expect(!banned.test(s), "\(s)")
      #expect(jsLength(s) >= 2 && jsLength(s) <= 120, "\(s)")
    }
    #expect(!out.contains { $0.contains("DM 내용") }, "never DM text")
    #expect(!out.contains { jsToLowerCase($0).contains("zzplaceholderzz") }, "private terms dropped")
    #expect(!out.contains { jsLength($0) > 120 }, "long lines dropped")
  }

  // TS: style.test.ts "voice samples: rotate with the seed, stable for one seed, capped at n"
  @Test("voice samples: rotate with the seed, stable for one seed, capped at n")
  func rotateWithSeed() {
    let a = Array("가나다라마바사").map(String.init)
    let b = Array("아자차카타파하").map(String.init)
    let voice = (0..<40).map { i in msg("샘플 문장 \(a[i % 7])\(b[(i / 7) % 7]) 입니다", "C0FAKECHAN1", "\(1_700_000_000 + i).000100") }
    #expect(OwnerMemoryText.voiceSamples(voice, n: 10, seed: 7, terms: []) == OwnerMemoryText.voiceSamples(voice, n: 10, seed: 7, terms: []))
    #expect(OwnerMemoryText.voiceSamples(voice, n: 10, seed: 7, terms: []) != OwnerMemoryText.voiceSamples(voice, n: 10, seed: 8, terms: []))
    #expect(OwnerMemoryText.voiceSamples(voice, n: 10, seed: 7, terms: []).count == 10)
  }
}

private func L(_ o: JSONValue, _ end: Int = 0) -> Knowledge.Line { Knowledge.Line(text: JSONWriter.stringify(o), end: end) }

@Suite("chat-decisions")
struct ChatDecisionsPortedTests {
  static let roots = ["~/work/example-repo", "~/work/example-app", "~/tmp/example-scratch"]
  static let H = "/Users/x"

  // TS: chat-decisions.test.ts "work projects only, labelled like the existing entries"
  @Test("work projects only, labelled like the existing entries")
  func workProjects() {
    let roots = Self.roots.map { jsReplaceFirst($0, "~", Self.H) }
    func wp(_ cwd: String) -> String? { SessionProjects.workProject(cwd: cwd, roots: roots, home: Self.H) }
    #expect(wp("/Users/x/work/example-repo") == "work-example-repo")
    #expect(wp("/Users/x/work/example-repo/.claude/worktrees/abc") == "work-example-repo")
    #expect(wp("/Users/x/tmp/example-scratch/src") == "tmp-example-scratch")
    #expect(wp("/Users/x/work/example-repo-side") == nil)
    #expect(wp("/Users/x/zzfakeside-rn") == nil)
    #expect(wp("/Users/x") == nil)
  }

  // TS: chat-decisions.test.ts "owner turns: typed text only, with the assistant's preceding text as context"
  @Test("owner turns: typed text only, with the assistant's preceding text as context")
  func ownerTurns() throws {
    let lines: [Knowledge.Line] = [
      L(["type": "assistant", "message": ["content": [["type": "text", "text": "옵션 A: 캐시 유지 / 옵션 B: 매번 조회"]]]], 10),
      L(["type": "user", "origin": ["kind": "human"], "timestamp": "2026-01-02T03:04:05Z", "message": ["content": "B로 가자. 대신 통합 테스트 추가"]], 20),
      L(["type": "user", "origin": ["kind": "task-notification"], "message": ["content": "<task-notification>x</task-notification>"]], 30),
      L(["type": "user", "isMeta": true, "message": ["content": "<command-name>/clear</command-name>"]], 40),
      L(["type": "user", "message": ["content": [["type": "tool_result", "content": "secret file"]]]], 50),
      L(["type": "user", "isSidechain": true, "origin": ["kind": "human"], "message": ["content": "subagent prompt"]], 60),
      L(["type": "user", "origin": ["kind": "human"], "message": ["content": #"<pasted_content id="a">long log</pasted_content>"#]], 70),
      L(["type": "user", "message": ["content": "legacy typed (no origin field)"]], 80),
      Knowledge.Line(text: "{not json", end: 90),
    ]
    let turns = try ChatDecisionText.ownerTurns(lines).turns
    #expect(turns.map(\.text) == ["B로 가자. 대신 통합 테스트 추가", "legacy typed (no origin field)"])
    #expect(turns[0].context.contains("옵션 B: 매번 조회"))
    #expect(turns[0].end == 20)
    #expect(ChatDecisionText.cleanOwnerText(#"봐줘 <pasted_content id="1">x</pasted_content>"#) == "봐줘 [붙여넣은 내용]")
    #expect(ChatDecisionText.cleanOwnerText("<system-reminder>r</system-reminder>") == "")
  }

  // TS: chat-decisions.test.ts "readNewLines: only complete lines, offsets, restart on truncation"
  @Test("readNewLines: only complete lines, offsets, restart on truncation")
  func readNewLines() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-chat-")
    defer { FS.rm(dir, recursive: true) }
    let f = JSPath.join(dir, "t.jsonl")
    try FS.writeFile(f, #"{"a":1}"# + "\n" + #"{"b":2}"# + "\n" + #"{"c":"#)
    let r1 = try Knowledge.readNewLines(f, offset: 0)
    #expect(r1.lines.map(\.text) == [#"{"a":1}"#, #"{"b":2}"#])
    #expect(r1.end == 16)
    try FS.appendFile(f, "3}\n")
    let r2 = try Knowledge.readNewLines(f, offset: r1.end)
    #expect(r2.lines.map(\.text) == [#"{"c":3}"#])
    #expect(try Knowledge.readNewLines(f, offset: 10_000).lines.count == 3)  // offset beyond size → file was replaced
  }

  // TS: chat-decisions.test.ts "acceptLines: format, no duplicates, no private terms or secrets"
  @Test("acceptLines: format, no duplicates, no private terms or secrets")
  func acceptLines() {
    let existing = "- (2026-01-01 · work-example-repo) 기존 → 유지\n"
    let key = ["sk", "ant"].joined(separator: "-") + "-FAKEabcdefghijklmnopqrst"
    let raw = [
      "Here are the decisions:",
      "- (2026-01-02 · work-example-repo) 캐시 → 매번 조회로 대체 — 통합 테스트 추가 조건",
      "- (2026-01-01 · work-example-repo) 기존 → 유지",
      "- (2026-01-02 · work-example-repo) zzfakeside 앱 → 출시",
      "- (2026-01-02 · work-example-repo) 키 → \(key) 사용",
      "- 형식 안 맞음 → x",
      "NONE",
    ].joined(separator: "\n")
    #expect(
      ChatDecisionText.acceptLines(raw, existing: existing, secrets: [], terms: ["zzfakeside"]) == [
        "- (2026-01-02 · work-example-repo) 캐시 → 매번 조회로 대체 — 통합 테스트 추가 조건"
      ])
  }

  // TS: chat-decisions.test.ts "seedQueue: queues only allowlisted sessions written since the cutoff"
  @Test("seedQueue: queues only allowlisted sessions written since the cutoff") @BotActor
  func seedQueue() throws {
    let now = Double(jsDateNow())
    let w = try KnowledgeFixture.World(nowMs: Int(now)) { cfg in
      cfg.knowledge.chatDecisions = .init(projects: ["/w/example-repo"], intervalMin: 30, model: "sonnet")
    }
    defer { w.remove() }
    let root = try TempDataRoot.makeTempDir("slackme-proj-")
    defer { FS.rm(root, recursive: true) }
    func mk(_ dir: String, _ name: String, _ cwd: String, _ ageMs: Double) throws -> String {
      let f = JSPath.join(root, dir, name)
      try KnowledgeFixture.writeJSONL(
        f, [KnowledgeFixture.line(["type": "mode"]), KnowledgeFixture.line(["type": "user", "cwd": .string(cwd), "message": ["content": "hi"]])])
      KnowledgeFixture.setMtime(f, now - ageMs)
      return f
    }
    // The cutoff is the bulk extraction: the decisions file's last write (here 5 days ago).
    let decisions = JSPath.join(w.knowledge, "owner-chat-decisions.md")
    try FS.mkdirp(w.knowledge)
    try FS.writeFile(decisions, "- (2026-01-01 · work-example-repo) 기존 → 유지\n")
    KnowledgeFixture.setMtime(decisions, now - 5 * 86_400_000)
    let work = try mk("-w-example-repo", "a.jsonl", "/w/example-repo", 1000)
    _ = try mk("-w-zzfakeside", "b.jsonl", "/w/zzfakeside-rn", 1000)
    _ = try mk("-w-example-repo", "old.jsonl", "/w/example-repo", 10 * 86_400_000)
    let n = try w.service().chat.seedQueue(projectsDir: root)
    #expect(n == 1)
    let q = try FS.readText(w.paths.claudeSessionsQueue)
    #expect(q.contains(work) && !q.contains("zzfakeside") && !q.contains("old.jsonl"))
  }
}
