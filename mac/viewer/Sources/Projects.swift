// 설정 › 프로젝트: the work projects (the config's `projects`; Config.Project in the bot). Each has a name, the configured
// repos and Slack channels that are its own (진행 현황 groups by them), the folders it is worked on in (Claude Code
// sessions there: decisions, session records, the knowledge folder) and its members ("이름: 별칭, 별칭": 진행 현황's people,
// and the commit authors of history/<repo>/commits.md, matched whole). The whole list is ONE field (`projects`, risky for
// the save tool: 비공개 자료), edited by the cards below and saved like any other; the confirm names what each project
// gains and loses. The older knowledge.teamAuthors and knowledge.chatDecisions.projects are still read by the bot; the
// form no longer edits them, and says so while they hold anything.
// Hooks elsewhere are one line each: the settings sections and the page (Settings.swift), the confirm and the pre-save
// check, the work folders the knowledge folder is checked against (HubSettings.swift, Presets.swift), the selftest.

import AppKit
import SwiftUI

// MARK: - The rules (pure, --selftest)

/// One project as the config keeps it (projects[i]).
struct WorkProject: Equatable {
  var name: String
  var dirs: [String] = []
  var repos: [String] = []
  var channels: [String] = []
  var members: [String] = []

  /// The config's list as the bot reads it (an entry without a name is not one).
  static func list(_ v: Any?) -> [WorkProject] {
    (v as? [Any] ?? []).compactMap { x in
      guard let o = x as? [String: Any], let name = o["name"] as? String else { return nil }
      func strings(_ k: String) -> [String] { (o[k] as? [Any])?.compactMap { $0 as? String } ?? [] }
      return WorkProject(name: name, dirs: strings("dirs"), repos: strings("repos"), channels: strings("channels"), members: strings("members"))
    }
  }

  /// What is saved: the name trimmed, and each list that has anything.
  static func json(_ projects: [WorkProject]) -> [[String: Any]] {
    projects.map { p in
      var o: [String: Any] = ["name": p.name.trimmingCharacters(in: .whitespaces)]
      for (k, v) in [("dirs", p.dirs), ("repos", p.repos), ("channels", p.channels), ("members", p.members)] where !v.isEmpty { o[k] = v }
      return o
    }
  }

  /// The work folders the bot reads (Config.workRoots): every project's, then the older knowledge.chatDecisions.projects,
  /// each once.
  static func roots(_ projects: Any?, old: Any?) -> [String] {
    var out: [String] = []
    for r in list(projects).flatMap(\.dirs) + ((old as? [Any])?.compactMap { $0 as? String } ?? []) where !out.contains(r) { out.append(r) }
    return out
  }
}

enum ProjectRules {
  static let fieldId = "projects"
  static let oldAuthors = ["knowledge", "teamAuthors"]
  static let oldRoots = ["knowledge", "chatDecisions", "projects"]
  static let membersHelp = "한 줄에 한 명 · 이름: Slack 이름, GitHub 아이디, git 작성자 이름이나 이메일"

