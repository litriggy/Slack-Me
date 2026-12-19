// The knowledge folder's pure parts (private/knowledge-hub/PLAN.md §3.1, §10): which folder a record belongs to, the
// head of D's summaries, and the generated formats of both trees — the owner's folder (Claude Code, the SessionStart
// pointer) and the bot-owned answer copy knowledge/hub/ (the only part Slack answers read). Every line built here is
// checked by the caller's egress filter before it is written.
import Foundation
import SlackMeKit

public enum HubFiles {
  // MARK: projects and labels

  private static let nonAlnum = JSRegex("[^A-Za-z0-9]", "g")

  /// Claude Code's name for a folder: every character but A–Z a–z 0–9 → "-" (SessionMemory.mayHold's rule).
  public static func encode(_ s: String) -> String { nonAlnum.replace(s, with: "-") }

  /// A label that can name a folder right under the root (not "", ".", "..", the team folder, nothing with "/").
  public static func usableLabel(_ l: String) -> Bool {
    !l.isEmpty && l != "." && l != ".." && l != HubLayout.teamLabel && !l.contains("/") && !l.contains("\u{0}")
      && !jsStartsWith(l, ".slackme-hub.") && jsLength(l) <= 200
  }

  /// The folder's projects: HubProjects.list without the roots whose Claude Code folder name (`encode(root)`) an earlier
  /// root already has (they share the earlier one's folder).
  public static func projects(_ list: [HubProjects.Project]) -> [HubProjects.Project] {
    var out: [HubProjects.Project] = []
    for p in list where !out.contains(where: { encode($0.root) == encode(p.root) }) { out.append(p) }
    return out
  }

  /// Which live project folder a record belongs to — matched only through the configured roots (review L6): a label
  /// counts when it is the label of a configured root (existing or not) whose encoded path is a live root's encoded
  /// path; a session record by its cwd, under the longest configured root that contains it. Anything else: no folder.
  public struct Labels: Sendable {
    /// Configured label → live label.
    let byLabel: [String: String]
    /// Configured roots (absolute), longest first, with their live label.
    let roots: [(root: String, live: String)]

    /// `live`: the folder's projects; `configured`: every configured root, existing or not (HubProjects.list with an
    /// `exists` that accepts all).
    public init(live: [HubProjects.Project], configured: [HubProjects.Project]) {
      var m: [String: String] = [:]
      var r: [(String, String)] = []
      for c in configured {
        guard let p = live.first(where: { encode($0.root) == encode(c.root) }) else { continue }
        if m[c.label] == nil { m[c.label] = p.label }
        r.append((c.root, p.label))
      }
      for p in live { m[p.label] = p.label }
      byLabel = m
      roots = r.sorted { jsLength($0.0) > jsLength($1.0) }.map { (root: $0.0, live: $0.1) }
    }

    public func live(label: String) -> String? { byLabel[label] }

    public func live(cwd: String) -> String? {
      guard JSPath.isAbsolute(cwd) else { return nil }
      return roots.first { Knowledge.isUnder(cwd, $0.root) }?.live
    }
  }

  // MARK: decisions

