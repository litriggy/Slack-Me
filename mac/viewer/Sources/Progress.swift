// 진행 현황: who did what and what is in progress, from the bot's state/work-status.json (WorkStatus.swift in the bot),
// one card per registered person (the owner first unless their entry is listed, then the config's order; one with
// nothing in the window says so). With projects (설정 › 프로젝트) the cards come under each project, as the bot grouped
// them (its `groups`; a file from an older bot has none and shows one list), then 팀 전체. Unlike the rest of the
// dashboard this page shows people and PR / Slack titles: that is its point, and it is the same text answers read in
// knowledge/work-status.md. A row opens its source (the PR, the Slack message). Every state is its source's own; the
// page only words and counts them. Spellings no entry (설정 › 진행 현황 › 사람, a project's 팀원) names are listed last with their
// counts only: they go nowhere else until the owner registers them. Off or not built yet: one plain line says which.

import AppKit
import SwiftUI

/// state/work-status.json, as far as the page uses it.
struct WorkStatusFile: Decodable {
  struct Item: Decodable {
    let state: String
    let label: String
    let title: String
    let detail: String?
    let place: String
    let day: String
    let url: String
    /// Open work: listed first, in ink.
    var inProgress: Bool { state == "open" || state == "draft" }
    var isSlack: Bool { ["todo", "decision", "change"].contains(state) }
  }
  struct Person: Decodable {
    let name: String
    let omitted: Int?
    let items: [Item]
  }
  /// One project and its people (`project` nil: 팀 전체 — the lines of no project, and whoever is listed nowhere else).
  struct Group: Decodable {
    let project: String?
    let repos: [String]?
    let channels: [String]?
    let members: [String]?
    let people: [Person]
  }
  /// A spelling no registered person has: its lines in the window and its newest day.
  struct Unregistered: Decodable {
    let name: String
    let lines: Int
    let lastDay: String
  }

  let enabled: Bool?
  let checkedAt: Double?
  let changedAt: Double?
  let days: Int?
  let repos: Int?
  let failedRepos: [String]?
  let people: [Person]?
  let unregistered: [Unregistered]?
  let groups: [Group]?

  /// Built at least once and not turned off.
  var built: Bool { enabled != false && checkedAt != nil }
  var everyone: [Person] { people ?? [] }
  var others: [Unregistered] { unregistered ?? [] }
  /// By project (only with projects configured).
  var byProject: [Group] { groups ?? [] }
  func count(_ keep: (Item) -> Bool) -> Int { everyone.reduce(0) { $0 + $1.items.filter(keep).count } }
}

enum ProgressText {
  /// "2026-01-14" → "01-14" (the year only when it is not this one).
  static func day(_ d: String, thisYear: String) -> String { d.hasPrefix(thisYear + "-") ? String(d.dropFirst(5)) : d }

  /// A person's counts, nonzero ones only: "진행 중 2 · 끝남 3 · 리뷰 1 · Slack 2".
  static func counts(_ items: [WorkStatusFile.Item]) -> String {
    let parts: [(String, Int)] = [
      ("진행 중", items.filter(\.inProgress).count), ("끝남", items.filter { $0.state == "merged" }.count),
      ("리뷰", items.filter { $0.state == "review" }.count), ("Slack", items.filter(\.isSlack).count),
    ]
    return parts.filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
  }

  /// The line in place of the page, or nil once it is built and on.
  static func placeholder(_ f: WorkStatusFile?) -> String? {
    if f?.enabled == false { return "진행 현황이 꺼져 있어요 · 설정 › 진행 현황에서 켤 수 있어요" }
    return f?.built == true ? nil : "아직 정리 전이에요 · 봇이 레포의 PR과 Slack 결정 기록에서 30분마다 모아요"
  }

  static let noPeople = "등록한 사람이 없어요 · 설정 › 프로젝트의 팀원과 설정 › 진행 현황 › 사람에 넣은 사람만 정리하고 답변 자료에 넣어요"