  /// A typed name added as a new, empty project: trimmed, not one there already (ignoring case).
  static func add(_ typed: String, to projects: [WorkProject]) -> (projects: [WorkProject], error: String?) {
    let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return (projects, nil) }
    if projects.contains(where: { $0.name.trimmingCharacters(in: .whitespaces).lowercased() == t.lowercased() }) { return (projects, "이미 있는 프로젝트예요") }
    if projects.count >= 30 { return (projects, "프로젝트는 30개까지예요") }
    return (projects + [WorkProject(name: t)], nil)
  }

  /// Why the list cannot be saved (the bot's loader refuses it too), or nil.
  static func problem(_ v: Any?) -> String? {
    var seen = Set<String>()
    for p in WorkProject.list(v) {
      let n = p.name.trimmingCharacters(in: .whitespaces)
      if n.isEmpty { return "이름이 빈 프로젝트가 있어요" }
      if !seen.insert(n.lowercased()).inserted { return "\"\(n)\" 이름이 두 번 있어요" }
    }
    return nil
  }

  /// `v` in or out of `list` (its place kept; added at the end).
  static func toggled(_ list: [String], _ v: String, on: Bool) -> [String] {
    on ? (list.contains(v) ? list : list + [v]) : list.filter { $0 != v }
  }

  /// The members field's text as the saved list: one line each, trimmed, blank lines left out.
  static func members(_ text: String) -> [String] {
    text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// A channel as people read it: "#name" when known, else the id.
  static func channel(_ id: String, names: [String: String]) -> String {
    guard let n = names[id]?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return id }
    return n.hasPrefix("#") ? n : "#\(n)"
  }

  /// The choices a card offers: the configured (or watched) ones first, then any the project has that are no longer
  /// there (so it can be taken out).
  static func choices(_ offered: [String], have: [String]) -> [String] {
    var out: [String] = []
    for v in offered + have where !out.contains(v) { out.append(v) }
    return out
  }

  /// What a project has, in a few words: "레포 shop · 채널 #dev · 폴더 1개 · 팀원 Alice, Dana" ("비어 있음").
  static func about(_ p: WorkProject, names: [String: String]) -> String {
    var parts: [String] = []
    if !p.repos.isEmpty { parts.append("레포 " + p.repos.joined(separator: ", ")) }
    if !p.channels.isEmpty { parts.append("채널 " + p.channels.map { channel($0, names: names) }.joined(separator: ", ")) }
    if !p.dirs.isEmpty { parts.append("폴더 \(p.dirs.count)개") }
    if !p.members.isEmpty { parts.append("팀원 " + p.members.map(memberName).joined(separator: ", ")) }
    return parts.isEmpty ? "비어 있음" : parts.joined(separator: " · ")
  }

  static func memberName(_ line: String) -> String {
    String(line.split(separator: ":", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
  }

  /// Field.show for the list: "Shop(레포 shop · 팀원 Alice), Ops(비어 있음)", "없음".
  static func summary(_ v: Any?, names: [String: String] = [:]) -> String {
    let ps = WorkProject.list(v)
    return ps.isEmpty ? "없음" : ps.map { "\($0.name)(\(about($0, names: names)))" }.joined(separator: ", ")
  }

  /// The confirm's words: what each project gains and loses, by name ("추가 Ops(채널 #ops) / Shop: 팀원 +Zed: zed-gh −Dana
  /// · 폴더 +~/work/x"); members as typed, since their spellings decide whose lines and commits count.
  static func changes(old: Any?, new: Any?, names: [String: String]) -> String {
    let a = WorkProject.list(old), b = WorkProject.list(new)
    func key(_ p: WorkProject) -> String { p.name.trimmingCharacters(in: .whitespaces).lowercased() }
    func diff(_ label: String, _ x: [String], _ y: [String], show: (String) -> String = { $0 }) -> String? {
      let plus = y.filter { !x.contains($0) }.map { "+" + show($0) }, minus = x.filter { !y.contains($0) }.map { "−" + show($0) }
      return plus.isEmpty && minus.isEmpty ? nil : "\(label) " + (plus + minus).joined(separator: " ")
    }
    var out: [String] = []
    for p in b where !a.contains(where: { key($0) == key(p) }) {
      let members = p.members.isEmpty ? "" : " · 팀원 " + p.members.joined(separator: " / ")
      out.append("추가 \(p.name)(\(about(WorkProject(name: p.name, dirs: p.dirs, repos: p.repos, channels: p.channels), names: names))\(members))")
    }
    for p in a where !b.contains(where: { key($0) == key(p) }) { out.append("삭제 \(p.name)") }
    for p in b {
      guard let was = a.first(where: { key($0) == key(p) }) else { continue }
      let parts = [
        was.name == p.name ? nil : "이름 \(was.name) → \(p.name)",
        diff("레포", was.repos, p.repos), diff("채널", was.channels, p.channels) { channel($0, names: names) },
        diff("폴더", was.dirs, p.dirs), diff("팀원", was.members, p.members),
      ].compactMap { $0 }
      if !parts.isEmpty { out.append("\(p.name): " + parts.joined(separator: " · ")) }
    }
    return out.isEmpty ? "순서만 바뀜" : out.joined(separator: " / ")
  }

  /// A new project's name from a folder: its last part, made unique among `taken` (ignoring case) with " 2", " 3"….
  static func name(forFolder dir: String, taken: [String]) -> String {
    let base = (dir as NSString).lastPathComponent.isEmpty ? dir : (dir as NSString).lastPathComponent
    var n = base, k = 2
    while taken.contains(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == n.lowercased() }) {
      n = "\(base) \(k)"
      k += 1
    }
    return n
  }

  /// The guide's folder switches as a save: each folder added becomes a project of its own (named by the folder); each
  /// folder taken out leaves every project (a project it leaves with nothing at all goes too) and the older
  /// knowledge.chatDecisions.projects (`old`: its new list, nil when it is unchanged). `same` compares two spellings.
  static func withFolders(
    saved: Any?, old: Any?, adding: [String], removing: [String], same: (String, String) -> Bool
  ) -> (projects: [WorkProject], created: [String], old: [String]?) {
    var ps = WorkProject.list(saved)
    for i in ps.indices {
      let had = ps[i]
      ps[i].dirs = had.dirs.filter { d in !removing.contains { same($0, d) } }
      if ps[i].dirs.count != had.dirs.count && ps[i] == WorkProject(name: had.name) { ps[i].name = "" }
    }
    ps.removeAll { $0.name.isEmpty }
    var created: [String] = []
    for d in adding where !ps.contains(where: { $0.dirs.contains { same($0, d) } }) {
      let n = name(forFolder: d, taken: ps.map(\.name))
      ps.append(WorkProject(name: n, dirs: [d]))
      created.append(n)
    }
    let oldList = (old as? [Any])?.compactMap { $0 as? String } ?? []
    let kept = oldList.filter { o in !removing.contains { same($0, o) } }
    return (ps, created, kept.count == oldList.count ? nil : kept)
  }

  /// The older keys' values the bot still reads, for the note: (commit authors, work folders).
  static func older(_ config: Any?) -> (authors: Int, roots: Int) {
    ((jsonGet(config, oldAuthors) as? [Any])?.count ?? 0, (jsonGet(config, oldRoots) as? [Any])?.count ?? 0)
  }
}

