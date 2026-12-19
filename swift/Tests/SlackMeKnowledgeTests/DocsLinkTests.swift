// private/knowledge-hub (agent L, PLAN §9, §10): link documents in the digest — fetched first through a stub `claude`
// (canned stream-json), then filed like any import — and the `docs` CLI's link parts. Also the digest's NFC egress
// checks and writeSummary's folder walk (PLAN §10 M2, M3). Scratch roots, a fixture HOME, FAKE data only; every temp dir
// lies under /var, so the passes that write get an injected `.ok` location verdict.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let LINK_T0 = 1_768_446_245_678  // 2026-01-15T03:04:05.678Z
private let linkLabel = "work-example-repo"
private let linkHost = "www.notion.so"
private let linkToken = "gh" + "p_" + "FAKE" + String(repeating: "0", count: 32)

private func linkSummary(_ title: String = "FAKE 주간 설계") -> DocSummary {
  DocSummary(work: true, reason: "업무 설계 문서", title: title, summary: "FAKE 캐시 계층 설계 요약.", decisions: ["FAKE 매번 조회"], terms: ["SWR — FAKE"])
}

/// A Notion reply with this title and text.
private func notionPage(_ title: String = "FAKE 주간 설계", _ text: String = "# FAKE 주간 설계\n캐시는 매번 조회로 바꾼다.\n", truncated: Bool = false) -> String {
  LinkStream.page(content: LinkStream.notion(["title": .string(title), "text": .string(text), "truncated": .bool(truncated)]))
}

/// The knowledge folder on at <home>/kb, ~/work/example-repo a work project, a stub `claude` for the fetch runs.
@BotActor
private struct LinkDocsWorld {
  var l: LinkWorld
  let logs = LogLines()
  private var count = 0

  init(terms: [String] = [], configure: (inout Config) -> Void = { _ in }) throws {
    l = try LinkWorld(env: terms.isEmpty ? [:] : ["PRIVATE_TERMS": terms.joined(separator: ",")]) { cfg in
      cfg.hub.enabled = true
      cfg.knowledge.chatDecisions = .init(projects: ["~/work/example-repo"], intervalMin: 30, model: "sonnet")
      configure(&cfg)
    }
    l.w.ctx.cfg.hub.dir = JSPath.join(l.w.home, "kb")
    try FS.mkdirp(JSPath.join(l.w.home, "work", "example-repo"))
  }

  var w: KnowledgeFixture.World { l.w }
  var root: String { JSPath.join(w.home, "kb") }
  func docDir(_ id: String) -> String { JSPath.join(w.state, "docs", id) }

  func digest(links: LinkFetch? = nil, location: HubLayout.Check = .ok) -> DocDigest {
    let logs = logs
    return DocDigest(ctx: w.ctx, text: w.llm, log: { logs.add($0) }, location: { _ in location }, links: links ?? l.fetcher())
  }

  /// A link document as doc-import-link leaves it (meta.json only; `text`: as if fetched already).
  @discardableResult
  mutating func addLink(_ url: String = LinkStream.notionURL, title: String? = nil, text: String? = nil) throws -> String {
    count += 1
    let id = "20260115-030405-\(jsPadStart(String(count), 6, "0"))"
    var m = DocMeta(
      id: id, title: title ?? linkHost, kind: .design, project: linkLabel, date: "2026-01-14", addedAt: Double(LINK_T0), sourceName: linkHost, sourceExt: nil,
      chars: text.map(jsLength) ?? 0)
    m.sourceURL = url
    try FS.mkdirp(docDir(id), mode: 0o700)
    if let text { try FS.writeFile(JSPath.join(docDir(id), "text.md"), text, mode: 0o600) }
    try FS.writeFile(JSPath.join(docDir(id), "meta.json"), JSONWriter.stringify(m.json, indent: 2) + "\n", mode: 0o600)
    return id
  }