  /// A group's heading and the line under it.
  static func heading(_ g: WorkStatusFile.Group) -> (title: String, about: String) {
    guard let name = g.project else { return ("팀 전체", "어느 프로젝트에도 넣지 않은 레포·채널의 일과 다른 곳에 없는 사람") }
    var parts: [String] = []
    if let r = g.repos, !r.isEmpty { parts.append("레포 " + r.joined(separator: ", ")) }
    if let c = g.channels, !c.isEmpty { parts.append("채널 " + c.joined(separator: ", ")) }
    if let m = g.members, !m.isEmpty { parts.append("팀원 " + m.joined(separator: ", ")) }
    return (name, parts.isEmpty ? "레포·채널·팀원을 아직 넣지 않았어요" : parts.joined(separator: " · "))
  }

  /// The unregistered card's count: "3개 · 답변 자료에 안 들어가요".
  static func othersCount(_ n: Int) -> String { "\(n)개 · 답변 자료에 안 들어가요" }
}

struct ProgressPage: View {
  @Environment(\.palette) var p
  @ObservedObject var m: DashboardModel
  var body: some View {
    let f = m.files.workStatus
    if let f, f.built {
      Card {
        HStack(spacing: 0) {
          KPI(
            label: "등록한 사람 · 최근 \(f.days ?? 14)일", value: "\(f.everyone.count)",
            sub: f.byProject.contains { $0.project != nil }
              ? "프로젝트 \(f.byProject.filter { $0.project != nil }.count)개 · 레포 \(f.repos ?? 0)개" : "레포 \(f.repos ?? 0)개 · Slack 결정 기록")
          Hairline(vertical: true)
          KPI(label: "진행 중", value: "\(f.count(\.inProgress))", sub: "열린 PR · 초안 포함")
          Hairline(vertical: true)
          KPI(label: "끝남", value: "\(f.count { $0.state == "merged" })", sub: "머지된 PR")
          Hairline(vertical: true)
          KPI(label: "리뷰", value: "\(f.count { $0.state == "review" })", sub: "남긴 PR 리뷰")
        }
        .fixedSize(horizontal: false, vertical: true)
      }
      if let failed = f.failedRepos, !failed.isEmpty {
        StatusText(text: "못 읽은 레포: \(failed.joined(separator: ", ")) — 이 레포의 PR은 빠져 있어요", level: .warn)
      }
    }
    if let line = ProgressText.placeholder(f) {
      Card { Text(line).font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity).padding(24) }
    } else if let f {
      let year = yearString(m.now)
      if f.everyone.isEmpty {
        Card { Text(ProgressText.noPeople).font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity).padding(24) }
      }
      if f.byProject.isEmpty {
        ForEach(Array(f.everyone.enumerated()), id: \.offset) { _, person in
          PersonCard(person: person, days: f.days ?? 14, thisYear: year)
        }
      }
      ForEach(Array(f.byProject.enumerated()), id: \.offset) { _, g in
        let h = ProgressText.heading(g)
        VStack(alignment: .leading, spacing: 2) {
          Text(h.title).font(TS.bodyMedium).foregroundStyle(p.fg)
          Text(h.about).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 8)
        if g.people.isEmpty {
          Card {
            Text("최근 \(f.days ?? 14)일 동안 활동 없음").font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 16).frame(height: 40)
          }
        }
        ForEach(Array(g.people.enumerated()), id: \.offset) { _, person in
          PersonCard(person: person, days: f.days ?? 14, thisYear: year)
        }
      }
      if !f.others.isEmpty { OthersCard(others: f.others, thisYear: year) }
      Text(footer(f)).font(TS.caption).foregroundStyle(p.faint)
    }
  }

  func yearString(_ d: Date) -> String { String(m.cal.component(.year, from: d)) }

  func footer(_ f: WorkStatusFile) -> String {
    let fmt = DashboardFormat.dayTime
    let checked = f.checkedAt.map { fmt.string(from: Date(timeIntervalSince1970: $0 / 1000)) } ?? "—"
    let changed = f.changedAt.map { fmt.string(from: Date(timeIntervalSince1970: $0 / 1000)) } ?? "—"
    return "마지막 확인 \(checked) · 내용이 바뀐 때 \(changed) · 답변은 같은 내용을 knowledge/work-status.md에서 읽고, 사람마다 지난 기록은 knowledge/team/에 달마다 쌓여요"
  }
}