// MARK: - The section

extension SettingsModel {
  /// The work folders as the form has them now (Config.workRoots: the projects' folders, edits included, then the older
  /// knowledge.chatDecisions.projects as saved).
  var projectRoots: [String] {
    WorkProject.roots(field(ProjectRules.fieldId).flatMap { value($0) }, old: jsonGet(original, ProjectRules.oldRoots))
  }

  /// The same as saved.
  var savedProjectRoots: [String] { WorkProject.roots(jsonGet(original, ["projects"]), old: jsonGet(original, ProjectRules.oldRoots)) }
}

/// 설정 › 프로젝트, in place of its one field: a card per project, then where to add one.
struct ProjectsSettingsView: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @State private var draft = ""
  @State private var note: (String, Level)?
  /// Bumped when a project is added or taken out: each card's text fields start again from the values (a rename keeps
  /// the cards, so typing is never interrupted).
  @State private var epoch = 0

  var f: Field? { s.field(ProjectRules.fieldId) }
  var projects: [WorkProject] { WorkProject.list(f.flatMap { s.value($0) }) }
  var names: [String: String] {
    ChannelRules.knownNames(jsonGet(s.original, ChannelRules.namesPath), s.field(ChannelRules.namesPath.joined(separator: ".")).flatMap { s.value($0) })
  }
  var repoNames: [String] { (jsonGet(s.original, ["repos"]) as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["name"] as? String } }
  var watched: [String] { (s.field("trigger.channels").flatMap { s.value($0) } as? [Any] ?? []).compactMap { $0 as? String } }

  func update(_ ps: [WorkProject]) {
    guard let f else { return }
    s.set(f, WorkProject.json(ps))
  }

  func change(_ i: Int, _ edit: (inout WorkProject) -> Void) {
    var ps = projects
    guard ps.indices.contains(i) else { return }
    edit(&ps[i])
    update(ps)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let f {
        HStack(spacing: 6) {
          Text(projects.isEmpty ? "프로젝트가 아직 없어요" : "프로젝트 \(projects.count)개").font(TS.body).foregroundStyle(p.fg)
          if s.changed(f) { Circle().fill(p.fg).frame(width: 6, height: 6).help("바뀜 · 아직 저장 안 함") }
          if let g = s.riskGroup(f) { Image(systemName: "checkmark.shield").font(.system(size: 11)).foregroundStyle(p.faint).help("저장 전에 확인: \(ConfirmWhy.text(g))") }
        }
        .padding(.horizontal, 16).padding(.top, 12)
        Text("진행 현황은 프로젝트별로 나눠 보여 줘요 · 팀원은 진행 현황과 팀원 기록에 들어가고, 레포 커밋 기록도 그 사람 것만 모아요 · 작업 폴더 아래의 Claude Code 세션에서 결정과 작업 기록을 모아요")
          .font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 16).padding(.top, 3).padding(.bottom, 12)
        let old = ProjectRules.older(s.original)
        if old.authors > 0 || old.roots > 0 {
          let what = [old.authors > 0 ? "커밋 작성자 \(old.authors)개(knowledge.teamAuthors)" : nil, old.roots > 0 ? "작업 폴더 \(old.roots)개(knowledge.chatDecisions.projects)" : nil]
          Text("예전 설정에도 값이 있어요: \(what.compactMap { $0 }.joined(separator: " · ")) — 봇은 계속 같이 써요 · 옮기려면 같은 값을 프로젝트에 넣고 고급 › 설정 파일에서 그 키를 지우세요")
            .font(TS.caption).foregroundStyle(p.attention(.warn) ?? p.mutedFg).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16).padding(.bottom, 12)
        }
        ForEach(Array(projects.enumerated()), id: \.offset) { i, pr in
          Hairline()
          ProjectCard(
            project: pr, names: names, repoChoices: ProjectRules.choices(repoNames, have: pr.repos),
            channelChoices: ProjectRules.choices(watched, have: pr.channels), generation: s.generation,
            change: { edit in change(i, edit) },
            remove: {
              update(projects.enumerated().filter { $0.offset != i }.map(\.element))
              epoch += 1
            }
          )
          .id("\(epoch)-\(i)")
        }
        Hairline()
        HStack(spacing: 8) {
          SetupField(text: $draft, placeholder: "새 프로젝트 이름").onSubmit(addTyped)
          TextButton(text: "추가", icon: "plus") { addTyped() }.disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        if let n = note {
          Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).padding(.horizontal, 16).padding(.bottom, 12)
        }
      }
    }
  }

  func addTyped() {
    let r = ProjectRules.add(draft, to: projects)
    if let e = r.error { return note = (e, .warn) }
    note = nil
    draft = ""
    update(r.projects)
    epoch += 1
  }
}

