// Agent H (private/knowledge-hub, PLAN §10): the knowledge folder pass — the owner's folder (Claude Code) and the
// bot-owned answer copy knowledge/hub/ (the only part answers read): what goes in (filtered), what never does, the
// manifests, the stand-down, the location gate, the cadence and the CLI. Temp dirs, a fixture HOME, a fake clock, FAKE
// data only; CANARY marks text that must never reach either tree, the state or the log.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let HT0 = 1_768_446_245_678  // 2026-01-15T03:04:05.678Z
private let HSID = "0f1e2d3c-FAKE-4eee-8fff-000000000003"
private let HSECRET = "FAKEknownsecretvalue0001"
private let SESSION_FILE = "owner-sessions/2026-01/2026-01-15-work-example-repo-0f1e2d3c.md"
private let MIRROR = "work-example-repo/sessions/2026-01/2026-01-15-work-example-repo-0f1e2d3c.md"
private let DOC_ID = "20260114-101010-abcdef"
private let DOC = "work-example-repo/docs/2026-01-14-cache-design.md"
private let DOC_TEXT =
  "# 캐시 설계\n- 종류: 설계 문서 · 날짜: 2026-01-14 · 프로젝트: work-example-repo · 자료 id: \(DOC_ID)\n\n## 요약\n매번 조회로 바꿔요\n\n## 결정\n- 캐시 → 매번 조회\n"

private final class HubLogLines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  func add(_ l: String) { lock.withLock { lines.append(l) } }
  var all: [String] { lock.withLock { lines } }
}

/// A location verdict a test can change between calls on the same pass object.
private final class VerdictBox: @unchecked Sendable {
  private let lock = NSLock()
  private var v: HubLayout.Check = .ok
  var value: HubLayout.Check {
    get { lock.withLock { v } }
    set { lock.withLock { v = newValue } }
  }
}

/// The folder on at <real temp>/knowledge (the injected location check accepts it; the path is a real one, so the
/// strict folder creation walks no link), ~/work/example-repo allowlisted (more roots when given; `missing` ones are
/// configured but not created), PRIVATE_TERMS "zzsideproj" by default.
@BotActor
private struct HubWorld {
  var w: KnowledgeFixture.World
  let hubDir: String
  let logs = HubLogLines()
  let verdict = VerdictBox()

  init(
    projects: [String] = ["~/work/example-repo"], missing: [String] = [], terms: String = "zzsideproj", configure: (inout Config) -> Void = { _ in }
  ) throws {
    let dir = JSPath.join(HubLayout.resolved(try TempDataRoot.makeTempDir("slackme-hub-")), "knowledge")
    hubDir = dir
    w = try KnowledgeFixture.World(nowMs: HT0, env: ["PRIVATE_TERMS": terms]) { cfg in
      cfg.hub.enabled = true
      cfg.hub.dir = dir
      cfg.knowledge.chatDecisions = .init(projects: projects + missing, intervalMin: 30, model: "sonnet")
      configure(&cfg)
    }
    for p in projects { try FS.mkdirp(expandHome(p, home: w.home)) }
  }

  var projectsDir: String { JSPath.join(w.home, ".claude", "projects") }
  var answer: String { HubLayout.answerRoot(knowledgeDir: w.knowledge) }
  func projectRoot(_ name: String = "example-repo") -> String { JSPath.join(w.home, "work", name) }

  /// A pass object over the current config (its verdict from the box).
  func hub() -> KnowledgeHub {
    let logs = logs
    let box = verdict
    return KnowledgeHub(ctx: w.ctx, projectsDir: projectsDir, log: { logs.add($0) }, locate: { _, _, _, _ in box.value })
  }

  func run(force: Bool = true) async -> HubPassResult { await hub().run(secrets: [HSECRET], force: force) }

  func file(_ rel: String) -> String? { try? FS.readText(JSPath.join(hubDir, rel)) }
  func answerFile(_ rel: String) -> String? { try? FS.readText(JSPath.join(answer, rel)) }
  func exists(_ rel: String) -> Bool { FS.exists(JSPath.join(hubDir, rel)) }
  func put(_ rel: String, _ text: String) throws {
    let p = JSPath.join(hubDir, rel)
    try FS.mkdirp(JSPath.dirname(p), mode: 0o700)
    try FS.writeFile(p, text)
  }
  var state: JSONValue { (try? JSONParser.parse(try FS.readText(JSPath.join(w.state, "hub.json")))) ?? .null }
  static func tree(_ root: String) -> [String] {
    KnowledgeFixture.tree(root).map { jsSlice($0.path, jsLength(root) + 1) }.filter { !jsStartsWith(JSPath.basename($0), ".") }.sorted()
  }
  /// Every file under the owner's folder / the answer copy, relative.
  var files: [String] { Self.tree(hubDir) }
  var answerFiles: [String] { Self.tree(answer) }

  func remove() {
    w.remove()
    FS.rm(JSPath.dirname(hubDir), recursive: true)
  }

  /// D finished a summary: its meta.json (status done) and the file in the owner's folder.
  func doneDoc(id: String = DOC_ID, rel: String = DOC, text: String = DOC_TEXT, project: String = "work-example-repo", status: DocMeta.Status = .done)
    throws
  {
    var m = DocMeta(
      id: id, title: "캐시 설계", kind: .design, project: project, date: "2026-01-14", addedAt: Double(HT0), sourceName: "design.md", sourceExt: "md",
      chars: 100, status: status)
    m.summaryFile = rel
    let dir = DocsInbox.docDir(stateDir: w.state, id: id)
    try FS.mkdirp(dir, mode: 0o700)
    try FS.writeFile(JSPath.join(dir, DocsInbox.meta), JSONWriter.stringify(m.json))
    try put(rel, text)
  }

