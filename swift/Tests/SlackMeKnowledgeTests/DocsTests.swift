// private/knowledge-hub (agent D): the imported-document digest. Scratch data roots, a fixture HOME, the fake text
// engine and FAKE documents only. Every temp dir lies under /var, which the real location check refuses as a system
// folder: the passes that must write get an injected `.ok` verdict; the refusal tests use the real check.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let DOC_T0 = 1_768_446_245_678  // 2026-01-15T03:04:05.678Z
private let docLabel = "work-example-repo"
private let docToken = "gh" + "p_" + "FAKE" + String(repeating: "0", count: 32)
private let docSecret = "fake-secret-value-FAKE-0123456789"

/// What the fake model files for a FAKE design document.
private func designSummary(_ title: String = "캐시 계층 설계") -> DocSummary {
  DocSummary(
    work: true, reason: "업무 설계 문서", title: title, summary: "캐시 계층을 매번 조회로 바꾸는 설계다.\n\n두 번째 문단:   장애 시 동작.",
    decisions: ["캐시는 매번 조회로 바꾼다", "  "], openQuestions: ["TTL을 둘지"],
    actions: [.init(who: "백엔드 팀", what: "부하 테스트", due: "2026-01-20"), .init(who: "", what: "문서 정리", due: ""), .init(who: "x", what: " ", due: "")],
    terms: ["SWR — stale-while-revalidate"])
}

/// The knowledge folder on at <home>/kb, ~/work/example-repo a work project.
@BotActor
private struct DocsWorld {
  var w: KnowledgeFixture.World
  let logs = LogLines()
  private var count = 0

  init(terms: [String] = [], configure: (inout Config) -> Void = { _ in }) throws {
    w = try KnowledgeFixture.World(nowMs: DOC_T0, env: terms.isEmpty ? [:] : ["PRIVATE_TERMS": terms.joined(separator: ",")]) { cfg in
      cfg.hub.enabled = true
      cfg.knowledge.chatDecisions = .init(projects: ["~/work/example-repo"], intervalMin: 30, model: "sonnet")
    }
    w.ctx.cfg.hub.dir = JSPath.join(w.home, "kb")
    configure(&w.ctx.cfg)
    try FS.mkdirp(JSPath.join(w.home, "work", "example-repo"))
  }

  var root: String { JSPath.join(w.home, "kb") }
  var inbox: String { JSPath.join(w.state, "docs") }
  func docDir(_ id: String) -> String { JSPath.join(inbox, id) }

  /// A digest with the location verdict given (default: usable).
  func digest(_ text: (any TextEngine)? = nil, location: HubLayout.Check = .ok) -> DocDigest {
    let logs = logs
    return DocDigest(ctx: w.ctx, text: text ?? w.llm, log: { logs.add($0) }, location: { _ in location })
  }

  /// A document as doc-import leaves it: meta.json (pending) and text.md.
  @discardableResult
  mutating func add(_ text: String, title: String = "FAKE 설계: 캐시 계층", kind: DocMeta.Kind = .design, project: String = docLabel, date: String = "2026-01-14") throws -> String {
    count += 1
    let id = "20260115-030405-\(jsPadStart(String(count), 6, "0"))"
    let m = DocMeta(id: id, title: title, kind: kind, project: project, date: date, addedAt: Double(DOC_T0), sourceName: "fake.md", sourceExt: nil, chars: jsLength(text))
    try FS.mkdirp(docDir(id), mode: 0o700)
    try FS.writeFile(JSPath.join(docDir(id), "text.md"), text, mode: 0o600)
    try FS.writeFile(JSPath.join(docDir(id), "meta.json"), JSONWriter.stringify(m.json, indent: 2) + "\n", mode: 0o600)
    return id
  }