/// One project: its name (renamed in place), its repos and channels as switches, its folders, its members.
struct ProjectCard: View {
  @Environment(\.palette) var p
  let project: WorkProject
  let names: [String: String]
  let repoChoices: [String]
  let channelChoices: [String]
  let generation: Int
  let change: ((inout WorkProject) -> Void) -> Void
  let remove: () -> Void
  @State private var name = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        SetupField(text: $name, placeholder: "프로젝트 이름").frame(maxWidth: 260)
          .onChange(of: name) { _, v in if v != project.name { change { $0.name = v } } }
        Spacer(minLength: 0)
        TextButton(text: "삭제", icon: "trash") { remove() }.help("이 프로젝트를 목록에서 빼요 · 쌓인 팀원 기록은 남아요")
      }
      row("레포") {
        if repoChoices.isEmpty {
          Text("설정한 레포가 없어요").font(TS.caption).foregroundStyle(p.mutedFg)
        } else {
          FlowLayout(spacing: 6) {
            ForEach(repoChoices, id: \.self) { r in
              ChoiceChip(text: r, on: project.repos.contains(r)) { on in change { $0.repos = ProjectRules.toggled($0.repos, r, on: on) } }
            }
          }
        }
      }
      row("Slack 채널") {
        if channelChoices.isEmpty {
          Text("보는 채널이 없어요 · 채널에서 넣어요").font(TS.caption).foregroundStyle(p.mutedFg)
        } else {
          FlowLayout(spacing: 6) {
            ForEach(channelChoices, id: \.self) { c in
              ChoiceChip(text: ProjectRules.channel(c, names: names), on: project.channels.contains(c)) { on in
                change { $0.channels = ProjectRules.toggled($0.channels, c, on: on) }
              }
              .help(c)
            }
          }
        }
      }
      row("작업 폴더") {
        VStack(alignment: .leading, spacing: 4) {
          ForEach(project.dirs, id: \.self) { d in
            HStack(spacing: 6) {
              Text(d).font(TS.body.monospaced()).foregroundStyle(p.fg).lineLimit(1).truncationMode(.middle)
              Spacer(minLength: 0)
              IconButton(icon: "xmark", help: "이 폴더를 빼요") { change { $0.dirs = $0.dirs.filter { $0 != d } } }
            }
          }
          TextButton(text: "폴더 추가", icon: "folder.badge.plus") {
            if let d = chooseWorkFolder(), !project.dirs.contains(d) { change { $0.dirs.append(d) } }
          }
          .help("이 폴더 아래에서 연 Claude Code 세션에서 결정·작업 기록을 모아요")
        }
      }
      row("팀원") {
        VStack(alignment: .leading, spacing: 4) {
          LinesField(text: project.members.joined(separator: "\n"), generation: generation) { t in
            let m = ProjectRules.members(t)
            if m != project.members { change { $0.members = m } }
          }
          Text(ProjectRules.membersHelp).font(TS.caption).foregroundStyle(p.mutedFg)
        }
      }
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
    .onAppear { name = project.name }
    .onChange(of: generation) { _, _ in name = project.name }  // reloaded or reverted
  }

  func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Text(label).font(TS.caption).foregroundStyle(p.mutedFg).frame(width: 84, alignment: .leading).padding(.top, 5)
      content().frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