  /// One line of owner-chat-decisions.md: "- (YYYY-MM-DD · <label>) <topic> → <decision>…" (ChatDecisionText.line).
  private static let chatLine = JSRegex(#"^- \((\d{4}-\d{2}-\d{2}) · ([^)]+)\) (.+→.+)$"#)

  /// A chat-decision line's day, label and text, nil for anything else (headers, blank lines, other formats).
  public static func chatDecision(_ line: String) -> (day: String, label: String, text: String)? {
    guard let m = chatLine.exec(jsTrim(line)), let day = m[1], let label = m[2], let text = m[3] else { return nil }
    return (day, jsTrim(label), text)
  }

  /// "- (YYYY-MM-DD) <topic> → <decision> — <why>", plus " (<session file>)" for a session record's decision.
  public static func decisionLine(day: String, text: String, session: String? = nil) -> String {
    "- (\(day)) \(Knowledge.collapse(text))" + (session.map { " (\($0))" } ?? "")
  }

  /// <label>/decisions.md of the owner's folder: chat decisions, then those of session records (each newest first;
  /// lines already filtered).
  public static func decisionsFile(label: String, chat: [String], sessions: [String]) -> String {
    var out = [
      "# \(label) — 결정 기록",
      "Claude Code 대화와 작업 세션 기록에서 자동으로 모은 이 프로젝트의 결정이에요 (최신순). 날짜가 있는 기록이라 코드·PR과 다르면 최신 쪽이 맞아요.",
    ]
    if !chat.isEmpty { out += ["", "## 대화에서 정한 것"] + chat }
    if !sessions.isEmpty { out += ["", "## 작업 세션 기록에서"] + sessions }
    return out.joined(separator: "\n") + "\n"
  }

  // MARK: copies

  /// What a plan copy starts with (plans are proposals, not decisions).
  public static func planHeader(source: String) -> String { "> 계획 문서 (결정이 아닐 수 있음) · 원본: \(source)\n\n" }

  /// What the .dual-brain/MEMORY.md copy starts with.
  public static let dualBrainHeader =
    "<!-- 작업 프로젝트의 .dual-brain/MEMORY.md 사본이에요 (자동 정리). 날짜가 있는 기록이라 코드·PR과 다르면 최신 쪽이 맞아요. -->\n"

  /// The first "# " heading of a Markdown text (whitespace collapsed, 120 units at most), nil when none. Only ever
  /// called on vetted sources, never on a file the owner put in the folder.
  public static func heading(_ text: String) -> String? {
    for l in Knowledge.slice(jsSplit(text, "\n"), 0, 40) {
      let t = jsTrim(l)
      if jsStartsWith(t, "# ") {
        let h = jsTrim(jsSlice(t, 2))
        return h.isEmpty ? nil : jsSlice(Knowledge.collapse(h), 0, 120)
      }
    }
    return nil
  }

  /// A Claude Code memory note's front matter `name:` and `description:` (between the first two "---" lines).
  public static func noteMeta(_ text: String) -> (name: String?, description: String?) {
    let lines = jsSplit(text, "\n").map(jsTrim)
    guard lines.first == "---" else { return (nil, nil) }
    var name: String?
    var description: String?
    for l in lines.dropFirst() {
      if l == "---" { break }
      if jsStartsWith(l, "name:") { name = jsTrim(jsSlice(l, 5)) }
      if jsStartsWith(l, "description:") { description = jsTrim(jsSlice(l, 12)) }
    }
    func clean(_ s: String?) -> String? {
      guard let s, !s.isEmpty else { return nil }
      return jsSlice(Knowledge.collapse(s), 0, 160)
    }
    return (clean(name), clean(description))
  }

  // MARK: documents (agent D's summaries)

  /// The head of D's summary file: "# <title>", then "- 종류: <kind> · 날짜: <date> · 프로젝트: <project> · 자료 id: <id>".
  public struct DocHead: Sendable, Equatable {
    public var title: String
    public var kind: String?
    public var date: String?
    public var id: String?
    public init(title: String, kind: String? = nil, date: String? = nil, id: String? = nil) {
      self.title = title
      self.kind = kind
      self.date = date
      self.id = id
    }
  }

  /// D's summary head, nil when the text does not start like one.
  public static func docHead(_ text: String) -> DocHead? {
    let lines = Knowledge.slice(jsSplit(text, "\n"), 0, 2).map(jsTrim)
    guard lines.count == 2, jsStartsWith(lines[0], "# "), jsStartsWith(lines[1], "- 종류: ") else { return nil }
    var head = DocHead(title: jsSlice(Knowledge.collapse(jsTrim(jsSlice(lines[0], 2))), 0, 160))
    for part in jsSplit(jsSlice(lines[1], 2), " · ") {
      let p = jsTrim(part)
      if jsStartsWith(p, "종류: ") { head.kind = jsTrim(jsSlice(p, 4)) }
      if jsStartsWith(p, "날짜: ") { head.date = jsTrim(jsSlice(p, 4)) }
      if jsStartsWith(p, "자료 id: ") { head.id = jsTrim(jsSlice(p, 7)) }
    }
    return head.title.isEmpty ? nil : head
  }

  /// One document line of an index: "- YYYY-MM-DD · <kind> · <title> (<path>)".
  public static func docLine(_ h: DocHead, path: String) -> String {
    "- " + ([h.date, h.kind, h.title].compactMap { $0.flatMap { $0.isEmpty ? nil : $0 } }.joined(separator: " · ")) + " (\(path))"
  }

  // MARK: the owner's folder indexes

  /// "## <title>" with at most `cap` lines, then "- … 외 N개"; nothing when there are none.
  static func section(_ title: String, _ lines: [String], cap: Int) -> [String] {
    guard !lines.isEmpty else { return [] }
    var out = ["", "## \(title)"] + lines.prefix(cap)
    if lines.count > cap { out.append("- … 외 \(lines.count - cap)개") }
    return out
  }

  /// What a project's INDEX.md in the owner's folder lists (each line already filtered), newest first where dated.
  public struct ProjectSections: Sendable, Equatable {
    public var decisions: [String] = []
    public var sessions: [String] = []
    public var docs: [String] = []
    public var memory: [String] = []
    public var continuity: [String] = []
    public var plans: [String] = []
    /// Files the owner put there, by name only (never read).
    public var manual: [String] = []
    public init() {}
  }

  /// <label>/INDEX.md of the owner's folder (under ~200 lines: each section is capped).
  public static func projectIndex(label: String, _ s: ProjectSections) -> String {
    var out = [
      "# \(label) — 지식 폴더",
      "이 작업 프로젝트의 결정·작업 기록·설계 문서·회의록 요약·이어가기 메모를 자동으로 모은 곳이에요. 날짜가 있는 기록이라 코드·PR과 다르면 최신 쪽이 맞아요.",
      "찾는 법: 아래 파일을 읽거나 이 폴더를 Grep으로 검색해요. 팀 전체와 다른 프로젝트는 ../INDEX.md 에 있어요.",
    ]
    out += section("최근 결정 (decisions.md)", s.decisions, cap: 25)
    out += section("작업 기록 (sessions/)", s.sessions, cap: 35)
    out += section("설계 문서·회의록 요약 (docs/)", s.docs, cap: 35)
    out += section("Claude 메모 (memory/)", s.memory, cap: 25)
    out += section("이어가기 메모", s.continuity, cap: 10)
    out += section("계획 문서 (plans/, 결정이 아닐 수 있음)", s.plans, cap: 20)
    out += section("직접 넣은 자료", s.manual, cap: 25)
    return out.joined(separator: "\n") + "\n"
  }

  /// One project line of the owner's root index: "- <label>/INDEX.md — 결정 N · … · 최근 활동 YYYY-MM-DD".
  public static func projectLine(label: String, _ c: HubState.Counts) -> String {
    var parts = ["결정 \(c.decisions)", "작업 기록 \(c.sessions)", "자료 \(c.docs)", "메모 \(c.memory)", "계획 \(c.plans)"]
    if c.dualBrain + c.notes > 0 { parts.append("이어가기 \(c.dualBrain + c.notes)") }
    if c.manual > 0 { parts.append("직접 넣은 자료 \(c.manual)") }
    if let d = c.lastActivity { parts.append("최근 활동 \(d)") }
    return "- \(label)/\(HubLayout.index) — " + parts.joined(separator: " · ")
  }

  /// The owner's root INDEX.md: every project, the team folder, how to search, files the owner put there (names).
  public static func rootIndex(projects: [String], team: [String], manual: [String]) -> String {
    var out = [
      "# 지식 폴더",
      "업무 프로젝트마다 결정·작업 기록·설계 문서·회의록 요약·이어가기 메모를 자동으로 모은 폴더예요. 날짜가 있는 기록이라 코드·PR과 다르면 최신 쪽이 맞아요.",
      "",
      "## 프로젝트",
    ]
    out += projects.isEmpty ? ["- (아직 없어요)"] : projects
    out += section("팀 전체 (\(HubLayout.teamLabel)/)", team, cap: 40)
    out += [
      "",
      "## 찾는 법",
      "- 프로젝트를 알면 그 폴더의 \(HubLayout.index)부터 읽어요.",
      "- 낱말로 찾을 때는 이 폴더 전체를 Grep으로 검색해요: 결정은 decisions.md, 작업 기록은 sessions/, 설계 문서·회의록 요약은 docs/, Claude 메모는 memory/.",
      "- plans/ 는 계획 문서라 결정이 아닐 수 있어요.",
    ]
    out += section("직접 넣은 자료", manual, cap: 40)
    return out.joined(separator: "\n") + "\n"
  }

  // MARK: the answer copy (knowledge/hub/)

  /// What a project's INDEX.md in the answer copy lists. There is no field for anything the owner put in their folder:
  /// the answer copy never names it. Links into knowledge/ are paths only (their text lives there, once).
  public struct AnswerSections: Sendable, Equatable {
    public var decisions: [String] = []
    public var sessions: [String] = []
    public var docs: [String] = []
    public var memory: [String] = []
    public var continuity: [String] = []
    public var plans: [String] = []
    public init() {}
  }

  /// knowledge/hub/<label>/INDEX.md.
  public static func answerProjectIndex(label: String, _ s: AnswerSections) -> String {
    var out = [
      "# \(label) — 프로젝트 지식 (봇이 정리한 것)",
      "이 작업 프로젝트의 설계 문서·회의록 요약, Claude 메모, 이어가기 메모, 계획 문서를 걸러서 모은 사본이에요. 결정과 작업 기록은 knowledge/ 의 원래 파일에 있어요 (아래 링크). 날짜가 있는 기록이라 코드·PR과 다르면 최신 쪽이 맞아요.",
      "찾는 법: 아래 파일을 읽거나 knowledge/ 를 Grep으로 검색해요. 팀 전체와 다른 프로젝트는 ../INDEX.md 에 있어요.",
    ]
    out += section("결정", s.decisions, cap: 5)
    out += section("작업 기록", s.sessions, cap: 30)
    out += section("설계 문서·회의록 요약 (docs/)", s.docs, cap: 40)
    out += section("Claude 메모 (memory/)", s.memory, cap: 30)
    out += section("이어가기 메모", s.continuity, cap: 10)
    out += section("계획 문서 (plans/, 결정이 아닐 수 있음)", s.plans, cap: 25)
    return out.joined(separator: "\n") + "\n"
  }

  /// One project line of the answer copy's root index.
  public static func answerProjectLine(label: String, _ c: HubState.AnswerCounts) -> String {
    "- \(label)/\(HubLayout.index) — 자료 \(c.docs) · 메모 \(c.memory) · 계획 \(c.plans) · 이어가기 \(c.dualBrain + c.notes)"
  }

  /// knowledge/hub/INDEX.md: every project, the team's summaries, the links into knowledge/, how to search.
  public static func answerRootIndex(projects: [String], team: [String], links: [String]) -> String {
    var out = [
      "# 프로젝트별 지식 (봇이 정리한 것)",
      "업무 프로젝트마다 설계 문서·회의록 요약, Claude 메모, 이어가기 메모, 계획 문서를 걸러서 모은 사본이에요. 결정과 작업 기록은 knowledge/ 의 원래 파일에 있어요. 날짜가 있는 기록이라 코드·PR과 다르면 최신 쪽이 맞아요.",
      "",
      "## 프로젝트",
    ]
    out += projects.isEmpty ? ["- (아직 없어요)"] : projects
    out += section("팀 전체", team + links, cap: 50)
    out += [
      "",
      "## 찾는 법",
      "- 프로젝트를 알면 그 폴더의 \(HubLayout.index)부터 읽어요.",
      "- 낱말로 찾을 때는 knowledge/ 전체를 Grep으로 검색해요.",
      "- plans/ 는 계획 문서라 결정이 아닐 수 있어요.",
    ]
    return out.joined(separator: "\n") + "\n"
  }
}