  /// One source of every kind for ~/work/example-repo, with FAKE content (and CANARY where it must stay out).
  func seed() throws {
    let k = w.knowledge
    try FS.mkdirp(k)
    try FS.writeFile(
      JSPath.join(k, "owner-chat-decisions.md"),
      """
      # Alex의 Claude 대화 결정
      - (2026-01-10 · work-example-repo) 캐시 → 매번 조회 — 정합성
      - (2026-01-11 · work-zzother) CANARY-OTHER-PROJECT-FAKE → 무시
      - (2026-01-12 · work-example_repo) 배포 → 금요일 금지
      - (2026-01-13 · work-example-repo) 로그 → zzsideproj CANARY-PRIVATE-LINE-FAKE
      - (2026-01-14 · work-example.repo) CANARY-UNKNOWN-LABEL-FAKE → 무시

      """)
    try FS.writeFile(JSPath.join(k, "decisions.md"), "# 팀 결정\n- (2026-01-09) 릴리스 주기 → 2주\n")
    try FS.writeFile(JSPath.join(k, "owner-sessions.md"), "# Alex의 작업 세션 기록 (최신순)\n")
    try FS.mkdirp(JSPath.join(k, "owner-sessions", "2026-01"))
    try FS.writeFile(JSPath.join(k, SESSION_FILE), "# 캐시 전략 변경\n- 기간: 2026-01-15 01:00 · 프로젝트: work-example-repo · 세션: 0f1e2d3c\n\n## 결정\n- 캐시 → 매번 조회 — 정합성\n")
    try FS.writeFile(JSPath.join(k, "owner-sessions/2026-01/2026-01-14-work-zzother-aaaaaaaa.md"), "# CANARY-OTHER-SESSION-FAKE\n")
    var st = SessionMemoryState()
    var live = SessionMemoryState.Session(transcript: "/FAKE/a.jsonl", project: "work-example-repo", cwd: projectRoot())
    live.file = SESSION_FILE
    live.startedAt = 1_768_438_800_000
    live.lastAt = 1_768_441_200_000
    live.record = SessionRecord(
      title: "캐시 전략 변경", decisions: [.init(topic: "캐시", decision: "매번 조회", why: "정합성")], results: [.init(what: "cache.ts 수정", evidence: "PR #7")],
      process: [], open: [])
    st[HSID] = live
    var archived = SessionMemoryState.Session(transcript: "/FAKE/b.jsonl", project: "work-example-repo", cwd: projectRoot())
    archived.file = "archive/2026-01/2025-12-01-work-example-repo-bbbbbbbb.md"
    archived.archived = true
    st["archived-FAKE"] = archived
    var other = SessionMemoryState.Session(transcript: "/FAKE/c.jsonl", project: "work-example-repo", cwd: "/FAKE/zzother")
    other.file = "owner-sessions/2026-01/2026-01-14-work-zzother-aaaaaaaa.md"
    other.record = SessionRecord(title: "CANARY-OTHER-RECORD-FAKE", decisions: [.init(topic: "CANARY", decision: "x", why: "")], results: [], process: [], open: [])
    st["other-FAKE"] = other
    try FS.writeFile(JSPath.join(w.state, "session-memory.json"), JSONWriter.stringify(st.json))
    let mem = JSPath.join(projectsDir, HubFiles.encode(projectRoot()), "memory")
    try FS.mkdirp(mem)
    try FS.writeFile(JSPath.join(mem, "project_cache.md"), "---\nname: 캐시 결정\ndescription: 캐시는 매번 조회\ntype: project\n---\n캐시는 매번 조회로 정했다.\n")
    try FS.writeFile(JSPath.join(mem, "user_profile.md"), "---\nname: 사용자\ntype: user\n---\nCANARY-USER-NOTE-FAKE\n")
    try FS.writeFile(JSPath.join(mem, "project_side.md"), "---\nname: 사이드\ntype: project\n---\nzzsideproj CANARY-PRIVATE-NOTE-FAKE\n")
    try FS.writeFile(JSPath.join(mem, "project_token.md"), "---\ntype: project\n---\n토큰 ghp_FAKEaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa CANARY-TOKEN-NOTE-FAKE\n")
    try FS.writeFile(JSPath.join(mem, "project_secret.md"), "---\ntype: project\n---\n값 \(HSECRET) CANARY-SECRET-NOTE-FAKE\n")
    try FS.writeFile(JSPath.join(mem, "project_zzsideproj.md"), "---\ntype: project\n---\n깨끗한 내용\n")
    try FS.writeFile(JSPath.join(mem, "MEMORY.md"), "- CANARY-MEMORY-INDEX-FAKE\n")
    let root = projectRoot()
    try FS.mkdirp(JSPath.join(root, ".dual-brain"))
    try FS.writeFile(JSPath.join(root, ".dual-brain", "MEMORY.md"), "# 프로젝트 기억\n- 캐시는 매번 조회\n")
    try FS.mkdirp(JSPath.join(root, ".omc", "plans"))
    try FS.mkdirp(JSPath.join(root, ".omx", "plans"))
    try FS.writeFile(JSPath.join(root, ".omc", "plans", "cache-plan.md"), "# 캐시 계획\n1단계: 조회로 바꾸기\n")
    try FS.writeFile(JSPath.join(root, ".omc", "plans", "side-plan.md"), "# 계획\nzzsideproj CANARY-PLAN-FAKE\n")
    try FS.writeFile(JSPath.join(root, ".omx", "plans", "deploy.md"), "# 배포 계획\n금요일 금지\n")
    try FS.writeFile(JSPath.join(root, ".omc", "notepad.md"), "작업 메모: 테스트 남음\n")
    try FS.writeFile(JSPath.join(root, ".omc", "project-memory.json"), #"{"techStack":"swift"}"#)
    try doneDoc()
  }
}

/// Every `../…` link of an INDEX.md, resolved against the INDEX's own folder.
private func links(_ index: String, at dir: String) -> [String] {
  jsSplit(index, "\n").compactMap { l in JSRegex(#"(\.\./[^\s()`]+)"#).exec(l)?[1] }.map { JSPath.resolve([dir, $0], cwd: "/") }
}

@Suite("knowledge folder: pass", .serialized)
struct HubPassTests {
  static let ownerFiles = [
    "INDEX.md", "_team/slack-decisions.md", "work-example-repo/INDEX.md", "work-example-repo/decisions.md", "work-example-repo/dual-brain.md",
    "work-example-repo/memory/project_cache.md", "work-example-repo/notes/omc-notepad.md", "work-example-repo/notes/omc-project-memory.json",
    "work-example-repo/plans/omc-cache-plan.md", "work-example-repo/plans/omx-deploy.md", MIRROR,
  ].sorted()
  static let answerFiles = [
    "INDEX.md", "work-example-repo/INDEX.md", DOC, "work-example-repo/dual-brain.md", "work-example-repo/memory/project_cache.md",
    "work-example-repo/notes/omc-notepad.md", "work-example-repo/notes/omc-project-memory.json", "work-example-repo/plans/omc-cache-plan.md",
    "work-example-repo/plans/omx-deploy.md",
  ].sorted()

  @Test("both trees from filtered sources; the answer copy links to what knowledge/ holds; nothing private anywhere") @BotActor
  func builds() async throws {
    let h = try HubWorld(missing: ["~/work/example_repo"])
    defer { h.remove() }
    try h.seed()
    let r = await h.run()
    #expect(r.outcome == .ran && r.root == h.hubDir && r.projects == ["work-example-repo"], "\(r)")
    // The owner's folder (Claude Code): as before; D's summary is D's.
    #expect(h.files == (Self.ownerFiles + [DOC]).sorted())
    #expect(r.written.sorted() == Self.ownerFiles)
    #expect(
      h.file("work-example-repo/decisions.md")
        == """
        # work-example-repo — 결정 기록
        Claude Code 대화와 작업 세션 기록에서 자동으로 모은 이 프로젝트의 결정이에요 (최신순). 날짜가 있는 기록이라 코드·PR과 다르면 최신 쪽이 맞아요.

        ## 대화에서 정한 것
        - (2026-01-12) 배포 → 금요일 금지
        - (2026-01-10) 캐시 → 매번 조회 — 정합성

        ## 작업 세션 기록에서
        - (2026-01-15) 캐시 → 매번 조회 — 정합성 (sessions/2026-01/2026-01-15-work-example-repo-0f1e2d3c.md)

        """)
    #expect(h.file(MIRROR) == (try FS.readText(JSPath.join(h.w.knowledge, SESSION_FILE))))
    #expect(jsStartsWith(h.file("work-example-repo/plans/omc-cache-plan.md") ?? "", "> 계획 문서 (결정이 아닐 수 있음) · 원본: .omc/plans/cache-plan.md\n\n# 캐시 계획\n"))
    let ownerIndex = try #require(h.file("work-example-repo/INDEX.md"))
    #expect(ownerIndex.contains("## 설계 문서·회의록 요약 (docs/)\n- 2026-01-14 · 설계 문서 · 캐시 설계 (docs/2026-01-14-cache-design.md)\n"))
    #expect(h.file("INDEX.md")?.contains("- work-example-repo/INDEX.md — 결정 3 · 작업 기록 1 · 자료 1 · 메모 1 · 계획 2 · 이어가기 3 · 최근 활동 2026-01-15\n") == true)
    // The answer copy: copies, D's done summary; no decisions, sessions or Slack log copied again.
    #expect(h.answerFiles == Self.answerFiles)
    #expect(r.answerWritten.sorted() == Self.answerFiles)
    #expect(h.answerFile(DOC) == DOC_TEXT)
    #expect(h.answerFile("work-example-repo/memory/project_cache.md") == h.file("work-example-repo/memory/project_cache.md"))
    let answerIndex = try #require(h.answerFile("work-example-repo/INDEX.md"))
    #expect(
      answerIndex.contains(
        "## 결정\n- ../../owner-chat-decisions.md — 줄 머리의 프로젝트가 `work-example-repo`, `work-example_repo`인 줄 3개\n\n## 작업 기록\n- ../../\(SESSION_FILE) (2026-01-15)\n"))
    #expect(answerIndex.contains("## 설계 문서·회의록 요약 (docs/)\n- 2026-01-14 · 설계 문서 · 캐시 설계 (docs/2026-01-14-cache-design.md)\n"))
    #expect(answerIndex.contains("## 계획 문서 (plans/, 결정이 아닐 수 있음)\n- plans/omc-cache-plan.md — 캐시 계획\n- plans/omx-deploy.md — 배포 계획\n"))
    #expect(!answerIndex.contains("캐시 전략 변경") && !answerIndex.contains("배포 → 금요일"), "links only: their text lives in knowledge/ once")
    let answerRoot = try #require(h.answerFile("INDEX.md"))
    #expect(answerRoot.contains("- work-example-repo/INDEX.md — 자료 1 · 메모 1 · 계획 2 · 이어가기 3\n"))
    #expect(answerRoot.contains("- ../decisions.md — Slack 채널에서 정리한 결정 기록\n- ../owner-chat-decisions.md — Claude Code 대화에서 정한 결정 (줄마다 프로젝트 이름)\n- ../owner-sessions.md"))
    // Every link resolves to a file knowledge/ holds.
    let rootLinks = links(answerRoot, at: h.answer)
    let projectLinks = links(answerIndex, at: JSPath.join(h.answer, "work-example-repo"))
    #expect(rootLinks.count == 3 && projectLinks.count == 3, "decisions, the session record, and the header's ../INDEX.md")
    for l in rootLinks + projectLinks { #expect(FS.exists(l) && jsStartsWith(l, h.w.knowledge + "/"), "\(l)") }
    // Modes: folders 0700, files 0600 (both trees).
    for d in [h.hubDir, JSPath.join(h.hubDir, "work-example-repo"), h.answer, JSPath.join(h.answer, "work-example-repo", "docs")] {
      #expect((try FS.stat(d)).mode & 0o777 == 0o700, "\(d)")
    }
    for f in Self.ownerFiles { #expect((try FS.stat(JSPath.join(h.hubDir, f))).mode & 0o777 == 0o600, "\(f)") }
    for f in Self.answerFiles { #expect((try FS.stat(JSPath.join(h.answer, f))).mode & 0o777 == 0o600, "\(f)") }
    // State: counts, skipped by category, both manifests; no content.
    let st = h.state
    #expect(st["enabled"] == true && st["audience"] == "answer" && st["location"]?["verdict"] == "ok" && st["flagged"] == nil)
    #expect(r.skipped == ["not-project": 1, "private-term": 4, "token-pattern": 1, "known-secret": 1], "\(r.skipped)")
    #expect((st["manifests"]?[h.hubDir]?.objectValue?.keys ?? []).sorted() == Self.ownerFiles)
    #expect((st["answerManifest"]?.objectValue?.keys ?? []).sorted() == Self.answerFiles)
    #expect(st["answer"]?["files"] == 9 && st["answer"]?["projects"]?["work-example-repo"]?["docs"] == 1 && st["answer"]?["dir"]?.stringValue == h.answer)
    // Never: another project's or an unknown label's lines, a non-project / private / secret note, MEMORY.md, a private
    // plan, a private term in a NAME.
    for (p, t) in KnowledgeFixture.tree(h.hubDir) + KnowledgeFixture.tree(h.answer) + KnowledgeFixture.tree(h.w.state).filter({ JSPath.basename($0.path) == "hub.json" }) {
      #expect(!t.contains("CANARY") && !t.contains("zzsideproj") && !t.contains(HSECRET) && !t.contains("ghp_"), "\(p)")
      #expect(!p.contains("zzsideproj"), "\(p)")
    }
    #expect(!h.logs.all.joined().contains("CANARY") && !h.logs.all.joined().contains(h.hubDir))
    // A second pass changes nothing in either tree.
    let again = await h.run()
    #expect(again.written.isEmpty && again.removed.isEmpty && again.answerWritten.isEmpty && again.answerRemoved.isEmpty, "\(again)")
  }

  @Test("진행 현황: the answer copy's root index links ../work-status.md and ../team/ once knowledge/ holds them") @BotActor
  func workStatusLink() async throws {
    let h = try HubWorld()
    defer { h.remove() }
    _ = await h.run()
    #expect(h.answerFile("INDEX.md")?.contains(WorkStatusText.file) == false && h.answerFile("INDEX.md")?.contains("../team/") == false)
    try FS.writeFile(JSPath.join(h.w.knowledge, WorkStatusText.file), "# 진행 현황\n")
    try FS.mkdirp(JSPath.join(h.w.knowledge, WorkStatusText.teamDir, "Alice"))
    _ = await h.run()
    let index = h.answerFile("INDEX.md") ?? ""
    #expect(index.contains("- ../work-status.md — 진행 현황: 등록한 사람이 무엇을 했고 무엇이 진행 중인지 (PR·Slack에서 자동 정리)\n"))
    #expect(index.contains("- ../team/ — 등록한 사람마다 달별 기록 (<이름>/<YYYY-MM>.md, 진행 현황이 쌓음)\n"))
  }

  @Test("acceptance: the owner's personal note and a PDF stay out of knowledge/ (names and text); a done summary comes and goes with the switch")
  @BotActor
  func acceptance() async throws {
    var h = try HubWorld()
    defer { h.remove() }
    try FS.mkdirp(h.w.knowledge)
    try h.put("work-example-repo/personal-FAKE-note.md", "# 개인 메모\n주말 계획 FAKE-PERSONAL-TEXT\n")
    try h.put("work-example-repo/scan-FAKE.pdf", "%PDF-1.7\n\u{0}\u{1}FAKE-PDF-TEXT")
    try h.doneDoc()
    let r = await h.run(force: false)
    #expect(r.outcome == .ran)
    #expect(h.answerFile(DOC) == DOC_TEXT, "the done summary is in the answer copy after one pass")
    // The owner's own files: listed by name in the owner's folder only, never read, never copied.
    #expect(h.file("work-example-repo/INDEX.md")?.contains("## 직접 넣은 자료\n- personal-FAKE-note.md\n- scan-FAKE.pdf\n") == true)
    for (p, t) in KnowledgeFixture.tree(h.w.knowledge) {
      for needle in ["personal-FAKE-note", "scan-FAKE", "FAKE-PERSONAL-TEXT", "FAKE-PDF-TEXT", "개인 메모"] {
        #expect(!p.contains(needle) && !t.contains(needle), "\(p): \(needle)")
      }
    }
    #expect(h.state["flagged"] == nil && h.state["skipped"] == [:])
    // Off: the answer copy goes at once (no forced run, no clock change), the owner's folder stays.
    let ownerBefore = KnowledgeFixture.tree(h.hubDir)
    h.w.ctx.cfg.hub.enabled = false
    let off = await h.run(force: false)
    #expect(off.outcome == .disabled && off.answerRemoved.contains(DOC))
    #expect(!FS.exists(h.answer) && h.state["answerManifest"] == [:] && h.state["enabled"] == false)
    #expect(KnowledgeFixture.tree(h.hubDir).map(\.path) == ownerBefore.map(\.path))
    // Off with nothing left: no write at all.
    let stateFile = JSPath.join(h.w.state, "hub.json")
    KnowledgeFixture.setMtime(stateFile, try FS.stat(stateFile).mtimeMs - 60_000)
    let stamp = try FS.stat(stateFile).mtimeMs
    #expect(await h.run(force: false).outcome == .disabled)
    #expect(try FS.stat(stateFile).mtimeMs == stamp)
    // Back on: a pass at once.
    h.w.ctx.cfg.hub.enabled = true
    let back = await h.hub().run(secrets: [], force: false)
    #expect(back.outcome == .ran && h.answerFile(DOC) == DOC_TEXT)
  }

  @Test("D's summaries in the answer copy: only done ones named by their meta, re-checked every pass; never the owner's files") @BotActor
  func summaries() async throws {
    let h = try HubWorld(terms: "zzsideproj")
    defer { h.remove() }
    try FS.mkdirp(h.w.knowledge)
    try h.doneDoc()
    // pending (not done), a head whose 자료 id is not the meta's, a file in docs/ with D's head but no meta, a team summary
    try h.doneDoc(id: "20260114-101011-bbbbbb", rel: "work-example-repo/docs/2026-01-14-pending.md", text: DOC_TEXT, status: .pending)
    try h.doneDoc(id: "20260114-101012-cccccc", rel: "work-example-repo/docs/2026-01-14-wrong-id.md", text: DOC_TEXT)
    try h.put("work-example-repo/docs/2026-01-14-by-hand.md", DOC_TEXT)
    let teamText = "# 주간 회의\n- 종류: 회의록 · 날짜: 2026-01-13 · 프로젝트: _team · 자료 id: 20260113-090000-123abc\n\n## 요약\n주간 공유\n"
    try h.doneDoc(id: "20260113-090000-123abc", rel: "_team/docs/2026-01-13-weekly.md", text: teamText, project: "_team")
    let hub = h.hub()
    let r = await hub.run(secrets: [], force: false)
    #expect(h.answerFiles == ["INDEX.md", "_team/docs/2026-01-13-weekly.md", DOC, "work-example-repo/INDEX.md"].sorted(), "\(h.answerFiles)")
    #expect(r.skipped == ["not-summary": 1], "\(r.skipped)")
    // the index line comes from the meta (title, kind, date), the copy is D's text
    #expect(h.answerFile("INDEX.md")?.contains("## 팀 전체\n- 2026-01-14 · 설계 문서 · 캐시 설계 (_team/docs/2026-01-13-weekly.md)\n") == true)
    #expect(h.answerFile("_team/docs/2026-01-13-weekly.md") == teamText)
    // D's files in the owner's folder are never written or removed
    for rel in [DOC, "work-example-repo/docs/2026-01-14-pending.md", "work-example-repo/docs/2026-01-14-by-hand.md"] { #expect(h.exists(rel)) }
    // A summary that now fails the filter drops out (state/docs changed → the next call runs at once)…
    try h.doneDoc(text: DOC_TEXT + "zzsideproj CANARY-LATER-FAKE\n")
    let r2 = await hub.run(secrets: [], force: false)
    #expect(r2.outcome == .ran && r2.answerRemoved == [DOC] && !FS.exists(JSPath.join(h.answer, DOC)))
    // … and one the owner deleted (meta gone) too.
    try h.doneDoc()
    _ = await hub.run(secrets: [], force: false)
    #expect(FS.exists(JSPath.join(h.answer, DOC)))
    FS.rm(DocsInbox.docDir(stateDir: h.w.state, id: DOC_ID), recursive: true)
    FS.rm(JSPath.join(h.hubDir, DOC))
    let r3 = await hub.run(secrets: [], force: false)
    #expect(r3.outcome == .ran && !FS.exists(JSPath.join(h.answer, DOC)))
  }

  @Test("the answer copy is exact: a stray file, a link and a link in place of the folder are removed, never followed") @BotActor
  func answerExact() async throws {
    let h = try HubWorld()
    defer { h.remove() }
    try FS.mkdirp(h.w.knowledge)
    let outside = try TempDataRoot.makeTempDir("slackme-outside-")
    defer { FS.rm(outside, recursive: true) }
    try FS.writeFile(JSPath.join(outside, "keep.md"), "outside")
    _ = await h.run()
    try FS.writeFile(JSPath.join(h.answer, "stray-FAKE.md"), "CANARY-STRAY-FAKE")
    #expect(symlink(outside, JSPath.join(h.answer, "work-example-repo", "link-FAKE")) == 0)
    let r = await h.run()
    #expect(r.answerRemoved.sorted() == ["stray-FAKE.md", "work-example-repo/link-FAKE"])
    #expect(FS.exists(JSPath.join(outside, "keep.md")), "the link's target is untouched")
    // A link where the folder belongs: removed, then the folder is made.
    let answer = h.answer
    for f in h.answerFiles { FS.rm(JSPath.join(answer, f)) }
    FS.rm(JSPath.join(answer, "work-example-repo"), recursive: true)
    _ = rmdir(answer)
    #expect(symlink(outside, answer) == 0)
    let r2 = await h.run()
    #expect(r2.outcome == .ran && HubWorld.tree(outside) == ["keep.md"])
    var st = Darwin.stat()
    #expect(lstat(answer, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && h.answerFiles.contains("INDEX.md"))
  }

  @Test("review M1: a source that resolves outside its project or memory folder is skipped (outside-project)") @BotActor
  func outsideProject() async throws {
    let h = try HubWorld()
    defer { h.remove() }
    let outside = try TempDataRoot.makeTempDir("slackme-outside-")
    defer { FS.rm(outside, recursive: true) }
    try FS.writeFile(JSPath.join(outside, "elsewhere.md"), "# 밖의 계획\nCANARY-OUTSIDE-FAKE\n")
    let root = h.projectRoot()
    try FS.mkdirp(JSPath.join(root, ".omc"))
    #expect(symlink(outside, JSPath.join(root, ".omc", "plans")) == 0, "a linked .omc/plans pointing outside the project")
    try FS.mkdirp(JSPath.join(root, ".omx", "plans"))
    #expect(symlink(JSPath.join(outside, "elsewhere.md"), JSPath.join(root, ".omx", "plans", "linked.md")) == 0)
    try FS.writeFile(JSPath.join(root, ".omx", "plans", "inside.md"), "# 안의 계획\n")
    try FS.mkdirp(JSPath.join(root, "docs"))
    try FS.writeFile(JSPath.join(root, "docs", "memo.md"), "# 프로젝트 기억\n")
    try FS.mkdirp(JSPath.join(root, ".dual-brain"))
    #expect(symlink(JSPath.join(root, "docs", "memo.md"), JSPath.join(root, ".dual-brain", "MEMORY.md")) == 0, "a link inside the project is fine")
    let mem = JSPath.join(h.projectsDir, HubFiles.encode(root), "memory")
    try FS.mkdirp(mem)
    try FS.writeFile(JSPath.join(outside, "note.md"), "---\ntype: project\n---\nCANARY-OUTSIDE-NOTE-FAKE\n")
    #expect(symlink(JSPath.join(outside, "note.md"), JSPath.join(mem, "project_linked.md")) == 0)
    let r = await h.run()
    #expect(r.skipped["outside-project"] == 3, "\(r.skipped)")
    #expect(h.files.contains("work-example-repo/plans/omx-inside.md") && h.files.contains("work-example-repo/dual-brain.md"))
    #expect(!h.files.contains { $0.contains("elsewhere") || $0.contains("linked") })
    for (p, t) in KnowledgeFixture.tree(h.hubDir) + KnowledgeFixture.tree(h.answer) { #expect(!t.contains("CANARY"), "\(p)") }
  }

  @Test("review M2: the owner's folder is never created through a link; the answer copy is still refreshed") @BotActor
  func noLinkOnTheWay() async throws {
    let h = try HubWorld()
    defer { h.remove() }
    try FS.mkdirp(h.w.knowledge)
    let target = try TempDataRoot.makeTempDir("slackme-target-")
    defer { FS.rm(target, recursive: true) }
    let base = JSPath.dirname(h.hubDir)
    let linked = JSPath.join(base, "linked")
    #expect(symlink(target, linked) == 0)
    var cfg = h.w.ctx
    cfg.cfg.hub.dir = JSPath.join(linked, "knowledge")
    let r = await KnowledgeHub(ctx: cfg, projectsDir: h.projectsDir, log: { _ in }, locate: { _, _, _, _ in .ok }).run(secrets: [], force: true)
    #expect(r.outcome == .ran && r.written.isEmpty && r.warnings.contains("지식 폴더를 만들지 못했어요"))
    #expect(HubWorld.tree(target).isEmpty && !FS.exists(JSPath.join(target, "knowledge")))
    #expect(r.answerWritten.contains("INDEX.md") && r.answerWritten.contains("work-example-repo/INDEX.md"))
  }

  @Test("review M3: a private term the source spells decomposed (NFD) is still caught") @BotActor
  func nfc() async throws {
    let term = "비밀계획"
    let h = try HubWorld(terms: term)
    defer { h.remove() }
    let root = h.projectRoot()
    try FS.mkdirp(JSPath.join(root, ".omc", "plans"))
    let nfd = term.decomposedStringWithCanonicalMapping
    #expect(Egress.problem("x \(nfd) y", secrets: [], privateTerms: [term]) == nil, "the raw filter (TS parity) misses the decomposed spelling")
    try FS.writeFile(JSPath.join(root, ".omc", "plans", "p.md"), "# 계획\n\(nfd) CANARY-NFD-FAKE\n")
    try FS.writeFile(JSPath.join(root, ".omc", "notepad.md"), "깨끗한 메모\n")
    let r = await h.run()
    #expect(r.skipped["private-term"] == 1, "\(r.skipped)")
    #expect(!h.files.contains("work-example-repo/plans/omc-p.md") && h.files.contains("work-example-repo/notes/omc-notepad.md"))
  }

  @Test("audience owner: no mirror, no session decisions, no session links; a changed audience runs a pass at once (L3)") @BotActor
  func audienceOwner() async throws {
    var h = try HubWorld()
    defer { h.remove() }
    try h.seed()
    _ = await h.run()
    #expect(h.exists(MIRROR) && h.answerFile("work-example-repo/INDEX.md")?.contains("../../owner-sessions/") == true)
    h.w.ctx.cfg.sessionMemory.audience = .owner
    let hub = h.hub()
    let r = await hub.run(secrets: [], force: false)
    #expect(r.outcome == .ran && r.removed == [MIRROR] && !h.exists("work-example-repo/sessions"))
    let decisions = try #require(h.file("work-example-repo/decisions.md"))
    #expect(!decisions.contains("## 작업 세션 기록에서") && !decisions.contains("2026-01-15"))
    #expect(!(h.file("work-example-repo/INDEX.md") ?? "").contains("## 작업 기록"))
    #expect(!(h.answerFile("work-example-repo/INDEX.md") ?? "").contains("owner-sessions") && !(h.answerFile("INDEX.md") ?? "").contains("owner-sessions"))
    #expect(h.state["audience"] == "owner")
    // Not due now; a different audience in the state (a run under the other setting) brings the next call forward.
    #expect(await hub.run(secrets: [], force: false).outcome == .notDue)
    var st = HubState(json: h.state)
    st.audience = "answer"
    try FS.writeFile(JSPath.join(h.w.state, "hub.json"), JSONWriter.stringify(st.json))
    #expect(await hub.run(secrets: [], force: false).outcome == .ran)
  }

  @Test("labels (L6): only through configured roots — a stale spelling of a configured root counts, a look-alike label does not") @BotActor
  func labels() async throws {
    let h = try HubWorld()  // ~/work/example_repo is NOT configured here
    defer { h.remove() }
    try h.seed()
    _ = await h.run()
    let decisions = try #require(h.file("work-example-repo/decisions.md"))
    #expect(decisions.contains("- (2026-01-10) 캐시 → 매번 조회") && !decisions.contains("배포 → 금요일 금지"))
    #expect(h.answerFile("work-example-repo/INDEX.md")?.contains("프로젝트가 `work-example-repo`인 줄 2개") == true)
  }

  @Test("a project leaving the list: its pass-written files go in both trees; D's docs/ and the owner's files stay") @BotActor
  func delisted() async throws {
    var h = try HubWorld(projects: ["~/work/example-repo", "~/work/second-repo"])
    defer { h.remove() }
    try FS.mkdirp(h.w.knowledge)
    try FS.writeFile(
      JSPath.join(h.w.knowledge, "owner-chat-decisions.md"),
      "- (2026-01-10 · work-example-repo) 캐시 → 매번 조회\n- (2026-01-11 · work-second-repo) 큐 → 재시도 3회\n")
    try FS.mkdirp(JSPath.join(h.projectRoot("second-repo"), ".dual-brain"))
    try FS.writeFile(JSPath.join(h.projectRoot("second-repo"), ".dual-brain", "MEMORY.md"), "# 둘째 기억\n")
    let summary = "# 큐 설계\n- 종류: 설계 문서 · 날짜: 2026-01-12 · 프로젝트: work-second-repo · 자료 id: 20260112-101010-abcdef\n\n## 요약\n재시도 3회\n"
    try h.doneDoc(id: "20260112-101010-abcdef", rel: "work-second-repo/docs/2026-01-12-queue.md", text: summary, project: "work-second-repo")
    try h.put("work-second-repo/my-notes.md", "# 내 메모\n")
    let r1 = await h.run()
    #expect(r1.projects == ["work-example-repo", "work-second-repo"])
    #expect(h.answerFiles.contains("work-second-repo/docs/2026-01-12-queue.md") && h.answerFiles.contains("work-second-repo/dual-brain.md"))
    h.w.ctx.cfg.knowledge.chatDecisions = .init(projects: ["~/work/example-repo"], intervalMin: 30, model: "sonnet")
    let r2 = await h.run()
    #expect(r2.removed.sorted() == ["work-second-repo/INDEX.md", "work-second-repo/decisions.md", "work-second-repo/dual-brain.md"])
    #expect(h.files.filter { jsStartsWith($0, "work-second-repo/") } == ["work-second-repo/docs/2026-01-12-queue.md", "work-second-repo/my-notes.md"])
    #expect(h.file("work-second-repo/docs/2026-01-12-queue.md") == summary && h.file("work-second-repo/my-notes.md") == "# 내 메모\n")
    #expect(!h.answerFiles.contains { jsStartsWith($0, "work-second-repo/") } && !FS.exists(JSPath.join(h.answer, "work-second-repo")))
    #expect((h.file("INDEX.md") ?? "").contains("- work-second-repo/my-notes.md\n"))
  }

  @Test("the owner's files are left alone and listed by name; an edited pass file becomes theirs; never overwritten") @BotActor
  func ownerFiles() async throws {
    let h = try HubWorld()
    defer { h.remove() }
    try FS.mkdirp(h.w.knowledge)
    try FS.writeFile(JSPath.join(h.w.knowledge, "owner-chat-decisions.md"), "- (2026-01-10 · work-example-repo) 캐시 → 매번 조회\n")
    try FS.mkdirp(JSPath.join(h.projectRoot(), ".dual-brain"))
    try FS.writeFile(JSPath.join(h.projectRoot(), ".dual-brain", "MEMORY.md"), "# 기억\n")
    try h.put("work-example-repo/decisions.md", "# 내 결정 메모\n")
    try h.put("work-example-repo/zz.md", "zzsideproj CANARY-HAND-FAKE\n")
    try h.put("top-level.md", "# 팀 메모\n")
    try h.put("work-example-repo/docs/.slackme-hub.9.9.tmp", "D의 파일")
    let before = KnowledgeFixture.tree(h.hubDir)
    let r = await h.run()
    for (p, t) in before { #expect((try? FS.readText(p)) == t, "\(p)") }
    #expect(r.warnings.contains("같은 이름의 파일이 있어 건너뛰었어요: work-example-repo/decisions.md"))
    let index = try #require(h.file("work-example-repo/INDEX.md"))
    #expect(index.contains("## 직접 넣은 자료\n- decisions.md\n- zz.md\n") && !index.contains("## 최근 결정"))
    #expect((h.file("INDEX.md") ?? "").contains("## 직접 넣은 자료\n- top-level.md\n"))
    #expect(h.state["projects"]?["work-example-repo"]?["manual"] == 2)
    // The owner edits a file the pass wrote: theirs from then on; deleted, the pass writes it again.
    try h.put("work-example-repo/dual-brain.md", "# 직접 고친 기억\n")
    let r2 = await h.run()
    #expect(h.file("work-example-repo/dual-brain.md") == "# 직접 고친 기억\n")
    #expect(r2.warnings.contains("직접 고친 파일은 그대로 두고 더 이상 갱신하지 않아요: work-example-repo/dual-brain.md"))
    FS.rm(JSPath.join(h.hubDir, "work-example-repo/dual-brain.md"))
    #expect((await h.run()).written.contains("work-example-repo/dual-brain.md"))
  }

  @Test("refused location: nothing written, the answer copy goes at once on an undue call; usable again → a pass at once") @BotActor
  func refused() async throws {
    let h = try HubWorld()
    defer { h.remove() }
    try h.seed()
    let hub = h.hub()
    #expect(await hub.run(secrets: [], force: false).outcome == .ran)
    #expect(await hub.run(secrets: [], force: false).outcome == .notDue)
    #expect(FS.exists(JSPath.join(h.answer, DOC)))
    h.verdict.value = .refuse("폴더 위치를 쓸 수 없어요 (FAKE)")
    let r = await hub.run(secrets: [], force: false)
    #expect(r.outcome == .refused && r.answerRemoved.contains(DOC) && !FS.exists(h.answer))
    #expect(h.state["location"]?["verdict"] == "refuse" && h.state["warnings"] == ["폴더 위치를 쓸 수 없어요 (FAKE)"] && h.state["answerManifest"] == [:])
    #expect(h.files.contains(DOC), "the owner's folder is left as it is")
    h.verdict.value = .ok
    let back = await hub.run(secrets: [], force: false)
    #expect(back.outcome == .ran && FS.exists(JSPath.join(h.answer, DOC)))
    // The real check (the seam init): a folder inside the bot's data root is refused, nothing is created.
    var inside = h.w.ctx
    inside.cfg.hub.dir = JSPath.join(h.w.paths.dataRoot, "hub")
    let real = await KnowledgeHub(ctx: inside, projectsDir: h.projectsDir).run(secrets: [], force: true)
    #expect(real.outcome == .refused && !FS.exists(JSPath.join(h.w.paths.dataRoot, "hub")) && !FS.exists(h.answer))
    // A cloud-synced folder: usable, with the caution shown.
    h.verdict.value = .warn("클라우드에 동기화되는 폴더예요 (FAKE)")
    let warn = await h.run()
    #expect(warn.outcome == .ran && warn.warnings.contains("클라우드에 동기화되는 폴더예요 (FAKE)") && h.state["location"]?["verdict"] == "warn")
  }

  @Test("cadence: off with nothing to clean writes nothing; not due within intervalMin; state/docs changes bring it forward; lock → busy")
  @BotActor
  func cadence() async throws {
    let off = try HubWorld { $0.hub.enabled = false }
    defer { off.remove() }
    #expect(await off.run(force: false).outcome == .disabled)
    #expect(!FS.exists(JSPath.join(off.w.state, "hub.json")) && !FS.exists(off.hubDir) && !FS.exists(off.answer))

    let h = try HubWorld()
    defer { h.remove() }
    let hub = h.hub()
    #expect(await hub.run(secrets: [], force: false).outcome == .ran)
    // A listed project with no sources still gets its INDEX.md in both trees.
    #expect(h.files == ["INDEX.md", "work-example-repo/INDEX.md"] && h.answerFiles == ["INDEX.md", "work-example-repo/INDEX.md"])
    #expect(await hub.run(secrets: [], force: false).outcome == .notDue)
    try h.doneDoc()
    #expect(await hub.run(secrets: [], force: false).outcome == .ran, "a new done summary runs a pass at once")
    #expect(await hub.run(secrets: [], force: false).outcome == .notDue)
    h.w.clock.advance(31 * 60_000)
    await hub.maybeRun(secrets: [])
    #expect(h.state["lastRunAt"] == .number(Double(HT0 + 31 * 60_000)))
    let fd = open(JSPath.join(h.w.state, "hub.lock"), O_RDWR | O_CREAT, 0o600)
    defer { close(fd) }
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(await hub.run(secrets: [], force: true).outcome == .busy)
    flock(fd, LOCK_UN)
    #expect(await hub.run(secrets: [], force: true).outcome == .ran)
  }

  @Test("hub.dir moved: the pass writes to the new place, leaves the old folder as it was; moving back finds it owned") @BotActor
  func moved() async throws {
    var h = try HubWorld()
    defer { h.remove() }
    try h.seed()
    _ = await h.run()
    let oldDir = h.hubDir
    let oldTree = KnowledgeFixture.tree(oldDir)
    let newDir = JSPath.join(JSPath.dirname(oldDir), "moved")
    h.w.ctx.cfg.hub.dir = newDir
    let r = await h.run()
    #expect(r.root == newDir && FS.exists(JSPath.join(newDir, "work-example-repo", "decisions.md")))
    for (p, t) in oldTree { #expect((try? FS.readText(p)) == t) }
    #expect(h.state["dir"]?.stringValue == newDir && h.state["previousDirs"] == .array([.string(oldDir)]))
    h.w.ctx.cfg.hub.dir = oldDir
    let back = await h.run()
    #expect(back.written.isEmpty && back.warnings.isEmpty, "\(back)")
  }

  @Test("a killed pass leaves nothing that later looks like the owner's (claims are saved before files are written)") @BotActor
  func killedPass() async throws {
    let h = try HubWorld()
    defer { h.remove() }
    try h.seed()
    _ = await h.run()
    var st = HubState(json: h.state)
    var m = st.manifest(h.hubDir)
    let rel = "work-example-repo/decisions.md"
    let cur = try #require(m[rel])
    m[rel] = HubState.Entry(sha: sha256Hex("never written"), source: cur.source, prev: cur.sha)
    try h.put("work-example-repo/.slackme-hub.1.2.tmp", "partial")
    st.setManifest(h.hubDir, m)
    try FS.writeFile(JSPath.join(h.w.state, "hub.json"), JSONWriter.stringify(st.json))
    let r = await h.run()
    #expect(r.warnings.isEmpty, "\(r)")
    #expect(h.state["manifests"]?[h.hubDir]?[rel]?["sha"]?.stringValue == cur.sha && h.state["manifests"]?[h.hubDir]?[rel]?["prev"] == nil)
    #expect(!h.exists("work-example-repo/.slackme-hub.1.2.tmp"))
  }

  @Test("review L4: numbers in a hand-edited hub.json never trap") @BotActor
  func numbers() async throws {
    let h = try HubWorld()
    defer { h.remove() }
    try FS.writeFile(
      JSPath.join(h.w.state, "hub.json"),
      #"{"v":1,"lastRunAt":1e999,"skipped":{"x":1e300,"y":-3,"z":"7"},"projects":{"p":{"decisions":1e300,"sessions":-1e300}},"answer":{"teamDocs":1e999,"projects":{"p":{"docs":1e308}}}}"#
    )
    let st = HubState(json: h.state)
    #expect(st.lastRunAt == 0 && st.skipped.map(\.value) == [0, 0, 0] && st.projects.first?.value.decisions == 0 && st.answerTeamDocs == 0)
    #expect(await h.run(force: false).outcome == .ran)
  }
}

@Suite("knowledge folder: CLI", .serialized)
struct HubCommandTests {
  final class Out: @unchecked Sendable {
    private let lock = NSLock()
    private var o: [String] = []
    private var e: [String] = []
    func out(_ s: String) { lock.withLock { o.append(s) } }
    func err(_ s: String) { lock.withLock { e.append(s) } }
    var stdout: String { lock.withLock { o.joined(separator: "\n") } }
    var stderr: String { lock.withLock { e.joined(separator: "\n") } }
  }

  @Test("hub status around a pass, the usage (run is gone); through BotKnowledge the real location check refuses a temp folder") @BotActor
  func cli() async throws {
    let h = try HubWorld(missing: ["~/work/example_repo"])
    defer { h.remove() }
    try h.seed()
    var o = Out()
    #expect(KnowledgeCommands.hub(h.hub(), args: ["status"], out: o.out, err: o.err) == 0)
    #expect(jsStartsWith(o.stdout, "enabled=true · dir=\(h.hubDir) · 위치=ok · collect=memory,dualBrain,plans,notes,recaps\nlastRunAt=- · projects=0 · files=0\n"))
    let r = await h.hub().run(secrets: [HSECRET], force: true)
    #expect(r.outcome == .ran && r.projects.count == 1 && r.written.count == 11 && r.removed.isEmpty && r.answerWritten.count == 9 && r.answerRemoved.isEmpty)
    #expect(r.skipped == ["known-secret": 1, "not-project": 1, "private-term": 4, "token-pattern": 1])
    o = Out()
    #expect(KnowledgeCommands.hub(h.hub(), args: ["status"], out: o.out, err: o.err) == 0)
    #expect(o.stdout.contains("\nlastRunAt=2026-01-15T03:04:05.678Z · projects=1 · files=11\n- work-example-repo: 결정 3 · 작업 기록 1 · 자료 1 · 메모 1 · dual-brain 1 · 계획 2 · 노트 2 · 직접 넣은 자료 0 · 최근 활동 2026-01-15\n"))
    #expect(o.stdout.contains("\nanswer=\(h.answer) · files=9 · 자료 1 · 메모 1 · 계획 2 · 이어가기 3\n"))
    #expect(o.stdout.contains("skipped=known-secret 1, not-project 1, private-term 4, token-pattern 1") && !o.stdout.contains("CANARY"))
    o = Out()
    #expect(KnowledgeCommands.hub(h.hub(), args: [], out: o.out, err: o.err) == 1)
    #expect(o.stderr == KnowledgeCommands.hubUsage)
    o = Out()
    #expect(KnowledgeCommands.hub(h.hub(), args: ["run"], out: o.out, err: o.err) == 1 && o.stderr == "사용법: hub status")
    let k = BotKnowledge(ctx: h.w.ctx, text: h.w.llm, projectsDir: h.projectsDir)
    let refused = await k.hub.run(secrets: [], force: true)
    #expect(refused.outcome == .refused && refused.location != nil)
    #expect(!FS.exists(h.answer), "refused: the answer copy went with it")
    o = Out()
    #expect(KnowledgeCommands.hub(k, args: ["status"], out: o.out, err: o.err) == 0)
    #expect(o.stdout.contains(" · 위치=refuse ("))
    var off = h.w.ctx
    off.cfg.hub.enabled = false
    #expect(await KnowledgeHub(ctx: off, projectsDir: h.projectsDir).run(secrets: [], force: true).outcome == .disabled)
  }
}