/// A switch that reads as a word: on is filled and ticked.
struct ChoiceChip: View {
  @Environment(\.palette) var p
  let text: String
  let on: Bool
  let set: (Bool) -> Void
  @State private var hover = false
  var body: some View {
    Button { set(!on) } label: {
      HStack(spacing: 4) {
        if on { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
        Text(text).font(TS.captionMedium).lineLimit(1)
      }
      .foregroundStyle(on ? p.fg : p.mutedFg)
      .padding(.horizontal, 9).frame(height: 24)
      .background(on ? p.brand.opacity(0.14) : (hover ? p.hover : p.canvas), in: Capsule())
      .overlay(Capsule().strokeBorder(on ? p.brand.opacity(0.5) : p.surfaceBorder, lineWidth: 1))
      .contentShape(Capsule())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

/// Lays its children out in rows, wrapping at the width it is offered.
struct FlowLayout: Layout {
  var spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let rows = arrange(width: proposal.width ?? .infinity, subviews)
    let width = rows.map { r in r.last.map { $0.x + $0.size.width } ?? 0 }.max() ?? 0
    let height = rows.last.flatMap { r in r.map { $0.y + $0.size.height }.max() } ?? 0
    return CGSize(width: min(width, proposal.width ?? width), height: height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var i = 0
    for r in arrange(width: bounds.width, subviews) {
      for item in r {
        subviews[i].place(at: CGPoint(x: bounds.minX + item.x, y: bounds.minY + item.y), proposal: ProposedViewSize(item.size))
        i += 1
      }
    }
  }

  private func arrange(width: CGFloat, _ subviews: Subviews) -> [[(x: CGFloat, y: CGFloat, size: CGSize)]] {
    var rows: [[(x: CGFloat, y: CGFloat, size: CGSize)]] = [[]]
    var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
    for v in subviews {
      let size = v.sizeThatFits(.unspecified)
      if x > 0 && x + size.width > width {
        y += rowHeight + spacing
        x = 0
        rowHeight = 0
        rows.append([])
      }
      rows[rows.count - 1].append((x, y, size))
      x += size.width + spacing
      rowHeight = max(rowHeight, size.height)
    }
    return rows
  }
}

/// A work folder from the folder panel, as "~/…" under the home.
@MainActor
func chooseWorkFolder() -> String? {
  let panel = NSOpenPanel()
  panel.canChooseFiles = false
  panel.canChooseDirectories = true
  panel.canCreateDirectories = false
  panel.allowsMultipleSelection = false
  panel.prompt = "선택"
  panel.message = "이 프로젝트를 작업하는 폴더 · 그 아래에서 연 Claude Code 세션을 읽어요"
  panel.directoryURL = URL(fileURLWithPath: AppPaths.home)
  guard panel.runModal() == .OK, let url = panel.url else { return nil }
  return Hub.tilde(url.path, home: AppPaths.home)
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// The rules above (`--selftest`). Invented projects and people only.
func projectsSelftest(_ check: (String, Bool) -> Void) {
  let saved: [Any] = [
    ["name": "Shop", "dirs": ["~/work/shop"], "repos": ["shop"], "channels": ["C0FAKE001"], "members": ["Alice: alice-gh", "Dana"]],
    ["name": "Ops"], ["repos": ["x"]], "junk",
  ]
  let ps = WorkProject.list(saved)
  check("projects: the config's list as the bot reads it (no name, no project)", ps.map(\.name) == ["Shop", "Ops"] && ps[0].members == ["Alice: alice-gh", "Dana"])
  check("projects: saved with each list that has anything, the name trimmed",
    canonical(WorkProject.json([WorkProject(name: " Ops "), ps[0]])) == canonical([["name": "Ops"], saved[0]]))
  check("projects: the work folders are the projects', then the older key's, each once",
    WorkProject.roots([["name": "A", "dirs": ["~/b", "~/c"]]], old: ["~/a", "~/b"]) == ["~/b", "~/c", "~/a"] && WorkProject.roots(nil, old: nil).isEmpty)
  let added = ProjectRules.add("  New ", to: ps)
  check("projects: a typed name added empty; a repeated one (any case) or a blank one not",
    added.projects.last == WorkProject(name: "New") && added.error == nil && ProjectRules.add("shop", to: ps).error != nil
      && ProjectRules.add("  ", to: ps).projects == ps)
  check("projects: a blank or repeated name is caught before saving",
    ProjectRules.problem([["name": " "]]) != nil && ProjectRules.problem([["name": "A"], ["name": "a "]]) != nil && ProjectRules.problem(saved) == nil)
  check("projects: switches keep the order, members are the lines typed",
    ProjectRules.toggled(["a", "b"], "c", on: true) == ["a", "b", "c"] && ProjectRules.toggled(["a", "b"], "a", on: false) == ["b"]
      && ProjectRules.toggled(["a"], "a", on: true) == ["a"] && ProjectRules.members(" Alice: a \n\n Dana ") == ["Alice: a", "Dana"])
  check("projects: choices are the configured ones, then what the project still has",
    ProjectRules.choices(["shop", "api"], have: ["gone", "shop"]) == ["shop", "api", "gone"])
  let names = ["C0FAKE001": "dev", "C0FAKE002": "#ops"]
  check("projects: the summary names each project's parts", ProjectRules.summary(saved, names: names) == "Shop(레포 shop · 채널 #dev · 폴더 1개 · 팀원 Alice, Dana), Ops(비어 있음)"
    && ProjectRules.summary(nil) == "없음")
  var moved = ps
  moved[0].members = ["Alice: alice-gh", "Zed: zed-gh"]
  moved[0].channels.append("C0FAKE002")
  moved[1].name = "Ops"
  let changed = WorkProject.json(moved + [WorkProject(name: "New", repos: ["api"], members: ["Yuna"])]).filter { $0["name"] as? String != "Ops" }
  check("projects: the confirm says what each project gains and loses, members as typed",
    ProjectRules.changes(old: saved, new: changed, names: names)
      == "추가 New(레포 api · 팀원 Yuna) / 삭제 Ops / Shop: 채널 +#ops · 팀원 +Zed: zed-gh −Dana")
  check("projects: a reorder only says so", ProjectRules.changes(old: saved, new: [saved[1], saved[0]], names: names) == "순서만 바뀜")
  let same: (String, String) -> Bool = { $0 == $1 }
  let plan = ProjectRules.withFolders(
    saved: saved + [["name": "Solo", "dirs": ["~/work/solo"]]], old: ["~/old", "~/work/solo"], adding: ["~/work/new", "~/x/shop"],
    removing: ["~/work/solo", "~/work/shop"], same: same)
  check("projects: the guide's folders — each added one its own project (named by the folder, made unique), a removed one out of every project and the older key",
    plan.projects.map(\.name) == ["Shop", "Ops", "new", "shop 2"] && plan.projects[0].dirs.isEmpty && plan.projects[0].repos == ["shop"]
      && plan.projects[3].dirs == ["~/x/shop"] && plan.created == ["new", "shop 2"] && plan.old == ["~/old"])
  check("projects: an unchanged older key is left alone",
    ProjectRules.withFolders(saved: saved, old: ["~/old"], adding: [], removing: ["~/work/shop"], same: same).old == nil)
  check("projects: the note counts what the older keys still hold",
    ProjectRules.older(["knowledge": ["teamAuthors": ["a", "b"], "chatDecisions": ["projects": ["~/x"]]]]) == (2, 1) && ProjectRules.older([:]) == (0, 0))
}
#endif