  /// A file import (meta.json and text.md), for the checks that are not link-specific.
  @discardableResult
  mutating func addFile(_ text: String, title: String = "FAKE 설계") throws -> String {
    count += 1
    let id = "20260115-030405-\(jsPadStart(String(count), 6, "0"))"
    let m = DocMeta(id: id, title: title, kind: .design, project: linkLabel, date: "2026-01-14", addedAt: Double(LINK_T0), sourceName: "fake.md", sourceExt: nil, chars: jsLength(text))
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
  func remove() { l.remove() }
}

@Suite("docs: link imports in the digest", .serialized)
struct DocsLinkPassTests {
  @Test("end to end: doc-import-link → fetched (one connector run) → filed with its link; doc-delete takes everything back") @BotActor
  func endToEnd() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    var cfg = try JSONParser.parse(try FS.readText(d.w.paths.configFile)).objectValue!
    cfg["knowledge"] = ["channels": ["C0FAKECHAN1"], "chatDecisions": ["projects": ["~/work/example-repo"]]]
    cfg["hub"] = ["enabled": true, "dir": .string(d.root)]
    try FS.writeFile(d.w.paths.configFile, JSONWriter.stringify(.object(cfg), indent: 2) + "\n")
    let save = Save.Context(paths: d.w.paths, env: d.w.ctx.env, home: d.w.home, clock: d.w.clock, guardBinary: "/nonexistent/slackme-guard")
    func op(_ o: JSONValue) async -> JSONValue { (try? JSONParser.parse(await Save.handle(Array(JSONWriter.stringify(o).utf8), save))) ?? .null }
    let imported = await op(["kind": "doc-import-link", "url": .string(LinkStream.notionURL), "docKind": "design", "project": .string(linkLabel), "date": "2026-01-14"])
    let id = try #require(imported["id"]?.stringValue, "\(imported)")
    #expect(imported["meta"]?["title"] == .string(linkHost) && imported["meta"]?["chars"] == 0)
    let page = "# FAKE 주간 설계\n캐시는 매번 조회로 바꾼다.\n"
    try d.l.reply([notionPage("FAKE 주간 설계", page)])
    d.reply(linkSummary())

    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.outcome == .ran && r.taken == 1 && r.done == 1 && r.fetched == 1 && r.runs == 2 && r.problems.isEmpty, "\(r)")
    #expect(d.l.calls.count == 1, "one fetch run")
    // text.md: the page as the tool returned it (0600); meta: the page's title (it was the host), chars, link kept.
    let textFile = JSPath.join(d.docDir(id), "text.md")
    #expect(try FS.readText(textFile) == page && d.mode(textFile) == "600")
    #expect(try FS.readdir(d.docDir(id)).sorted() == ["meta.json", "text.md"], "no temp file left")
    let m = try d.meta(id)
    #expect(m.status == .done && m.title == "FAKE 주간 설계" && m.chars == jsLength(page) && m.sourceURL == LinkStream.notionURL && m.sourceName == linkHost)
    #expect(try d.metaJSON(id)["attempts"] == 1 && d.metaJSON(id)["truncated"] == nil, "the fetch is not a try; the summary is")
    // The summary: the link on its third line; the summary run saw the page, never the fetch model's words.
    let rel = try #require(m.summaryFile)
    let lines = jsSplit(try FS.readText(JSPath.join(d.root, rel)), "\n")
    #expect(lines[0] == "# FAKE 주간 설계" && jsStartsWith(lines[1], "- 종류: 설계 문서") && lines[2] == "- 원본 링크: \(LinkStream.notionURL)")
    #expect(DocSummaryFile.id(atPath: JSPath.join(d.root, rel)) == id)
    #expect(d.prompts.count == 1 && d.prompts[0].contains(page) && !d.prompts[0].contains("FAKE MODEL WORDS"))
    #expect(d.logs.all == ["자료 요약 1개: 완료 1 · 업무 자료 아님 0 · 실패 0 (모델 실행 2회) · 링크 1개 가져옴"])
    // Done is done.
    #expect(await d.digest().run(secrets: [], force: true).outcome == .idle)
    #expect(d.l.calls.count == 1)
    let deleted = await op(["kind": "doc-delete", "id": .string(id)])
    #expect(deleted == ["ok": true, "removed": [.string("state/docs/\(id)"), .string(rel)]], "\(deleted)")
    #expect(!FS.exists(d.docDir(id)) && !FS.exists(JSPath.join(d.root, rel)))
  }

  @Test("a fetched personal page ends rejected: nothing in the folder, nothing logged") @BotActor
  func personal() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    let id = try d.addLink()
    try d.l.reply([notionPage("FAKE 주말 계획", "FAKE 개인 메모: 주말 가족 여행 일정과 병원 예약")])
    d.reply(DocSummary(work: false, reason: "개인 일정이라 업무 자료가 아님"))
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.rejected == 1 && r.done == 0 && r.fetched == 1, "\(r)")
    let m = try d.meta(id)
    #expect(m.status == .rejected && m.reason == "업무 자료로 보이지 않아요" && m.summaryFile == nil)
    #expect(!FS.exists(d.root), "the folder is not even created")
    #expect(!d.logs.all.joined().contains("주말") && !d.logs.all.joined().contains("개인 일정"))
    #expect(await d.digest().run(secrets: [], force: true).outcome == .idle, "rejected stays rejected")
  }

  @Test("private terms: in the fetched page → rejected with no summary run; in the title or the link → rejected before any run") @BotActor
  func privateTerms() async throws {
    var d = try LinkDocsWorld(terms: ["fakeprivateterm"])
    defer { d.remove() }
    let a = try d.addLink()
    try d.l.reply([notionPage("FAKE 설계", "회의 중 FakePrivateTerm 얘기도 나옴")])
    d.reply(linkSummary())
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.rejected == 1 && r.runs == 1 && d.w.textRequests.isEmpty, "\(r)")
    #expect(try d.meta(a).status == .rejected && FS.readdir(d.docDir(a)) == ["meta.json"], "rejected before the page is kept")
    let b = try d.addLink(title: "FAKEPRIVATETERM 정리")
    let c = try d.addLink("https://www.notion.so/fake-team/fakeprivateterm-notes-0123")
    let r2 = await d.digest().run(secrets: [], force: false)
    #expect(r2.rejected == 2 && r2.runs == 0 && d.l.calls.count == 1, "no fetch run for either: \(r2)")
    for id in [b, c] { #expect(try d.meta(id).status == .rejected && d.meta(id).reason == "업무 자료로 보이지 않아요") }
    #expect(!FS.exists(d.root))
  }

  @Test("a secret in the fetched page fails it for good before any summary run") @BotActor
  func secretInPage() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    let id = try d.addLink()
    try d.l.reply([notionPage("FAKE 배포", "배포 토큰은 \(linkToken) 이다")])
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.failed == 1 && d.w.textRequests.isEmpty, "\(r)")
    #expect(try d.meta(id).reason == "자료에 비밀값으로 보이는 문자열이 있어요 (token-pattern) · 빼고 다시 넣어 주세요" && d.metaJSON(id)["attempts"] == 3)
    #expect(try FS.readdir(d.docDir(id)) == ["meta.json"], "the page is never kept")
    let stored = try FS.readText(JSPath.join(d.docDir(id), "meta.json"))
    #expect(!stored.contains("FAKE0000") && !d.logs.all.joined().contains("FAKE0000"))
  }

  @Test("retries: a failed fetch is a try — again after hub.intervalMin, at most 3; the reason names the source") @BotActor
  func retryCap() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    let id = try d.addLink()
    try d.l.reply([LinkStream.page(content: LinkStream.blocks("object_not_found FAKE"), isError: true)])
    var r = await d.digest().run(secrets: [], force: false)
    #expect(r.failed == 1 && r.problems == ["fetch-failed"] && r.runs == 1, "\(r)")
    #expect(try d.meta(id).reason == "Notion 페이지를 가져오지 못했어요 · 링크와 접근 권한을 확인해 주세요 · 다음 회차에 다시 해요 (1/3)")
    #expect(await d.digest().run(secrets: [], force: false).outcome == .idle, "not again before hub.intervalMin")
    for n in 2...3 {
      d.w.clock.advance(30 * 60_000)
      r = await d.digest().run(secrets: [], force: false)
      #expect(try d.metaJSON(id)["attempts"] == .number(Double(n)) && r.failed == 1, "try \(n)")
    }
    #expect(try d.meta(id).reason == "Notion 페이지를 가져오지 못했어요 · 링크와 접근 권한을 확인해 주세요 (3번 시도)" && d.meta(id).status == .failed)
    d.w.clock.advance(30 * 60_000)
    #expect(await d.digest().run(secrets: [], force: true).outcome == .idle, "given up, even when forced")
    #expect(d.l.calls.count == 3 && !FS.exists(JSPath.join(d.docDir(id), "text.md")) && !FS.exists(d.root))
    #expect(d.logs.all.allSatisfy { !$0.contains("object_not_found") })
  }

  @Test("a fetched page whose summary fails: the next try is the summary alone (no second fetch)") @BotActor
  func fetchedThenSummaryFails() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    let id = try d.addLink()
    try d.l.reply([notionPage()])
    d.reply(DocSummary(work: nil))
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.fetched == 1 && r.failed == 1 && r.problems == ["distill-failed"], "\(r)")
    #expect(try d.meta(id).reason == "요약하지 못했어요 · 다음 회차에 다시 해요 (1/3)" && d.metaJSON(id)["attempts"] == 1)
    #expect(try d.meta(id).title == "FAKE 주간 설계" && FS.exists(JSPath.join(d.docDir(id), "text.md")))
    d.w.clock.advance(30 * 60_000)
    d.reply(linkSummary())
    #expect(await d.digest().run(secrets: [], force: false).done == 1)
    #expect(d.l.calls.count == 1, "fetched once")
    #expect(try d.metaJSON(id)["attempts"] == 2)
  }

  @Test("a connector run that cannot start pauses the passes without using a try") @BotActor
  func cannotStart() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    let id = try d.addLink()
    let g = d.digest(links: LinkFetch(ctx: d.w.ctx, executable: "/nonexistent/FAKE-claude"))
    let r = await g.run(secrets: [], force: false)
    #expect(r.outcome == .ran && r.taken == 0 && r.runs == 0 && r.problems == ["connector-unavailable"], "\(r)")
    #expect(try d.meta(id).status == .pending && d.metaJSON(id)["attempts"] == nil)
    #expect(await g.run(secrets: [], force: false).outcome == .idle, "the passes rest")
    d.w.clock.advance(30 * 60_000)
    #expect(await g.run(secrets: [], force: false).problems == ["connector-unavailable"], "then try again")
  }

  @Test("a page cut short: meta gets truncated true (the app's 일부만 가져왔어요); the title stays when the owner gave one") @BotActor
  func truncated() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    let id = try d.addLink(title: "FAKE 직접 붙인 제목")
    try d.l.reply([notionPage("FAKE 페이지 제목", "FAKE 앞부분", truncated: true)])
    d.reply(linkSummary())
    #expect(await d.digest().run(secrets: [], force: false).done == 1)
    #expect(try d.metaJSON(id)["truncated"] == true && d.meta(id).title == "FAKE 직접 붙인 제목")
  }

  @Test("the link line only when the link alone passes the egress check") @BotActor
  func linkLine() async throws {
    var d = try LinkDocsWorld(terms: ["fakeslugterm"])
    defer { d.remove() }
    // Fetched before the term was listed: the page is fine, the link names the term.
    let id = try d.addLink("https://www.notion.so/fake-team/fakeslugterm-0123", text: "FAKE 평범한 설계\n")
    d.reply(linkSummary())
    #expect(await d.digest().run(secrets: [], force: false).done == 1)
    let file = try FS.readText(JSPath.join(d.root, try #require(try d.meta(id).summaryFile)))
    #expect(!file.contains("원본 링크") && !file.contains("fakeslugterm"))
  }

  @Test("off: returns at once, no run; a stored link the rules refuse fails for good without a run") @BotActor
  func offAndBadLink() async throws {
    var d = try LinkDocsWorld { $0.hub.enabled = false }
    defer { d.remove() }
    let id = try d.addLink()
    #expect(await d.digest().run(secrets: [], force: true).outcome == .disabled)
    #expect(try d.meta(id).status == .pending && d.l.calls.isEmpty)
    d.l.w.ctx.cfg.hub.enabled = true
    let bad = try d.addLink("http://www.notion.so/FAKE")
    let web = try d.addLink("https://example.com/FAKE-page")
    try d.l.reply([notionPage()])
    d.reply(linkSummary())
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.done == 1 && r.failed == 2 && d.l.calls.count == 1, "\(r)")
    #expect(try d.meta(bad).reason == "https:// 로 시작하는 링크만 넣을 수 있어요" && d.metaJSON(bad)["attempts"] == 3)
    #expect(try d.meta(web).reason == "지금은 Notion·Confluence 링크만 가져올 수 있어요")
  }

  @Test("deleted while the page came in: no text.md, nothing brought back") @BotActor
  func deletedMeanwhile() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    let id = try d.addLink()
    let dir = d.docDir(id)
    try d.l.stubs.install("claude", responses: [StubResponse(stdout: notionPage())], extraScript: "rm -rf '\(dir)'")
    d.reply(linkSummary())
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.done == 0 && r.fetched == 0 && r.problems.isEmpty, "\(r)")
    #expect(!FS.exists(dir) && !FS.exists(d.root))
  }
}

