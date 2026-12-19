// Agent H (private/knowledge-hub): the knowledge folder's pure parts — label matching (review L6), the record formats it
// reads, the generated indexes of both trees, and the state file's round trip.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

@Suite("knowledge folder: formats")
struct HubFilesTests {
  @Test("labels (L6): only configured roots map, by their encoded path; session records by the root that holds their cwd")
  func labels() {
    #expect(HubFiles.encode("/Users/x/work/a.b_c") == "-Users-x-work-a-b-c")
    var cfg = Config.defaults
    cfg.knowledge.chatDecisions = .init(
      projects: ["~/work/example-node-v1.18.0", "~/work/example-node-v1_18_0", "~/work/example-repo", "~/work/gone"], intervalMin: 30,
      model: "sonnet")
    let existing = HubProjects.list(cfg, home: "/Users/x") { !$0.hasSuffix("/gone") && !$0.hasSuffix("v1_18_0") }
    let configured = HubProjects.list(cfg, home: "/Users/x") { _ in true }
    #expect(configured.map(\.label) == ["work-example-node-v1.18.0", "work-example-node-v1_18_0", "work-example-repo", "work-gone"])
    let live = HubFiles.projects(existing)
    #expect(live.map(\.label) == ["work-example-node-v1.18.0", "work-example-repo"])
    // Two existing roots with one encoded folder keep the first.
    #expect(HubFiles.projects(configured.filter { $0.label != "work-gone" }).map(\.label) == ["work-example-node-v1.18.0", "work-example-repo"])
    let l = HubFiles.Labels(live: live, configured: configured)
    #expect(l.live(label: "work-example-repo") == "work-example-repo")
    #expect(l.live(label: "work-example-node-v1_18_0") == "work-example-node-v1.18.0", "a configured stale spelling of a live root")
    #expect(l.live(label: "work-example-node-v1-18-0") == nil, "a look-alike that no configured root has")
    #expect(l.live(label: "work-gone") == nil && l.live(label: "work-zzother") == nil)
    #expect(l.live(cwd: "/Users/x/work/example-repo/sub") == "work-example-repo")
    #expect(l.live(cwd: "/Users/x/work/example-node-v1_18_0") == "work-example-node-v1.18.0")
    #expect(l.live(cwd: "/Users/x/work/example-repo-other") == nil && l.live(cwd: "relative/x") == nil)
    for bad in ["", ".", "..", "_team", "a/b", ".slackme-hub.x"] { #expect(!HubFiles.usableLabel(bad), "\(bad)") }
    #expect(HubFiles.usableLabel("work-example-repo") && HubFiles.usableLabel("example-node-v1.18.0"))
  }

  @Test("chat-decision lines, D's summary head (with its 자료 id), memory note front matter, headings")
  func parsers() {
    #expect(HubFiles.chatDecision("- (2026-01-10 · work-example-repo) 캐시 → 매번 조회 — 정합성")! == ("2026-01-10", "work-example-repo", "캐시 → 매번 조회 — 정합성"))
    #expect(HubFiles.chatDecision("# 제목") == nil && HubFiles.chatDecision("- (2026-01-10 · x) 화살표 없음") == nil)
    #expect(HubFiles.decisionLine(day: "2026-01-10", text: "캐시\n→ 조회", session: "sessions/2026-01/x.md") == "- (2026-01-10) 캐시 → 조회 (sessions/2026-01/x.md)")
    let head = HubFiles.docHead("# 캐시 설계\n- 종류: 설계 문서 · 날짜: 2026-01-14 · 프로젝트: work-example-repo · 자료 id: 20260114-101010-abcdef\n\n## 요약")
    #expect(head == HubFiles.DocHead(title: "캐시 설계", kind: "설계 문서", date: "2026-01-14", id: "20260114-101010-abcdef"))
    #expect(HubFiles.docLine(head!, path: "docs/x.md") == "- 2026-01-14 · 설계 문서 · 캐시 설계 (docs/x.md)")
    #expect(HubFiles.docHead("# 캐시 설계\n- 종류: 설계 문서 · 날짜: 2026-01-14\n")?.id == nil)
    #expect(HubFiles.docHead("# 회의 메모\n다음 주 배포\n") == nil && HubFiles.docHead("메모만") == nil)
    let meta = HubFiles.noteMeta("---\nname: 캐시 결정\ndescription: 캐시는\n  매번 조회\ntype: project\n---\nname: 본문\n")
    #expect(meta.name == "캐시 결정" && meta.description == "캐시는")
    #expect(HubFiles.noteMeta("본문만").name == nil)
    #expect(HubFiles.heading("앞줄\n# 제목  하나\n본문") == "제목 하나" && HubFiles.heading("본문") == nil)
  }

  @Test("indexes: capped sections, the owner's project line; the answer copy's indexes have no place for the owner's files")
  func indexes() {
    var s = HubFiles.ProjectSections()
    s.decisions = (0..<30).map { "- (2026-01-\(jsPadStart(String($0 % 28 + 1), 2, "0"))) 결정 \($0) → 예" }
    let index = HubFiles.projectIndex(label: "work-example-repo", s)
    #expect(jsStartsWith(index, "# work-example-repo — 지식 폴더\n"))
    #expect(index.contains("- (2026-01-25) 결정 24 → 예\n- … 외 5개\n") && !index.contains("결정 25 →"))
    var c = HubState.Counts()
    c.decisions = 2
    c.notes = 1
    c.lastActivity = "2026-01-15"
    #expect(HubFiles.projectLine(label: "work-x", c) == "- work-x/INDEX.md — 결정 2 · 작업 기록 0 · 자료 0 · 메모 0 · 계획 0 · 이어가기 1 · 최근 활동 2026-01-15")
    let root = HubFiles.rootIndex(projects: [], team: [], manual: [])
    #expect(root.contains("## 프로젝트\n- (아직 없어요)\n") && root.contains("## 찾는 법") && !root.contains("## 팀 전체") && !root.contains("## 직접 넣은 자료"))
    var a = HubFiles.AnswerSections()
    a.decisions = ["- ../../owner-chat-decisions.md — 줄 머리의 프로젝트가 `work-x`인 줄 1개"]
    let answer = HubFiles.answerProjectIndex(label: "work-x", a)
    #expect(jsStartsWith(answer, "# work-x — 프로젝트 지식 (봇이 정리한 것)\n") && answer.contains("\n## 결정\n- ../../owner-chat-decisions.md"))
    #expect(!answer.contains("직접 넣은 자료"))
    var ac = HubState.AnswerCounts()
    ac.docs = 2
    ac.dualBrain = 1
    #expect(HubFiles.answerProjectLine(label: "work-x", ac) == "- work-x/INDEX.md — 자료 2 · 메모 0 · 계획 0 · 이어가기 1")
    let answerRoot = HubFiles.answerRootIndex(projects: [], team: [], links: ["- ../decisions.md — Slack 채널에서 정리한 결정 기록"])
    #expect(answerRoot.contains("## 팀 전체\n- ../decisions.md") && !answerRoot.contains("직접 넣은 자료"))
  }

  @Test("state/hub.json round-trips (both manifests, the answer copy's counts), keeps unknown keys, drops an emptied manifest")
  func state() throws {
    var st = HubState()
    st.lastRunAt = 5
    st.enabled = true
    st.audience = "answer"
    st.docsMark = "FAKEMARK"
    st.dir = "/FAKE/hub"
    st.verdict = "warn"
    st.message = "클라우드 (FAKE)"
    var c = HubState.Counts()
    c.decisions = 1
    st.projects = [("work-x", c)]
    var ac = HubState.AnswerCounts()
    ac.plans = 2
    st.answerProjects = [("work-x", ac)]
    st.answerTeamDocs = 1
    st.answerDir = "/FAKE/data/workspace/knowledge/hub"
    st.skipped = [("private-term", 2)]
    st.warnings = ["경고 FAKE"]
    st.setManifest("/FAKE/hub", ["b.md": .init(sha: "2", source: "index"), "a.md": .init(sha: "1", source: "decisions", prev: "0")])
    st.setAnswerFiles(["INDEX.md": .init(sha: "3", source: "index")])
    var json = st.json
    if case var .object(o) = json {
      o["future"] = "kept"
      json = .object(o)
    }
    let back = HubState(json: try JSONParser.parse(JSONWriter.stringify(json)))
    #expect(back == HubState(json: json))
    #expect(back.manifest("/FAKE/hub")["a.md"] == .init(sha: "1", source: "decisions", prev: "0"))
    #expect(back.answerFiles["INDEX.md"] == .init(sha: "3", source: "index") && back.answerProjects.first?.value.plans == 2)
    #expect(back.json["future"] == "kept" && back.json["location"] == ["verdict": "warn", "message": "클라우드 (FAKE)"])
    #expect(back.json["answer"]?["files"] == 1 && back.json["answer"]?["teamDocs"] == 1 && back.json["flagged"] == nil)
    #expect(back.json["manifests"]?["/FAKE/hub"]?.objectValue?.keys == ["a.md", "b.md"])
    var cleared = back
    cleared.setManifest("/FAKE/hub", [:])
    #expect(cleared.json["manifests"] == [:])
  }
}