/// One person: their name and counts, then a row per line (open work first, as the bot ordered it).
struct PersonCard: View {
  @Environment(\.palette) var p
  let person: WorkStatusFile.Person
  let days: Int
  let thisYear: String
  var body: some View {
    Card {
      VStack(spacing: 0) {
        CardHeader(title: person.name, count: ProgressText.counts(person.items)).padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
        Hairline()
        if person.items.isEmpty {
          Text("최근 \(days)일 동안 활동 없음").font(TS.label).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).frame(height: 40)
        }
        ForEach(Array(person.items.enumerated()), id: \.offset) { i, it in
          if i > 0 { Hairline() }
          HoverRow(link: URL(string: it.url)) { _ in
            Text(it.label).font(it.inProgress ? TS.bodyMedium : TS.label).foregroundStyle(it.inProgress ? p.fg : p.mutedFg)
              .frame(width: 52, alignment: .leading)
            (Text(it.title).foregroundColor(p.fg) + Text(it.detail.map { " · \($0)" } ?? "").foregroundColor(p.mutedFg))
              .font(TS.body).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            Text(it.place).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.mutedFg).lineLimit(1).frame(width: 150, alignment: .trailing)
            Text(ProgressText.day(it.day, thisYear: thisYear)).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.mutedFg)
              .frame(width: 44, alignment: .trailing)
          }
          .help(it.title)
        }
        if let n = person.omitted, n > 0 {
          Hairline()
          Text("이전 활동 \(n)개는 줄였어요").font(TS.caption).foregroundStyle(p.faint).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).frame(height: 32)
        }
      }
      .padding(.bottom, 4)
    }
  }
}

/// The spellings no registered person has: how many lines each had and when, and how to register one.
struct OthersCard: View {
  @Environment(\.palette) var p
  let others: [WorkStatusFile.Unregistered]
  let thisYear: String
  var body: some View {
    Card {
      VStack(spacing: 0) {
        CardHeader(title: "등록 안 된 이름", count: ProgressText.othersCount(others.count)).padding(.horizontal, 16).padding(.top, 14)
          .padding(.bottom, 10)
        Hairline()
        ForEach(Array(others.enumerated()), id: \.offset) { i, u in
          if i > 0 { Hairline() }
          HStack(spacing: 12) {
            Text(u.name).font(TS.body).foregroundStyle(p.fg).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Text("\(u.lines)줄").font(.system(size: 12).monospacedDigit()).foregroundStyle(p.mutedFg)
            Text(ProgressText.day(u.lastDay, thisYear: thisYear)).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.mutedFg)
              .frame(width: 44, alignment: .trailing)
            Color.clear.frame(width: 12)  // HoverRow's link mark: the day columns line up with the cards above
          }
          .padding(.horizontal, 16).frame(height: 40)
        }
        Hairline()
        Text("설정 › 프로젝트의 팀원이나 설정 › 진행 현황 › 사람에 \"이름: Slack 이름, GitHub 아이디\" 한 줄로 넣으면 그 사람 카드와 팀원 기록에 들어가요")
          .font(TS.caption).foregroundStyle(p.faint).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).frame(height: 32)
      }
      .padding(.bottom, 4)
    }
  }
}