@Suite("docs: NFC checks and the folder walk (PLAN §10)", .serialized)
struct DocsLinkHardeningTests {
  @Test("M3: a private term matches whatever the normal form of the text or the term") @BotActor
  func nfc() async throws {
    let term = "비밀프로젝트"
    var d = try LinkDocsWorld(terms: [term])
    defer { d.remove() }
    let a = try d.addFile("회의 중 \(term.decomposedStringWithCanonicalMapping) 얘기")
    d.reply(linkSummary())
    #expect(await d.digest().run(secrets: [], force: false).rejected == 1)
    #expect(try d.meta(a).status == .rejected)
    var e = try LinkDocsWorld(terms: [term.decomposedStringWithCanonicalMapping])
    defer { e.remove() }
    let b = try e.addFile("회의 중 \(term) 얘기")
    e.reply(linkSummary())
    #expect(await e.digest().run(secrets: [], force: false).rejected == 1)
    #expect(try e.meta(b).status == .rejected && e.w.textRequests.isEmpty)
  }

  @Test("M2: the summary folders are made one at a time and never through a link; nothing lands outside") @BotActor
  func neverThroughALink() async throws {
    let outside = try TempDataRoot.makeTempDir("slackme-outside-")
    defer { FS.rm(outside, recursive: true) }
    var d = try LinkDocsWorld()
    defer { d.remove() }
    try FS.mkdirp(d.root, mode: 0o700)
    // The project folder is a link to elsewhere.
    #expect(symlink(outside, JSPath.join(d.root, linkLabel)) == 0)
    let a = try d.addFile("FAKE 설계 하나")
    d.reply(linkSummary())
    let r = await d.digest().run(secrets: [], force: false)
    #expect(r.failed == 1 && r.problems == ["write-failed"], "\(r)")
    #expect(try FS.readdir(outside).isEmpty, "nothing written through the link")
    #expect(try d.meta(a).reason == "요약 파일을 쓰지 못했어요 · 다음 회차에 다시 해요 (1/3)")
    // A real project folder whose docs/ is a link: the same.
    FS.rm(JSPath.join(d.root, linkLabel))
    try FS.mkdirp(JSPath.join(d.root, linkLabel), mode: 0o700)
    #expect(symlink(outside, JSPath.join(d.root, linkLabel, "docs")) == 0)
    d.w.clock.advance(30 * 60_000)
    #expect(await d.digest().run(secrets: [], force: false).problems == ["write-failed"])
    #expect(try FS.readdir(outside).isEmpty)
    // Once it is a folder, filed.
    FS.rm(JSPath.join(d.root, linkLabel, "docs"))
    d.w.clock.advance(30 * 60_000)
    #expect(await d.digest().run(secrets: [], force: false).done == 1)
    #expect(d.mode(JSPath.join(d.root, linkLabel, "docs")) == "700")
  }
}