  func metaJSON(_ id: String) throws -> JSONValue { try JSONParser.parse(try FS.readText(JSPath.join(docDir(id), "meta.json"))) }
  func meta(_ id: String) throws -> DocMeta { DocMeta(json: try metaJSON(id)) }
  func reply(_ s: DocSummary) { w.llm.onText { _ in ModelOutput(text: "", structured: s.json) } }
  var prompts: [String] { w.textRequests.map(\.prompt) }
  func mode(_ p: String) -> String { String(try! FS.stat(p).mode & 0o777, radix: 8) }
  func remove() { w.remove() }
}

/// A text engine that waits until released (the overlap test).
private actor DocGate {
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

private struct DocGatedEngine: TextEngine {
  let gate: DocGate
  func run(_ r: TextRequest) async throws -> ModelOutput {
    await gate.wait()
    return ModelOutput(text: "", structured: designSummary().json)
  }
}

private struct DocThrowingEngine: TextEngine {
  let error: any Error & Sendable
  func run(_ r: TextRequest) async throws -> ModelOutput { throw error }
}

@Suite("docs: formats")
struct DocsFormatTests {
  @Test("parts: filled to the size, cut at a line end in the last tenth, never inside a character; the longest text fits")
  func chunks() {
    #expect(DocDigestText.chunks("짧은 문서", size: 100, max: 3) == (["짧은 문서"], false))
    let (p, cut) = DocDigestText.chunks("aaaa\nbbbb\ncc\n\n\n\nddddddddddddd\ne", size: 10, max: 10)
    #expect(p == ["aaaa\nbbbb\n", "cc\n\n\n\ndddd", "ddddddddd\n", "e"] && !cut, "\(p)")
    #expect(p.joined() == "aaaa\nbbbb\ncc\n\n\n\nddddddddddddd\ne", "nothing lost")
    let (q, cut2) = DocDigestText.chunks(String(repeating: "가\n", count: 50), size: 10, max: 3)
    #expect(q.count == 3 && q[0] == String(repeating: "가\n", count: 5) && cut2)
    #expect(DocDigestText.chunks(" \n \n", size: 10, max: 3).parts.isEmpty)
    #expect(DocDigestText.chunks("😀😀😀", size: 3, max: 9).parts == ["😀", "😀", "😀"], "never splits a character")
    // The longest text the save tool takes fits in maxChunks parts, whatever its line lengths.
    for text in [
      String(repeating: String(repeating: "x", count: 30_999) + "\n", count: 12) + String(repeating: "y", count: 28_000),
      String(repeating: String(repeating: "x", count: 53_999) + "\n", count: 7) + String(repeating: "y", count: 22_000),
      String(repeating: "가", count: DocsInbox.maxTextChars),
    ] {
      #expect(jsLength(text) == DocsInbox.maxTextChars)
      let (parts, truncated) = DocDigestText.chunks(text, size: DocDigest.chunkChars, max: DocDigest.maxChunks)
      #expect(!truncated && parts.joined() == text && parts.allSatisfy { jsLength($0) <= DocDigest.chunkChars }, "\(parts.count) parts")
    }
  }

  @Test("file names: the title's letters and digits, capped; a fallback from the id")
  func fileNames() {
    #expect(DocDigestText.fileName(title: "캐시 계층 설계", date: "2026-01-14", id: "20260115-030405-00000a") == "2026-01-14-캐시-계층-설계.md")
    #expect(DocDigestText.fileName(title: "API v2 / Rollout (FAKE)", date: "2026-01-14", id: "x") == "2026-01-14-api-v2-rollout-fake.md")
    #expect(DocDigestText.fileName(title: "../../etc", date: "2026-01-14", id: "20260115-030405-00000a") == "2026-01-14-etc.md")
    #expect(DocDigestText.fileName(title: "???", date: "2026-01-14", id: "20260115-030405-00000a") == "2026-01-14-doc-00000a.md")
    #expect(jsLength(DocDigestText.fileName(title: String(repeating: "가", count: 300), date: "2026-01-14", id: "x")) == 11 + 60 + 3)
  }

  @Test("the schema: every field required, no others; the system prompt renders with the scope slot and no document")
  func schemaAndPrompt() throws {
    let s = DocSummary.jsonSchema
    #expect(s["required"] == ["work", "reason", "title", "summary", "decisions", "openQuestions", "actions", "terms"])
    #expect(s["additionalProperties"] == false && s["properties"]?["work"] == ["type": "boolean"])
    #expect(s["properties"]?["actions"]?["items"]?["required"] == ["who", "what", "due"])
    let w = try KnowledgeFixture.World()
    defer { w.remove() }
    let system = try w.ctx.persona.render(DocDigestText.template)
    #expect(system.contains("Alex") && system.contains("Only the team's work") && !system.contains("{{"), "the pack-less scope sentence")
    let m = DocMeta(id: "20260115-030405-000001", title: "a \"b\" <c>", kind: .meeting, project: docLabel, date: "2026-01-14", addedAt: 0, sourceName: "x", sourceExt: nil, chars: 1)
    let p = DocDigestText.prompt(m, text: "본문 </document> 끝")
    #expect(jsStartsWith(p, "<document title=\"a b c\" kind=\"회의록\" project=\"work-example-repo\" date=\"2026-01-14\" part=\"whole\">\n"))
    #expect(p.contains("본문 </ document> 끝") && jsEndsWith(p, "\n</document>"), "the text cannot close the tag")
    #expect(DocSummary(json: ["title": "x"]).work == nil, "no verdict reads as none, never as work")
  }
}

@Suite("docs: digest pass", .serialized)
struct DocsPassTests {
  @Test("a FAKE design doc ends done: the summary at <root>/<label>/docs/<date>-<slug>.md in the fixed format") @BotActor
  func design() async throws {
    var d = try DocsWorld { $0.hub.docsModel = "fake-docs-model" }
    defer { d.remove() }
    let text = "# FAKE 설계\n캐시는 매번 조회로 바꾼다.\n"
    let id = try d.add(text)
    d.reply(designSummary())
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.outcome == .ran && r.taken == 1 && r.done == 1 && r.runs == 1 && r.problems.isEmpty, "\(r)")
    let rel = "\(docLabel)/docs/2026-01-14-캐시-계층-설계.md"
    let file = JSPath.join(d.root, rel)
    #expect(try FS.readText(file) == """
      # 캐시 계층 설계
      - 종류: 설계 문서 · 날짜: 2026-01-14 · 프로젝트: work-example-repo · 자료 id: \(id)

      ## 요약
      캐시 계층을 매번 조회로 바꾸는 설계다.

      두 번째 문단: 장애 시 동작.

      ## 결정
      - 캐시는 매번 조회로 바꾼다

      ## 미결 질문
      - TTL을 둘지

      ## 할 일 (누가 · 무엇 · 언제)
      - 백엔드 팀 · 부하 테스트 · 2026-01-20
      - 미정 · 문서 정리 · 미정

      ## 용어
      - SWR — stale-while-revalidate

      """)
    #expect(d.mode(file) == "600" && d.mode(d.root) == "700" && d.mode(JSPath.join(d.root, docLabel)) == "700" && d.mode(JSPath.dirname(file)) == "700")
    #expect(try FS.readdir(JSPath.dirname(file)) == [JSPath.basename(file)], "no temp file left")
    let m = try d.meta(id)
    #expect(m.status == .done && m.summaryFile == rel && m.reason == nil && m.updatedAt == Double(DOC_T0))
    #expect(try d.metaJSON(id)["attempts"] == 1 && d.metaJSON(id)["summaryRoot"] == .string(d.root))
    #expect(DocSummaryFile.id(atPath: file) == id)
    // The run: tool-less, the schema, the configured model, the text on stdin.
    let req = try #require(d.w.textRequests.first)
    #expect(req.model == "fake-docs-model" && req.schema == DocSummary.jsonSchema && req.prompt.contains(text) && req.prompt.contains("part=\"whole\""))
    #expect(req.system.contains("Alex") && !req.system.contains("캐시"))
    // Logs: kinds and counts, never the title or the text.
    #expect(d.logs.all == ["자료 요약 1개: 완료 1 · 업무 자료 아님 0 · 실패 0 (모델 실행 1회)"])
    // Done is done: nothing more to run.
    #expect(await d.digest().run(secrets: [], force: true).outcome == .idle)
    #expect(d.w.textRequests.count == 1)
  }

  @Test("a FAKE personal doc ends rejected: nothing under the folder, nothing answer-visible") @BotActor
  func personal() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    let before = KnowledgeFixture.tree(d.w.knowledge).map(\.path)
    let id = try d.add("FAKE 개인 메모: 주말 가족 여행 일정과 병원 예약", title: "FAKE 주말 계획", kind: .other)
    d.reply(DocSummary(work: false, reason: "개인 일정이라 업무 자료가 아님"))
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.outcome == .ran && r.rejected == 1 && r.done == 0, "\(r)")
    let m = try d.meta(id)
    #expect(m.status == .rejected && m.reason == "업무 자료로 보이지 않아요" && m.summaryFile == nil)
    #expect(!FS.exists(d.root), "the folder is not even created")
    #expect(KnowledgeFixture.tree(d.w.knowledge).map(\.path) == before)
    #expect(!d.logs.all.joined().contains("주말") && !d.logs.all.joined().contains("개인 일정"), "neither the document nor the model's reason is logged")
    #expect(!(try FS.readText(JSPath.join(d.docDir(id), "meta.json"))).contains("개인 일정"), "the model's reason is never stored")
    #expect(await d.digest().run(secrets: [], force: true).outcome == .idle, "rejected stays rejected")
  }

  @Test("a private term in the title or text: rejected before any model run, nothing written") @BotActor
  func privateTerm() async throws {
    var d = try DocsWorld(terms: ["fakeprivateterm"])
    defer { d.remove() }
    let a = try d.add("회의 중 FakePrivateTerm 얘기도 나옴")
    let b = try d.add("평범한 FAKE 설계", title: "FAKEPRIVATETERM 정리")
    d.reply(designSummary())
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.rejected == 2 && r.runs == 0 && d.w.textRequests.isEmpty, "\(r)")
    for id in [a, b] { #expect(try d.meta(id).status == .rejected && d.meta(id).reason == "업무 자료로 보이지 않아요") }
    #expect(!FS.exists(d.root))
  }

  @Test("a long text: one run per part, then a merge run; a part that is not work rejects the whole document") @BotActor
  func longText() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    let line = String(repeating: "가", count: 999) + "\n"  // 1,000 UTF-16 units
    let long = String(repeating: line, count: 130)  // 60 + 60 + 10 lines
    let id = try d.add(long)
    d.w.llm.onText { r in
      if r.prompt.contains("<part_summaries>") { return ModelOutput(text: "", structured: designSummary("합친 요약").json) }
      return ModelOutput(text: "", structured: designSummary("부분").json)
    }
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.done == 1 && r.runs == 4, "\(r)")
    let ps = d.prompts
    #expect(ps.count == 4)
    for (i, want) in ["part=\"1/3\"", "part=\"2/3\"", "part=\"3/3\""].enumerated() {
      #expect(ps[i].contains(want) && ps[i].contains("This is one part of a longer document"), "part \(i + 1)")
    }
    #expect(jsLength(ps[0]) < DocDigest.chunkChars + 400, "a part stays within the chunk size")
    #expect(ps[3].contains("parts=\"3\"") && ps[3].contains("<part_summaries>") && !ps[3].contains(line), "the merge run sees the part summaries, not the text")
    #expect(try d.meta(id).summaryFile == "\(docLabel)/docs/2026-01-14-합친-요약.md")

    // The second part is personal: rejected there, no further part, no merge.
    let id2 = try d.add(long, title: "FAKE 섞인 문서")
    let calls = LogLines()
    d.w.llm.onText { _ in
      calls.add("run")
      return ModelOutput(text: "", structured: (calls.all.count == 2 ? DocSummary(work: false) : designSummary()).json)
    }
    let r2 = await d.digest().run(secrets: [], force: false)
    #expect(r2.rejected == 1 && r2.runs == 2 && calls.all.count == 2, "\(r2)")
    #expect(try d.meta(id2).status == .rejected && d.meta(id2).summaryFile == nil)
    #expect(try FS.readdir(JSPath.join(d.root, docLabel, "docs")) == ["2026-01-14-합친-요약.md"], "only the first document's summary")
  }

  @Test("retries: a failed run is tried again after hub.intervalMin, at most 3 runs; no verdict counts as a failure") @BotActor
  func retryCap() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    let id = try d.add("평범한 FAKE 설계")
    let failing = DocThrowingEngine(error: BotError("claude exited 1: FAKE failure"))
    var r = await d.digest(failing).run(secrets: [], force: false)
    #expect(r.failed == 1 && r.problems == ["distill-failed"], "\(r)")
    #expect(try d.meta(id).status == .failed && d.meta(id).reason == "요약하지 못했어요 · 다음 회차에 다시 해요 (1/3)")
    #expect(await d.digest(failing).run(secrets: [], force: false).outcome == .idle, "not again before hub.intervalMin")
    for n in 2...3 {
      d.w.clock.advance(30 * 60_000)
      r = await d.digest(failing).run(secrets: [], force: false)
      let attempts = try d.metaJSON(id)["attempts"]
      #expect(r.failed == 1 && attempts == .number(Double(n)), "try \(n)")
    }
    #expect(try d.meta(id).reason == "요약하지 못했어요 (3번 시도)")
    d.w.clock.advance(30 * 60_000)
    #expect(await d.digest(failing).run(secrets: [], force: true).outcome == .idle, "given up, even when forced")
    #expect(!FS.exists(d.root))
    #expect(d.logs.all.allSatisfy { !$0.contains("FAKE failure") }, "the error text is not logged")

    // A reply without a verdict, then one without a summary: failures too, never a rejection or an empty file.
    let id2 = try d.add("다른 FAKE 설계")
    d.reply(DocSummary(work: nil, title: "x", summary: "y"))
    #expect(await d.digest().run(secrets: [], force: false).failed == 1)
    d.w.clock.advance(30 * 60_000)
    d.reply(DocSummary(work: true, title: "x", summary: "  "))
    #expect(await d.digest().run(secrets: [], force: false).failed == 1)
    #expect(try d.meta(id2).status == .failed && d.metaJSON(id2)["attempts"] == 2)
    d.w.clock.advance(30 * 60_000)
    d.reply(designSummary())
    #expect(await d.digest().run(secrets: [], force: false).done == 1, "the third try works")
    #expect(try d.meta(id2).status == .done && d.meta(id2).reason == nil)
  }

  @Test("a model that cannot start stops the pass without using a try") @BotActor
  func modelUnavailable() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    let id = try d.add("평범한 FAKE 설계")
    let g = d.digest(DocThrowingEngine(error: ProcessError(code: "ENOENT", message: "spawn claude ENOENT")))
    let r = await g.run(secrets: [], force: false)
    #expect(r.outcome == .ran && r.taken == 0 && r.problems == ["model-unavailable"], "\(r)")
    #expect(try d.meta(id).status == .pending && d.metaJSON(id)["attempts"] == nil)
    #expect(await g.run(secrets: [], force: false).outcome == .idle, "the passes rest instead of failing to start every tick")
    d.w.clock.advance(30 * 60_000)
    #expect(await g.run(secrets: [], force: false).problems == ["model-unavailable"], "then try again")
    #expect(d.w.textRequests.isEmpty)
  }

  @Test("a project label that would leave the folder (a root above the home is \"..\") is never written to") @BotActor
  func labelEscape() async throws {
    let base = try TempDataRoot.makeTempDir("slackme-docs-")
    defer { FS.rm(base, recursive: true) }
    let home = JSPath.join(base, "home")
    try FS.mkdirp(home)
    var d = try DocsWorld()
    defer { d.remove() }
    var cfg = d.w.ctx.cfg
    cfg.knowledge.chatDecisions?.projects = [base]  // the home's parent: SessionProjects labels it ".."
    cfg.hub.dir = JSPath.join(home, "kb")
    #expect(HubProjects.list(cfg, home: home).map(\.label) == [".."])
    let ctx = KnowledgeContext(cfg: cfg, paths: d.w.paths, env: d.w.ctx.env, clock: d.w.clock, home: home, timeZone: KnowledgeFixture.utc)
    let id = try d.add("평범한 FAKE 설계", project: "..")
    d.reply(designSummary())
    let r = await DocDigest(ctx: ctx, text: d.w.llm, log: { _ in }, location: { _ in .ok }).run(secrets: [], force: false)
    #expect(r.failed == 1 && r.problems == ["write-failed"], "\(r)")
    #expect(try d.meta(id).reason == "요약 파일을 쓰지 못했어요 · 다음 회차에 다시 해요 (1/3)")
    #expect(!FS.exists(JSPath.join(base, "docs")) && !FS.exists(JSPath.join(home, "docs")), "nothing outside the folder")
  }

  @Test("the hub off, or a location the check refuses: no model run, nothing written, the refusal logged once") @BotActor
  func offOrRefused() async throws {
    var d = try DocsWorld { $0.hub.enabled = false }
    defer { d.remove() }
    let id = try d.add("평범한 FAKE 설계")
    d.reply(designSummary())
    #expect(await d.digest().run(secrets: [], force: true).outcome == .disabled)
    d.w.ctx.cfg.hub.enabled = true
    // The real check: this temp folder lies under /var, a link to /private/var (PLAN §10: the real-path rule answers first).
    let real = DocDigest(ctx: d.w.ctx, text: d.w.llm, log: { [logs = d.logs] in logs.add($0) }, location: DocDigest.check)
    let r = await real.run(secrets: [], force: true)
    #expect(r.outcome == .location && r.location == "경로에 링크가 있거나 실제 폴더 이름과 달라요 · 실제 위치를 골라 주세요", "\(r)")
    _ = await real.run(secrets: [], force: true)
    #expect(d.logs.all == ["자료 요약 보류 (대기 1개): 경로에 링크가 있거나 실제 폴더 이름과 달라요 · 실제 위치를 골라 주세요"], "logged once")
    d.w.ctx.cfg.hub.dir = "kb"
    #expect(await DocDigest(ctx: d.w.ctx, text: d.w.llm, log: { _ in }, location: DocDigest.check).run(secrets: [], force: true).location
      == "폴더 위치는 ~/ 또는 / 로 시작하는 경로여야 해요")
    let status = try d.meta(id).status
    #expect(d.w.textRequests.isEmpty && !FS.exists(d.root) && status == .pending)
  }

  @Test("egress: a secret in the text fails it for good before any run; a summary the filter refuses is never written") @BotActor
  func egress() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    let a = try d.add("배포 키는 \(docSecret) 이다")
    var r = await d.digest().run(secrets: [docSecret], force: false)
    #expect(r.failed == 1 && r.runs == 0 && d.w.textRequests.isEmpty)
    #expect(try d.meta(a).reason == "자료에 비밀값으로 보이는 문자열이 있어요 (known-secret) · 빼고 다시 넣어 주세요" && d.metaJSON(a)["attempts"] == 3)
    let b = try d.add("평범한 FAKE 설계")
    var leaky = designSummary()
    leaky.decisions.append("토큰 \(docToken) 을 쓴다")
    d.reply(leaky)
    r = await d.digest().run(secrets: [docSecret], force: false)
    #expect(r.failed == 1 && r.problems == ["egress-refused"], "\(r)")
    #expect(try d.meta(b).reason == "요약에 내보낼 수 없는 문자열이 있어요 (token-pattern) · 다음 회차에 다시 해요 (1/3)")
    #expect(!FS.exists(d.root), "nothing written")
    let stored = try FS.readText(JSPath.join(d.docDir(b), "meta.json"))
    #expect(!d.logs.all.joined().contains("FAKE0000") && !stored.contains("FAKE0000"))
  }

  @Test("deleted while the model ran: no summary is left behind") @BotActor
  func deletedMeanwhile() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    let id = try d.add("평범한 FAKE 설계")
    let dir = d.docDir(id)
    d.w.llm.onText { _ in
      FS.rm(dir, recursive: true)  // doc-delete, between the run and the write
      return ModelOutput(text: "", structured: designSummary().json)
    }
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.done == 0 && r.problems.isEmpty, "\(r)")
    #expect(!FS.exists(dir) && KnowledgeFixture.tree(d.root).isEmpty, "no summary, no meta brought back")
  }

  @Test("names: same title and date → -2; a file that is not ours is never overwritten") @BotActor
  func names() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    let docs = JSPath.join(d.root, docLabel, "docs")
    try FS.mkdirp(docs)
    try FS.writeFile(JSPath.join(docs, "2026-01-14-캐시-계층-설계.md"), "# 직접 넣은 메모\n")
    let a = try d.add("FAKE 1")
    let b = try d.add("FAKE 2")
    d.reply(designSummary())
    #expect(await d.digest().run(secrets: [], force: false).done == 2)
    #expect(try d.meta(a).summaryFile == "\(docLabel)/docs/2026-01-14-캐시-계층-설계-2.md")
    #expect(try d.meta(b).summaryFile == "\(docLabel)/docs/2026-01-14-캐시-계층-설계-3.md")
    #expect(try FS.readText(JSPath.join(docs, "2026-01-14-캐시-계층-설계.md")) == "# 직접 넣은 메모\n")
  }

  @Test("maxDocsPerRun per pass, oldest first; a project off the list waits without using a try, then goes on") @BotActor
  func budgetAndProjects() async throws {
    var d = try DocsWorld { $0.hub.maxDocsPerRun = 1 }
    defer { d.remove() }
    let gone = try d.add("FAKE 다른 프로젝트", project: "work-other")
    let first = try d.add("FAKE 1")
    let second = try d.add("FAKE 2")
    d.reply(designSummary())
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.taken == 1 && r.done == 1)
    #expect(try d.meta(first).status == .done && d.meta(second).status == .pending)
    #expect(try d.meta(gone).status == .failed && d.meta(gone).reason == "작업 프로젝트 목록에 없는 프로젝트예요 · 프로젝트를 다시 넣거나 자료를 지워 주세요")
    #expect(try d.metaJSON(gone)["attempts"] == nil)
    #expect(await d.digest().run(secrets: [], force: false).done == 1)
    #expect(try d.meta(second).status == .done)
    // The project is back: after hub.intervalMin it is filed.
    try FS.mkdirp(JSPath.join(d.w.home, "work", "other"))
    d.w.ctx.cfg.knowledge.chatDecisions?.projects.append("~/work/other")
    d.w.clock.advance(30 * 60_000)
    #expect(await d.digest().run(secrets: [], force: false).done == 1)
    #expect(try d.meta(gone).status == .done && d.meta(gone).summaryFile?.hasPrefix("work-other/docs/") == true)
  }

  @Test("never overlapping: a second call returns at once while a pass runs; a pass in another process (the lock) too") @BotActor
  func overlap() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    try d.add("평범한 FAKE 설계")
    let gate = DocGate()
    let g = d.digest(DocGatedEngine(gate: gate))
    let first = Task { @BotActor in await g.run(secrets: [], force: false) }
    while await gate.entered == 0 { await Task.yield() }
    #expect(await g.run(secrets: [], force: false).outcome == .busy)
    await g.maybeRun(secrets: [])
    await gate.release()
    #expect(await first.value.done == 1)
    try d.add("또 다른 FAKE 설계")
    let fd = open(JSPath.join(d.w.state, "docs-digest.lock"), O_RDWR | O_CREAT, 0o600)
    defer { close(fd) }
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(await d.digest().run(secrets: [], force: false).outcome == .busy)
    flock(fd, LOCK_UN)
  }

  @Test("end to end: doc-import through the save tool, the digest, doc-delete takes the summary back") @BotActor
  func endToEnd() async throws {
    let d = try DocsWorld()
    defer { d.remove() }
    // The config on disk (the save tool reads it) with the same project and folder.
    var cfg = try JSONParser.parse(try FS.readText(d.w.paths.configFile)).objectValue!
    cfg["knowledge"] = ["channels": ["C0FAKECHAN1"], "chatDecisions": ["projects": ["~/work/example-repo"]]]
    cfg["hub"] = ["enabled": true, "dir": .string(d.root)]
    try FS.writeFile(d.w.paths.configFile, JSONWriter.stringify(.object(cfg), indent: 2) + "\n")
    let save = Save.Context(paths: d.w.paths, env: d.w.ctx.env, home: d.w.home, clock: d.w.clock, guardBinary: "/nonexistent/slackme-guard")
    func op(_ o: JSONValue) async -> JSONValue { (try? JSONParser.parse(await Save.handle(Array(JSONWriter.stringify(o).utf8), save))) ?? .null }
    let imported = await op([
      "kind": "doc-import", "title": "FAKE 회의록", "docKind": "meeting", "project": .string(docLabel), "date": "2026-01-14", "sourceName": "붙여넣기",
      "text": "FAKE 회의: 배포는 주 1회로 정함",
    ])
    let id = try #require(imported["id"]?.stringValue)
    d.reply(designSummary("주간 회의"))
    #expect(await d.digest().run(secrets: [], force: false).done == 1)
    let rel = try #require(try d.meta(id).summaryFile)
    let written = try FS.readText(JSPath.join(d.root, rel))
    #expect(written.contains("- 종류: 회의록 · 날짜: 2026-01-14"))
    let deleted = await op(["kind": "doc-delete", "id": .string(id)])
    #expect(deleted == ["ok": true, "removed": [.string("state/docs/\(id)"), .string(rel)]], "\(deleted)")
    #expect(!FS.exists(JSPath.join(d.root, rel)) && !FS.exists(d.docDir(id)))
  }
}

@Suite("docs: CLI", .serialized)
struct DocsCLITests {
  @Test("docs list | status | run, and the usage: ids, kinds, projects, statuses and titles, never the text") @BotActor
  func cli() async throws {
    var d = try DocsWorld()
    defer { d.remove() }
    let a = try d.add("FAKE 본문 하나", title: "FAKE 첫 자료")
    let b = try d.add("FAKE 본문 둘", title: "FAKE 둘째 자료", kind: .meeting, project: "_team", date: "2026-01-10")
    var m = try d.metaJSON(b).objectValue!
    m["status"] = "done"
    try FS.writeFile(JSPath.join(d.docDir(b), "meta.json"), JSONWriter.stringify(.object(m)))
    let k = d.w.service()
    let out = LogLines()
    let err = LogLines()
    func run(_ args: [String]) async -> Int32 {
      await KnowledgeCommands.docs(k, args: args, secrets: [], out: { out.add($0) }, err: { err.add($0) })
    }
    #expect(await run(["list"]) == 0)
    #expect(out.all == ["\(a)\t2026-01-14\tdesign\t\(docLabel)\tpending\tFAKE 첫 자료", "\(b)\t2026-01-10\tmeeting\t_team\tdone\tFAKE 둘째 자료"])
    #expect(await run(["status"]) == 0)
    let status = out.all.last ?? ""
    #expect(status.contains("docs=2 · pending=1 · done=1 · rejected=0 · failed=0 (retry 0)") && status.contains("enabled=true"), "\(status)")
    #expect(!out.all.joined().contains("본문"), "never the text")
    // The service's digest uses the real location check: this temp folder is refused.
    let r = await k.docs.run(secrets: [], force: true)
    #expect(r.outcome == .location && r.location == "경로에 링크가 있거나 실제 폴더 이름과 달라요 · 실제 위치를 골라 주세요")
    #expect(await run([]) == 1 && err.all.last == "사용법: docs status | list")
    #expect(await run(["run"]) == 1 && err.all.last == "사용법: docs status | list", "the loop runs the digest")
  }
}