#if SLACKME_SELFTEST
func progressSelftest(_ check: (String, Bool) -> Void) {
  let json = #"""
    {"v":1,"enabled":true,"checkedAt":1768446245678,"changedAt":1768446245678,"days":14,"since":"2026-01-01","repos":2,
     "failedRepos":["api"],"slackLines":2,"appLines":2,
     "people":[{"name":"Alice","omitted":0,"items":[
        {"state":"open","label":"진행 중","title":"결제 재시도","detail":"리뷰 대기","place":"shop PR #12","day":"2026-01-14","url":"https://github.com/acme/shop/pull/12"},
        {"state":"todo","label":"할일","title":"설정 확인","place":"#dev","day":"2026-01-14","url":"https://example.slack.com/archives/C0FAKE001/p3"},
        {"state":"merged","label":"끝남","title":"로그인 개선","place":"shop PR #10","day":"2026-01-10","url":"https://github.com/acme/shop/pull/10"}]},
      {"name":"bob","omitted":3,"items":[
        {"state":"draft","label":"초안","title":"정산 배치","place":"shop PR #13","day":"2026-01-12","url":"https://github.com/acme/shop/pull/13"},
        {"state":"review","label":"리뷰","title":"로그인 개선","detail":"승인","place":"shop PR #10","day":"2026-01-10","url":"https://github.com/acme/shop/pull/10"}]},
      {"name":"Dana","omitted":0,"items":[]}],
     "unregistered":[{"name":"Eve","lines":2,"lastDay":"2026-01-14"},{"name":"carol","lines":1,"lastDay":"2026-01-11"}]}
    """#
  let f = try? JSONDecoder().decode(WorkStatusFile.self, from: Data(json.utf8))
  check("진행 현황: the bot's file decodes, people in its order (one with nothing too)", f?.everyone.map(\.name) == ["Alice", "bob", "Dana"])
  check("진행 현황: the unregistered spellings decode with their counts", f?.others.map { "\($0.name) \($0.lines) \($0.lastDay)" } == ["Eve 2 2026-01-14", "carol 1 2026-01-11"])
  check("진행 현황: the unregistered card says they are not answer material", ProgressText.othersCount(2) == "2개 · 답변 자료에 안 들어가요")
  check("진행 현황: counts across people (open and draft are in progress)", f?.count(\.inProgress) == 2 && f?.count { $0.state == "merged" } == 1)
  check(
    "진행 현황: a person's counts, nonzero ones only",
    f.map { ProgressText.counts($0.everyone[0].items) } == "진행 중 1 · 끝남 1 · Slack 1" && f.map { ProgressText.counts($0.everyone[1].items) } == "진행 중 1 · 리뷰 1")
  check("진행 현황: days drop this year only", ProgressText.day("2026-01-14", thisYear: "2026") == "01-14" && ProgressText.day("2025-12-30", thisYear: "2026") == "2025-12-30")
  check("진행 현황: the page when built", f != nil && ProgressText.placeholder(f) == nil)
  let off = try? JSONDecoder().decode(WorkStatusFile.self, from: Data(#"{"v":1,"enabled":false}"#.utf8))
  check("진행 현황: off says so", ProgressText.placeholder(off)?.hasPrefix("진행 현황이 꺼져 있어요") == true)
  check("진행 현황: never built yet", ProgressText.placeholder(nil)?.hasPrefix("아직 정리 전이에요") == true)
  let none = try? JSONDecoder().decode(WorkStatusFile.self, from: Data(#"{"v":1,"enabled":true,"checkedAt":1,"days":7,"people":[]}"#.utf8))
  check("진행 현황: nobody registered is the page (with its own line), not a placeholder", none != nil && ProgressText.placeholder(none) == nil && none?.others.isEmpty == true)
  let older = try? JSONDecoder().decode(WorkStatusFile.self, from: Data(#"{"v":1,"enabled":true,"checkedAt":1}"#.utf8))
  check("진행 현황: a file without people or unregistered still decodes", older?.everyone.isEmpty == true && older?.others.isEmpty == true)
  check("진행 현황: a file without groups (an older bot, no projects) is one list", f?.byProject.isEmpty == true && older?.byProject.isEmpty == true)
  let groupedJSON = #"""
    {"v":1,"enabled":true,"checkedAt":1,"days":14,"people":[{"name":"Alice","items":[]},{"name":"bob","items":[]}],
     "groups":[{"project":"Shop","repos":["shop"],"channels":["#dev"],"members":["Alice"],"people":[{"name":"Alice","omitted":0,"items":[]}]},
               {"project":"Empty","repos":[],"channels":[],"members":[],"people":[]},
               {"project":null,"repos":[],"channels":[],"members":[],"people":[{"name":"bob","omitted":0,"items":[]}]}]}
    """#
  let grouped = try? JSONDecoder().decode(WorkStatusFile.self, from: Data(groupedJSON.utf8))
  check("진행 현황: groups decode in the bot's order, 팀 전체 last", grouped?.byProject.map { $0.project ?? "-" } == ["Shop", "Empty", "-"])
  check("진행 현황: a group's heading names its repos, channels and members",
    grouped.map { ProgressText.heading($0.byProject[0]) == ("Shop", "레포 shop · 채널 #dev · 팀원 Alice") } == true
      && grouped.map { ProgressText.heading($0.byProject[1]).about == "레포·채널·팀원을 아직 넣지 않았어요" } == true
      && grouped.map { ProgressText.heading($0.byProject[2]).title == "팀 전체" } == true)
}

#endif