@Suite("docs: CLI for link imports", .serialized)
struct DocsLinkCLITests {
  @Test("docs list shows a link's host; docs fetch prints the kind, title, length and cut flag only — never the text") @BotActor
  func cli() async throws {
    var d = try LinkDocsWorld()
    defer { d.remove() }
    let file = try d.addFile("FAKE 본문", title: "FAKE 파일 자료")
    let link = try d.addLink()
    d.l.w.ctx.cfg.backends.bins.claude = d.l.claude  // the configured claude is the stub
    let k = d.w.service()
    let out = LogLines()
    let err = LogLines()
    func run(_ args: [String]) async -> Int32 { await KnowledgeCommands.docs(k, args: args, secrets: [], out: { out.add($0) }, err: { err.add($0) }) }
    #expect(await run(["list"]) == 0)
    #expect(out.all == [
      "\(file)\t2026-01-14\tdesign\t\(linkLabel)\tpending\tFAKE 파일 자료", "\(link)\t2026-01-14\tdesign\t\(linkLabel)\tpending\t\(linkHost)\t\(linkHost)",
    ])
    let secretPage = "FAKE 본문 SECRET-PAGE-TEXT"
    try d.l.reply([notionPage("FAKE 페이지", secretPage, truncated: true), LinkStream.page(content: LinkStream.blocks("FAKE"), isError: true)])
    #expect(await run(["fetch", LinkStream.notionURL]) == 0)
    #expect(out.all.last == "source=notion · title=FAKE 페이지 · chars=\(jsLength(secretPage)) · truncated=true")
    #expect(!(out.all + err.all).joined().contains("SECRET-PAGE-TEXT"), "never the text")
    #expect(await run(["fetch", LinkStream.notionURL]) == 1)
    #expect(err.all.last == "Notion 페이지를 가져오지 못했어요 · 링크와 접근 권한을 확인해 주세요")
    #expect(await run(["fetch", "https://docs.google.com/document/d/FAKE/edit"]) == 1 && err.all.last == "Google Drive 커넥터를 claude.ai에서 연결해야 해요")
    #expect(await run(["fetch"]) == 1 && err.all.last == KnowledgeCommands.docsFetchUsage)
    #expect(d.l.calls.count == 2, "refusals never start a run")
    // Nothing was written by the dry fetch.
    #expect(try d.meta(link).status == .pending && !FS.exists(JSPath.join(d.docDir(link), "text.md")))
  }
}
