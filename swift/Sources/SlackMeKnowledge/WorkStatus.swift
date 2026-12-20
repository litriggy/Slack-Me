// 진행 현황 (Swift only): who did what and what is in progress, for the owner (the dashboard's 진행 현황 page) and for
// answers (knowledge/work-status.md and knowledge/team/). Assembled WITHOUT a model, from what the bot already has:
//   pull requests  `gh pr list --state all --search "updated:>=<day>"` for each configured repo: the author's PR as
//                  진행 중 / 초안 (open) or 끝남 (merged; a PR closed unmerged is left out), and every review given in the
//                  window as 리뷰 for its reviewer (the owner's review the bot posted, by reviews.json, says so). Bots
//                  (gh's is_bot, a login ending in "[bot]") are left out.
//   Slack          the decisions log (decisions.md + archive/YYYY-MM.md): its 할일 / 결정 / 변경 lines dated within the
//                  window, under their author, except the lines an app posted (the GitHub app's PR notices say what
//                  the pull requests say, with the app as the author).
// Only REGISTERED people are written down: workStatus.people and every project's members name each person ("이름:
// 별칭, 별칭", the spellings their sources use; spellings that differ only in case are one; a name given twice is one
// person with both lists of spellings), and the owner is registered without an entry (the name the bot speaks as, gh's
// signed-in login and the Slack name set at setup; folded into the owner's entry when there is one). A spelling no entry
// names is only counted, for the dashboard, so the owner can register it. A registered person with nothing in the
// window is still listed.
// With projects (설정 › 프로젝트), the status is by project: a PR of a project's repo and a Slack line of its channel are
// that project's (a repo or channel in two projects counts for both); a project lists its members, even with nothing,
// then the other registered people with lines there; 팀 전체 has the lines of no project and the people listed nowhere
// else. Without projects it is one list of people, as before.
// A state is only ever its source's own (a PR's state, a review's verdict, a Slack line's kind): nothing is inferred and
// nothing says "in progress" that its source does not. Every line carries its date and its link, and a line with a
// known secret or a private term is left out everywhere.
// Files:
//   knowledge/work-status.md              the window, by project and person; rewritten only when its content changes (its 정리
//                                         time is that change). Turned off: removed, so nothing stale stays.
//   knowledge/team/<이름>/<YYYY-MM>.md     each registered person's record by month: every pass merges in its events
//                                         (PR 열림 / 끝남, 리뷰, Slack lines), so they stay after the window moves on.
//                                         Kept when the feature is turned off or the person is taken off the list.
//   state/work-status.json                for the app, every pass (its checkedAt is the dashboard's 마지막 확인).
import Foundation
import SlackMeKit

/// One line: a state from its source, under one person.
public struct WorkItem: Sendable, Equatable {
  public enum State: String, Sendable, CaseIterable {
    case open, draft, review, merged, opened, todo, decision, change

    /// The word the files and the dashboard show.
    public var label: String {
      switch self {
      case .open: return "진행 중"
      case .draft: return "초안"
      case .review: return "리뷰"
      case .merged: return "끝남"
      case .opened: return "열림"
      case .todo: return "할일"
      case .decision: return "결정"
      case .change: return "변경"
      }
    }

    /// Open work, listed before everything else of its person.
    public var inProgress: Bool { self == .open || self == .draft }
    /// In work-status.md (열림 is the record's: the status says the PR's state instead).
    public var inStatus: Bool { self != .opened }
    /// In the monthly record: what happened on a day (a PR's open state is not an event).
    public var inRecord: Bool { !inProgress }
  }

  public var state: State
  /// The spelling its source gave (a GitHub login, a Slack name).
  public var actor: String
  public var title: String
  /// The source's own qualifier: a review decision (리뷰 대기, 승인됨, 수정 요청) or a review's verdict (승인, 의견).
  public var detail: String?
  /// "<repo> PR #<n>" or "#<channel>".
  public var place: String
  /// YYYY-MM-DD, local.
  public var day: String
  public var url: String
  /// A PR's line: the configured repo's name (which project it is).
  public var repo: String?
  /// A Slack line: its channel's id, from its link or the older mention (which project it is).
  public var channel: String?

  public init(
    state: State, actor: String, title: String, detail: String? = nil, place: String, day: String, url: String, repo: String? = nil,
    channel: String? = nil
  ) {
    self.state = state
    self.actor = actor
    self.title = title
    self.detail = detail
    self.place = place
    self.day = day
    self.url = url
    self.repo = repo
    self.channel = channel
  }
}

/// The pure parts: parsing the sources, naming people, ordering and the files.
public enum WorkStatusText {
  /// Lines older than this many days are never asked for, whatever the config says.
  public static let maxDays = 90
  /// A person's lines that are not open work: the newest this many.
  public static let maxDonePerPerson = 25
  /// The Markdown file, under knowledge/.
  public static let file = "work-status.md"
  /// The monthly records' folder, under knowledge/.
  public static let teamDir = "team"
  /// How close a review's time must be to a review the bot posted on that PR to be the bot's.
  static let botReviewWindowMs = 10 * 60_000.0

  // MARK: pull requests

  /// gh's argv: every PR of `slug` updated on or after `day` (GitHub reads the date in UTC: pass a day early).
  public static func prArgs(slug: String, since day: String) -> [String] {
    [
      "pr", "list", "--repo", slug, "--state", "all", "--search", "updated:>=\(day)", "--limit", "200",
      "--json", "number,title,author,state,isDraft,createdAt,updatedAt,mergedAt,url,reviewDecision,latestReviews",
    ]
  }

  /// A bot: gh's flag, or a login like "dependabot[bot]".
  static func isBotLogin(_ login: String, flag: Bool) -> Bool { flag || login.lowercased().hasSuffix("[bot]") }

  /// The key of a PR in `botReviews`: "owner/repo#n", case folded.
  public static func botKey(_ slug: String, _ number: Int) -> String { "\(slug.lowercased())#\(number)" }

  /// The items of one repo's `gh pr list --json` output, dated on or after `since` (local days). `botReviews`: when the
  /// bot posted a review on a PR (botKey → ms), so the owner's review (`ownerLogin`) at that time is marked as the bot's.
  public static func prItems(
    _ stdout: String, repo: String, slug: String, since: String, timeZone: TimeZone, botReviews: [String: [Double]] = [:],
    ownerLogin: String? = nil
  ) throws -> [WorkItem] {
    guard case let .array(prs) = try JSONParser.parse(stdout) else { throw BotError("gh pr list: not a list") }
    var out: [WorkItem] = []
    for p in prs {
      guard let o = p.objectValue, let number = o["number"]?.intValue, let url = o["url"]?.stringValue else { continue }
      let title = oneLine(o["title"]?.stringValue ?? "")
      let author = o["author"]?.objectValue
      let login = author?["login"]?.stringValue ?? ""
      let place = "\(repo) PR #\(number)"
      if !login.isEmpty, !isBotLogin(login, flag: author?["is_bot"]?.boolValue ?? false) {
        let state = o["state"]?.stringValue
        switch state {
        case "OPEN":
          if let day = day(o["updatedAt"]?.stringValue, timeZone), day >= since {
            let draft = o["isDraft"]?.boolValue ?? false
            out.append(WorkItem(
              state: draft ? .draft : .open, actor: login, title: title, detail: draft ? nil : decision(o["reviewDecision"]?.stringValue),
              place: place, day: day, url: url, repo: repo))
          }
        case "MERGED":
          if let day = day(o["mergedAt"]?.stringValue, timeZone), day >= since {
            out.append(WorkItem(state: .merged, actor: login, title: title, place: place, day: day, url: url, repo: repo))
          }
        default: break  // closed unmerged: no work done or in progress
        }
        if state == "OPEN" || state == "MERGED", let day = day(o["createdAt"]?.stringValue, timeZone), day >= since {
          out.append(WorkItem(state: .opened, actor: login, title: title, place: place, day: day, url: url, repo: repo))
        }
      }
      let posted = botReviews[botKey(slug, number)] ?? []
      for r in o["latestReviews"]?.arrayValue ?? [] {
        guard let ro = r.objectValue, let verdict = verdict(ro["state"]?.stringValue) else { continue }
        let reviewer = ro["author"]?.objectValue?["login"]?.stringValue ?? ""
        let at = ro["submittedAt"]?.stringValue
        guard !reviewer.isEmpty, reviewer.lowercased() != login.lowercased(),
          !isBotLogin(reviewer, flag: ro["author"]?.objectValue?["is_bot"]?.boolValue ?? false),
          let day = day(at, timeZone), day >= since
        else { continue }
        let ms = at.flatMap { jsDateParseISO($0, timeZone: timeZone) } ?? .nan
        let byBot = ownerLogin.map { reviewer.lowercased() == $0.lowercased() } == true && posted.contains { abs($0 - ms) <= botReviewWindowMs }
        out.append(WorkItem(
          state: .review, actor: reviewer, title: title, detail: byBot ? "\(verdict) · 봇이 올림" : verdict, place: place, day: day, url: url,
          repo: repo))
      }
    }
    return out
  }

  /// An open PR's review decision, as the source says it.
  static func decision(_ s: String?) -> String? {
    switch s {
    case "APPROVED": return "승인됨"
    case "CHANGES_REQUESTED": return "수정 요청"
    case "REVIEW_REQUIRED": return "리뷰 대기"
    default: return nil
    }
  }

  /// A review's verdict; nil for one that says nothing (dismissed, pending).
  static func verdict(_ s: String?) -> String? {
    switch s {
    case "APPROVED": return "승인"
    case "CHANGES_REQUESTED": return "수정 요청"
    case "COMMENTED": return "의견"
    default: return nil
    }
  }

  // MARK: Slack (the decisions log)

  /// The kinds that say what someone did, decided or will do (사실 lines say what is, not who works on it).
  static let slackKinds: [String: WorkItem.State] = ["할일": .todo, "결정": .decision, "변경": .change]

  /// An app, not a person: a name ending in "[bot]", or the GitHub app (its notices repeat the pull requests).
  public static func isApp(_ author: String) -> Bool {
    let a = jsTrim(author).lowercased()
    return a == "github" || a.hasSuffix("[bot]")
  }

  private static let channelMention = JSRegex(#"^<#([A-Z0-9]+)(?:\|([^>]*))?>$"#)

  /// A line's channel as people read it: an older log wrote "<#C…>" or "<#C…|name>"; that becomes "#name" when the
  /// mention or `names` (id → name) knows it, else stays as written.
  public static func channelPlace(_ s: String, names: [String: String]) -> String {
    guard let m = channelMention.exec(s), let id = m[1] else { return s }
    let name = (m[2].map(jsTrim) ?? "").isEmpty ? jsTrim(names[id] ?? "") : jsTrim(m[2] ?? "")
    if name.isEmpty { return s }
    return name.hasPrefix("#") ? name : "#\(name)"
  }

  /// A channel id as people read it: "#name" when `names` knows it (ids are upper case), else the id.
  public static func channelLabel(_ id: String, names: [String: String]) -> String {
    let key = jsTrim(id)
    let name = jsTrim(names[key] ?? names[key.uppercased()] ?? "")
    if name.isEmpty { return key }
    return name.hasPrefix("#") ? name : "#\(name)"
  }

  /// The decisions log's lines dated on or after `since`: "## YYYY-MM-DD" headings, then
  /// `- [종류] 요약 — 작성자 · #채널 · 링크` (DecisionLogText.formatEntry). `channelNames`: id → name, for the older
  /// lines that name the channel as a mention.
  public static func slackItems(_ doc: String, since: String, channelNames: [String: String] = [:]) -> (items: [WorkItem], apps: Int) {
    var day = ""
    var items: [WorkItem] = []
    var apps = 0
    for line in jsSplit(doc, "\n") {
      if jsStartsWith(line, "## ") {
        let d = jsTrim(jsSlice(line, 3))
        day = isDay(d) ? d : ""
        continue
      }
      guard !day.isEmpty, day >= since, jsStartsWith(line, "- ["), let close = line.range(of: "] ") else { continue }
      let kind = String(line[line.index(line.startIndex, offsetBy: 3)..<close.lowerBound])
      guard let state = slackKinds[kind], let dash = line.range(of: " — ", options: .backwards), dash.lowerBound >= close.upperBound
      else { continue }
      let summary = oneLine(String(line[close.upperBound..<dash.lowerBound]))
      let parts = jsSplit(String(line[dash.upperBound...]), " · ")
      guard parts.count >= 3, let url = parts.last, jsStartsWith(url, "http") else { continue }
      let author = jsTrim(parts[0..<(parts.count - 2)].joined(separator: " · "))
      if author.isEmpty || isApp(author) {
        apps += author.isEmpty ? 0 : 1
        continue
      }
      let written = jsTrim(parts[parts.count - 2])
      let place = channelPlace(written, names: channelNames)
      let channel = Permalink.channel(fromLink: jsTrim(url)) ?? channelMention.exec(written)?[1]
      items.append(WorkItem(state: state, actor: author, title: summary, place: place, day: day, url: jsTrim(url), channel: channel))
    }
    return (items, apps)
  }

  // MARK: people

  /// The owner, registered without an entry: the name the bot speaks as, and the spellings the bot knows (gh's login,
  /// the Slack name set at setup).
  public struct Owner: Sendable, Equatable {
    public var name: String
    public var spellings: [String]

    public init(name: String, spellings: [String]) {
      self.name = name
      self.spellings = spellings
    }
  }

  /// workStatus.people, then every project's members: "이름: 별칭, 별칭" (or just "이름"). The name is the spelling
  /// shown and one of the person's spellings; every spelling is matched without case; a name given again (in another
  /// project, say) is the same person, its spellings added. The owner joins the entry that has their name or one of
  /// their spellings, else comes first under their own name.
  public struct People: Sendable {
    var names: [String: String] = [:]
    /// The registered names: the owner's (when no entry has it), then the config's order.
    public private(set) var registered: [String] = []

    public init(_ entries: [String], owner: Owner? = nil) {
      var list: [(name: String, aliases: [String])] = []
      for e in entries {
        guard let (name, aliases) = PersonEntry.parse(e) else { continue }
        if let i = list.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) {
          list[i].aliases += aliases
        } else {
          list.append((name, aliases))
        }
      }
      if let owner, !jsTrim(owner.name).isEmpty {
        let mine = Set(([owner.name] + owner.spellings).map { jsTrim($0).lowercased() })
        if let i = list.firstIndex(where: { e in ([e.name] + e.aliases).contains { mine.contains($0.lowercased()) } }) {
          list[i].aliases += owner.spellings
        } else {
          list.insert((jsTrim(owner.name), owner.spellings), at: 0)
        }
      }
      var aliases: [(String, String)] = []
      for e in list {
        names[e.name.lowercased()] = e.name
        registered.append(e.name)
        aliases += e.aliases.map { (jsTrim($0).lowercased(), e.name) }
      }
      // A person's own name beats someone else's alias; between aliases, the first entry wins.
      for (alias, name) in aliases where !alias.isEmpty && names[alias] == nil { names[alias] = name }
    }

    /// The registered name a spelling stands for.
    public func name(_ spelling: String) -> String? { names[jsTrim(spelling).lowercased()] }
  }

  /// One registered person and their lines: open work first, then the rest, each newest first.
  public struct Person: Sendable, Equatable {
    public var name: String
    public var items: [WorkItem]
    /// Older lines left out (beyond maxDonePerPerson).
    public var omitted: Int
  }

  /// A spelling no entry names: how many lines it had in the window, and its newest day.
  public struct Unregistered: Sendable, Equatable {
    public var name: String
    public var lines: Int
    public var lastDay: String

    public init(name: String, lines: Int, lastDay: String) {
      self.name = name
      self.lines = lines
      self.lastDay = lastDay
    }
  }

  static func newestFirst(_ a: WorkItem, _ b: WorkItem) -> Bool {
    if a.day != b.day { return a.day > b.day }
    let sa = WorkItem.State.allCases.firstIndex(of: a.state) ?? 0
    let sb = WorkItem.State.allCases.firstIndex(of: b.state) ?? 0
    if sa != sb { return sa < sb }
    return a.place.utf8.lexicographicallyPrecedes(b.place.utf8)
  }

  /// The registered people in the config's order, each with their status lines (a person with none is listed too), and
  /// the spellings no entry names (most lines first, then the newest, then the spelling).
  public static func group(_ items: [WorkItem], people: People) -> (people: [Person], unregistered: [Unregistered]) {
    var mine: [String: [WorkItem]] = [:]
    var others: [String: Unregistered] = [:]
    for it in items where it.state.inStatus {
      if let name = people.name(it.actor) {
        mine[name.lowercased(), default: []].append(it)
        continue
      }
      let key = jsTrim(it.actor).lowercased()
      var u = others[key] ?? Unregistered(name: jsTrim(it.actor), lines: 0, lastDay: it.day)
      u.lines += 1
      if it.day > u.lastDay { u.lastDay = it.day }
      others[key] = u
    }
    let registered = people.registered.map { person($0, mine[$0.lowercased()] ?? []) }
    let unregistered = others.values.sorted { a, b in
      if a.lines != b.lines { return a.lines > b.lines }
      if a.lastDay != b.lastDay { return a.lastDay > b.lastDay }
      return a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
    }
    return (registered, unregistered)
  }

  /// A person with their lines: open work first, then the newest maxDonePerPerson of the rest.
  static func person(_ name: String, _ all: [WorkItem]) -> Person {
    let open = all.filter(\.state.inProgress).sorted(by: newestFirst)
    let rest = all.filter { !$0.state.inProgress }.sorted(by: newestFirst)
    return Person(name: name, items: open + Array(rest.prefix(maxDonePerPerson)), omitted: max(0, rest.count - maxDonePerPerson))
  }

  /// One part of the status by project: a project, or 팀 전체 (`project` nil).
  public struct Group: Sendable, Equatable {
    public var project: String?
    /// The project's repos and channels ("#name", or the id when no name is known) as configured.
    public var repos: [String]
    public var channels: [String]
    /// The project's members, by their registered names.
    public var members: [String]
    public var people: [Person]

    public init(project: String?, repos: [String] = [], channels: [String] = [], members: [String] = [], people: [Person]) {
      self.project = project
      self.repos = repos
      self.channels = channels
      self.members = members
      self.people = people
    }
  }

  /// The status by project, in the config's order ([] without projects). A line is every project's whose repos have
  /// its repo or whose channels have its channel. A project lists its members, even with nothing, then the other
  /// registered people with lines there. 팀 전체 comes last when it has anyone: the people with lines of no project, and
  /// the registered people listed nowhere else (so everyone is somewhere).
  public static func groups(
    _ items: [WorkItem], people: People, projects: [Config.Project], channelNames: [String: String] = [:]
  ) -> [Group] {
    guard !projects.isEmpty else { return [] }
    let status = items.filter(\.state.inStatus)
    var inProject = Array(repeating: false, count: status.count)
    var listed = Set<String>()
    var out: [Group] = []
    for p in projects {
      let repos = Set(p.repos.map { jsTrim($0).lowercased() })
      let channels = Set(p.channels.map { jsTrim($0).uppercased() })
      var mine: [String: [WorkItem]] = [:]
      for (i, it) in status.enumerated() {
        let hit = it.repo.map { repos.contains($0.lowercased()) } == true || it.channel.map { channels.contains($0.uppercased()) } == true
        guard hit else { continue }
        inProject[i] = true
        if let name = people.name(it.actor) { mine[name.lowercased(), default: []].append(it) }
      }
      var members: [String] = []
      for m in p.members {
        guard let e = PersonEntry.parse(m), let name = people.name(e.name), !members.contains(name) else { continue }
        members.append(name)
      }
      let others = people.registered.filter { !members.contains($0) && mine[$0.lowercased()] != nil }
      let names = members + others
      names.forEach { listed.insert($0.lowercased()) }
      out.append(Group(
        project: p.name, repos: p.repos, channels: p.channels.map { channelLabel($0, names: channelNames) }, members: members,
        people: names.map { person($0, mine[$0.lowercased()] ?? []) }))
    }
    var rest: [String: [WorkItem]] = [:]
    for (i, it) in status.enumerated() where !inProject[i] {
      if let name = people.name(it.actor) { rest[name.lowercased(), default: []].append(it) }
    }
    let names = people.registered.filter { rest[$0.lowercased()] != nil || !listed.contains($0.lowercased()) }
    if !names.isEmpty { out.append(Group(project: nil, people: names.map { person($0, rest[$0.lowercased()] ?? []) })) }
    return out
  }

  // MARK: work-status.md and the JSON

  /// What the header says about the sources.
  public struct Sources: Sendable, Equatable {
    public var days: Int
    public var since: String
    public var repos: Int
    public var failedRepos: [String]
    public var slackLines: Int
    public var appLines: Int
    /// Lines left out by the egress filter.
    public var filtered: Int

    public init(days: Int, since: String, repos: Int, failedRepos: [String] = [], slackLines: Int, appLines: Int, filtered: Int = 0) {
      self.days = days
      self.since = since
      self.repos = repos
      self.failedRepos = failedRepos
      self.slackLines = slackLines
      self.appLines = appLines
      self.filtered = filtered
    }
  }

  /// One line: `- [상태] 사람 · 무엇 (자세히) — 어디 · 날짜 · 링크`.
  public static func line(_ it: WorkItem, person: String) -> String {
    "- [\(it.state.label)] \(person) · \(it.title)\(it.detail.map { " (\($0))" } ?? "") — \(it.place) · \(it.day) · \(it.url)"
  }

  /// The body (everything but the 정리 time): what decides whether the file changed. With `groups` (projects
  /// configured), by project; else one list of `people`.
  public static func body(_ people: [Person], _ s: Sources, groups: [Group] = []) -> String {
    var out: [String] = []
    out.append("누가 무엇을 했고 무엇이 진행 중인지, 출처의 상태를 그대로 옮겼어요. 각 줄의 링크가 근거이고, 근거와 다르면 근거가 맞아요.")
    out.append("정리한 뒤에 바뀐 것은 빠져 있을 수 있어요. 답할 때는 날짜를 같이 말하고, 지금 상태가 중요하면 링크로 확인해요.")
    out.append("형식: `- [상태] 사람 · 무엇 (자세히) — 어디 · 날짜 · 링크`")
    out.append(
      "상태: 진행 중·초안 = 열린 PR · 끝남 = 머지된 PR · 리뷰 = 그 사람이 남긴 PR 리뷰(봇이 올림 = 봇이 그 계정으로 올린 리뷰) · 할일·결정·변경 = Slack에서 정리한 말(진행 여부는 원문을 확인)")
    out.append(
      "등록한 사람만 있어요(다른 사람의 일은 knowledge/decisions.md와 knowledge/history/*/prs에서 찾아요). 사람마다 지난 기록은 knowledge/team/<이름>/<YYYY-MM>.md에 달마다 쌓여요.")
    if !groups.isEmpty {
      out.append(
        "프로젝트별로 나눴어요: 프로젝트의 레포 PR과 채널의 Slack 줄이 그 프로젝트에 있어요(두 프로젝트에 넣은 레포·채널이면 둘 다에). 어느 프로젝트에도 없는 줄과 다른 곳에 없는 사람은 '팀 전체'에 있어요.")
    }
    if !s.failedRepos.isEmpty {
      out.append("못 읽은 레포: \(s.failedRepos.joined(separator: ", ")) — 이 레포의 PR은 빠져 있어요.")
    }
    if people.isEmpty {
      out.append("")
      out.append("등록한 사람이 없어요.")
    }
    func section(_ p: Person, _ heading: String) {
      out.append("")
      out.append("\(heading) \(p.name)")
      if p.items.isEmpty { out.append("- 최근 \(s.days)일 동안 활동 없음") }
      out += p.items.map { line($0, person: p.name) }
      if p.omitted > 0 { out.append("- (이전 활동 \(p.omitted)개는 줄였어요)") }
    }
    if groups.isEmpty {
      for p in people { section(p, "##") }
    }
    for g in groups {
      out.append("")
      if let name = g.project {
        out.append("## 프로젝트: \(name)")
        var about: [String] = []
        if !g.repos.isEmpty { about.append("레포 \(g.repos.joined(separator: ", "))") }
        if !g.channels.isEmpty { about.append("채널 \(g.channels.joined(separator: ", "))") }
        if !g.members.isEmpty { about.append("팀원 \(g.members.joined(separator: ", "))") }
        out.append(about.isEmpty ? "레포·채널·팀원을 아직 넣지 않은 프로젝트예요." : about.joined(separator: " · "))
      } else {
        out.append("## 팀 전체")
        out.append("어느 프로젝트에도 넣지 않은 레포·채널의 줄과, 다른 곳에 없는 사람이에요.")
      }
      if g.people.isEmpty {
        out.append("- 최근 \(s.days)일 동안 활동 없음")
      }
      for p in g.people { section(p, "###") }
    }
    return out.joined(separator: "\n") + "\n"
  }

  /// The whole file: title, the 정리 line (when the body last changed), the body.
  public static func markdown(body: String, _ s: Sources, at: String) -> String {
    let prs = s.repos == 0 ? "PR: 레포 없음" : "PR: 레포 \(s.repos)개"
    return "# 진행 현황\n\n정리: \(at) · 최근 \(s.days)일(\(s.since)부터) · \(prs) · Slack: 결정 기록에서 사람이 쓴 할일·결정·변경\n\(body)"
  }

  /// state/work-status.json: what the dashboard shows. `people` (every registered person with all their lines) stays
  /// for the counts; `groups` is there only with projects (an older app reads `people`).
  public static func json(
    _ people: [Person], unregistered: [Unregistered], _ s: Sources, checkedAt: Int, changedAt: Int, bodySha: String, mark: String,
    groups: [Group] = []
  ) -> JSONValue {
    var o = JSObject()
    o["v"] = 1
    o["enabled"] = true
    o["checkedAt"] = .number(Double(checkedAt))
    o["changedAt"] = .number(Double(changedAt))
    o["bodySha"] = .string(bodySha)
    o["mark"] = .string(mark)
    o["days"] = .number(Double(s.days))
    o["since"] = .string(s.since)
    o["repos"] = .number(Double(s.repos))
    o["failedRepos"] = .array(s.failedRepos.map { .string($0) })
    o["slackLines"] = .number(Double(s.slackLines))
    o["appLines"] = .number(Double(s.appLines))
    o["filtered"] = .number(Double(s.filtered))
    func person(_ p: Person) -> JSONValue {
      var po = JSObject()
      po["name"] = .string(p.name)
      po["omitted"] = .number(Double(p.omitted))
      po["items"] = .array(p.items.map { it in
        var io = JSObject()
        io["state"] = .string(it.state.rawValue)
        io["label"] = .string(it.state.label)
        io["title"] = .string(it.title)
        if let d = it.detail { io["detail"] = .string(d) }
        io["place"] = .string(it.place)
        io["day"] = .string(it.day)
        io["url"] = .string(it.url)
        return .object(io)
      })
      return .object(po)
    }
    o["people"] = .array(people.map(person))
    if !groups.isEmpty {
      o["groups"] = .array(groups.map { g in
        var go = JSObject()
        go["project"] = g.project.map { .string($0) } ?? .null
        go["repos"] = .array(g.repos.map { .string($0) })
        go["channels"] = .array(g.channels.map { .string($0) })
        go["members"] = .array(g.members.map { .string($0) })
        go["people"] = .array(g.people.map(person))
        return .object(go)
      })
    }
    o["unregistered"] = .array(unregistered.map { u in
      var uo = JSObject()
      uo["name"] = .string(u.name)
      uo["lines"] = .number(Double(u.lines))
      uo["lastDay"] = .string(u.lastDay)
      return .object(uo)
    })
    return .object(o)
  }

  // MARK: the monthly records (knowledge/team/<이름>/<YYYY-MM>.md)

  /// A person's folder name: letters, digits, spaces and "-_." kept, anything else "-", no leading dot.
  public static func folder(_ name: String) -> String {
    var s = String(jsTrim(name).map { $0.isLetter || $0.isNumber || " -_.".contains($0) ? $0 : "-" })
    while s.hasPrefix(".") { s.removeFirst() }
    return s.isEmpty ? "-" : s
  }

  /// One record line: `- 날짜 [종류] 무엇 (자세히) — 어디 · 링크`.
  public static func recordLine(_ it: WorkItem) -> String {
    "- \(it.day) [\(it.state.label)] \(it.title)\(it.detail.map { " (\($0))" } ?? "") — \(it.place) · \(it.url)"
  }

  private static let recordRe = JSRegex(#"^- (\d{4}-\d{2}-\d{2}) \[([^\]\n]+)\] .* · (\S+)$"#)

  /// What makes two record lines one event: its day, kind and link (a newer wording of it replaces the older).
  static func recordKey(_ line: String) -> String? {
    guard let m = recordRe.exec(line), let d = m[1], let k = m[2], let u = m[3] else { return nil }
    return "\(d) \(k) \(u)"
  }

  /// A month's record with `lines` merged in: newest day first; a line already there stays unless a line of the same
  /// event replaces it; a line the record cannot read (the owner's own) is kept at the end.
  public static func record(existing: String?, name: String, month: String, lines: [String]) -> String {
    var byKey: [String: String] = [:]
    var unread: [String] = []
    for l in jsSplit(existing ?? "", "\n") where jsStartsWith(l, "- ") {
      if let k = recordKey(l) { byKey[k] = l } else { unread.append(l) }
    }
    for l in lines { if let k = recordKey(l) { byKey[k] = l } }
    let sorted = byKey.values.sorted { a, b in
      let da = jsSlice(a, 2, 12)
      let db = jsSlice(b, 2, 12)
      if da != db { return da > db }
      return a.utf8.lexicographicallyPrecedes(b.utf8)
    }
    let head = [
      "# \(name) · \(month)", "",
      "\(name)의 \(month) 기록이에요. 봇이 PR과 Slack 결정 기록에서 모아 쌓고, 이미 있는 줄은 지우지 않아요.",
      "형식: `- 날짜 [종류] 무엇 (자세히) — 어디 · 링크` · 열림·끝남 = 그 사람이 연 PR, 머지된 PR · 리뷰 = 그 사람이 남긴 PR 리뷰 · 할일·결정·변경 = Slack에서 정리한 말",
      "",
    ]
    return (head + sorted + unread).joined(separator: "\n") + "\n"
  }

  // MARK: small helpers

  /// One line, whitespace collapsed.
  static func oneLine(_ s: String) -> String { jsTrim(Knowledge.collapse(s)) }

  private static let dayRe = JSRegex(#"^\d{4}-\d{2}-\d{2}$"#)
  static func isDay(_ s: String) -> Bool { dayRe.test(s) }

  /// The local day of an ISO time, or nil.
  static func day(_ iso: String?, _ timeZone: TimeZone) -> String? {
    guard let iso, !iso.isEmpty, let ms = jsDateParseISO(iso, timeZone: timeZone), ms.isFinite else { return nil }
    return day(ms: Int(ms), timeZone)
  }

  /// The local day of a time in ms.
  public static func day(ms: Int, _ timeZone: TimeZone) -> String {
    let p = jsLocalParts(ms, timeZone: timeZone)
    return "\(p.year)-\(jsPadStart(String(p.month), 2, "0"))-\(jsPadStart(String(p.day), 2, "0"))"
  }

  /// "YYYY-MM-DD HH:mm", local.
  public static func minute(ms: Int, _ timeZone: TimeZone) -> String {
    let p = jsLocalParts(ms, timeZone: timeZone)
    return "\(day(ms: ms, timeZone)) \(jsPadStart(String(p.hours), 2, "0")):\(jsPadStart(String(p.minutes), 2, "0"))"
  }
}

/// The pass behind KnowledgeService.maybeBuildWorkStatus.
@BotActor
public final class WorkStatus {
  public let ctx: KnowledgeContext
  let runner: any HistoryRunner
  let store: JsonStore
  let log: @Sendable (String) -> Void
  private var running = false
  private var ranThisProcess = false
  /// gh's signed-in login (the owner's), asked once per process; nil until gh answered.
  private var ownerLogin: String?

  public init(ctx: KnowledgeContext, runner: any HistoryRunner, log: @escaping @Sendable (String) -> Void = { Log.write("work", $0) }) {
    self.ctx = ctx
    self.runner = runner
    self.log = log
    store = JsonStore("work-status.json", dir: ctx.paths.stateDir) { ["v": 1] }
  }

  var cfg: Config.WorkStatus { ctx.cfg.workStatus }
  public var markdownPath: String { JSPath.join(ctx.knowledgeDir, WorkStatusText.file) }

  /// What a change of makes the pass run at once: the window, the people (the owner's names too), the repos and the
  /// projects.
  var mark: String {
    let owner = [ctx.cfg.principal.name, ctx.env["APPROVER_NAME"] ?? ""]
    var parts = [String(cfg.days)] + cfg.people + owner + ["--"] + ctx.cfg.repos.map { "\($0.name)=\($0.slug)" }
    for p in ctx.cfg.projects {
      parts += ["--", p.name, p.repos.joined(separator: ","), p.channels.joined(separator: ","), p.members.joined(separator: "\t")]
    }
    return sha256Hex(parts.joined(separator: "\n"))
  }

  /// One pass when due (`force`: now); returns at once while one runs; never throws. `secrets`: the known secret values
  /// (a line holding one is left out).
  public func maybeRun(secrets: [String] = [], force: Bool = false) async {
    if running { return }
    running = true
    defer { running = false }
    let st = store.read().objectValue ?? JSObject()
    guard cfg.enabled else {
      if FS.exists(markdownPath) {
        FS.rm(markdownPath)
        log("진행 현황을 꺼서 \(WorkStatusText.file)을 지웠어요")
      }
      if st["enabled"]?.boolValue != false { try? store.write(["v": 1, "enabled": false]) }
      return
    }
    let now = ctx.clock.nowMs()
    let last = st["checkedAt"]?.numberValue ?? 0
    let due =
      force || !ranThisProcess || st["mark"]?.stringValue != mark || !FS.exists(markdownPath) || last > Double(now)
      || Double(now) - last >= Double(cfg.intervalMin * 60_000)
    guard due else { return }
    ranThisProcess = true
    await run(now: now, previous: st, secrets: secrets)
  }

  func run(now: Int, previous st: JSObject, secrets: [String]) async {
    let tz = ctx.timeZone
    let days = min(max(cfg.days, 1), WorkStatusText.maxDays)
    let since = WorkStatusText.day(ms: now - days * 86_400_000, tz)
    let ask = WorkStatusText.day(ms: now - (days + 1) * 86_400_000, TimeZone(identifier: "UTC")!)
    let bot = botReviews()
    let owner = await owner()
    var items: [WorkItem] = []
    var failed: [String] = []
    for repo in ctx.cfg.repos {
      do {
        let out = try await runner.run("gh", WorkStatusText.prArgs(slug: repo.slug, since: ask), timeoutMs: 60_000)
        items += try WorkStatusText.prItems(
          out, repo: repo.name, slug: repo.slug, since: since, timeZone: tz, botReviews: bot, ownerLogin: ownerLogin)
      } catch {
        failed.append(repo.name)
        log("\(repo.name) PR을 못 읽었어요: \(jsSlice(jsMessage(error), 0, 200))")
      }
    }
    var slack = 0
    var apps = 0
    let channels = channelNames()
    for doc in slackDocs(since: since) {
      let r = WorkStatusText.slackItems(doc, since: since, channelNames: channels)
      items += r.items
      slack += r.items.count
      apps += r.apps
    }
    // The egress filter (as the hub's copies have it: NFC text, NFC terms): a line with a known secret or a private
    // term goes nowhere.
    let terms = ctx.privateTerms().map { $0.precomposedStringWithCanonicalMapping }
    let before = items.count
    items = items.filter {
      Egress.problem(WorkStatusText.line($0, person: $0.actor).precomposedStringWithCanonicalMapping, secrets: secrets, privateTerms: terms) == nil
    }
    let roster = WorkStatusText.People(cfg.people + ctx.cfg.projects.flatMap(\.members), owner: owner)
    let (people, unregistered) = WorkStatusText.group(items, people: roster)
    let groups = WorkStatusText.groups(items, people: roster, projects: ctx.cfg.projects, channelNames: channels)
    let sources = WorkStatusText.Sources(
      days: days, since: since, repos: ctx.cfg.repos.count, failedRepos: failed, slackLines: slack, appLines: apps,
      filtered: before - items.count)
    let body = WorkStatusText.body(people, sources, groups: groups)
    let sha = sha256Hex(body)
    var changedAt = Int(st["changedAt"]?.numberValue ?? 0)
    if sha != st["bodySha"]?.stringValue || !FS.exists(markdownPath) {
      do {
        try Knowledge.writeIfChanged(markdownPath, WorkStatusText.markdown(body: body, sources, at: WorkStatusText.minute(ms: now, tz)))
        changedAt = now
        let open = people.reduce(0) { $0 + $1.items.filter(\.state.inProgress).count }
        var parts = ["진행 현황: 등록한 사람 \(people.count)명", "진행 중 \(open)", "Slack \(slack)줄"]
        if !groups.isEmpty { parts.insert("프로젝트 \(ctx.cfg.projects.count)개", at: 1) }
        if !unregistered.isEmpty { parts.append("등록 안 된 이름 \(unregistered.count)개") }
        if !failed.isEmpty { parts.append("못 읽은 레포 \(failed.count)개") }
        if sources.filtered > 0 { parts.append("걸러 낸 줄 \(sources.filtered)개") }
        log(parts.joined(separator: " · "))
      } catch {
        log("\(WorkStatusText.file)을 쓰지 못했어요: \(jsSlice(jsMessage(error), 0, 200))")
        return
      }
    }
    let records = writeRecords(items, roster: roster)
    if records > 0 { log("팀원 기록: 파일 \(records)개 갱신") }
    try? store.write(
      WorkStatusText.json(
        people, unregistered: unregistered, sources, checkedAt: now, changedAt: changedAt, bodySha: sha, mark: mark, groups: groups))
  }

  /// The owner (WorkStatusText.Owner): the configured principal's name, else the Slack name set at setup, else the
  /// login; their spellings are that Slack name and gh's signed-in login (as the review poster asks it; only with repos
  /// to read, where a login means anything). Nil when the bot knows none of them.
  func owner() async -> WorkStatusText.Owner? {
    if ownerLogin == nil, !ctx.cfg.repos.isEmpty, let out = try? await runner.run("gh", ["api", "user", "--jq", ".login"], timeoutMs: 60_000) {
      let login = jsTrim(out)
      if !login.isEmpty && !login.contains(where: \.isWhitespace) { ownerLogin = login }
    }
    let slackName = jsTrim(ctx.env["APPROVER_NAME"] ?? "")
    let configured = jsTrim(ctx.cfg.principal.name)
    let name = !configured.isEmpty ? configured : !slackName.isEmpty ? slackName : (ownerLogin ?? "")
    guard !name.isEmpty else { return nil }
    return .init(name: name, spellings: [slackName, ownerLogin ?? ""].filter { !$0.isEmpty })
  }

  /// Merges this pass's events into each registered person's month files; how many files changed.
  func writeRecords(_ items: [WorkItem], roster: WorkStatusText.People) -> Int {
    var files: [String: (name: String, month: String, lines: [String])] = [:]
    for it in items where it.state.inRecord {
      guard let name = roster.name(it.actor) else { continue }
      let month = jsSlice(it.day, 0, 7)
      let path = JSPath.join(ctx.knowledgeDir, WorkStatusText.teamDir, WorkStatusText.folder(name), "\(month).md")
      files[path, default: (name, month, [])].lines.append(WorkStatusText.recordLine(it))
    }
    var changed = 0
    for path in files.keys.sorted() {
      guard let f = files[path] else { continue }
      let text = WorkStatusText.record(existing: try? FS.readText(path), name: f.name, month: f.month, lines: f.lines)
      do {
        if try Knowledge.writeIfChanged(path, text) { changed += 1 }
      } catch {
        log("팀원 기록을 쓰지 못했어요 (\(f.name) \(f.month)): \(jsSlice(jsMessage(error), 0, 200))")
      }
    }
    return changed
  }

  /// The reviews the bot posted under the owner's account (state/reviews.json): botKey → when each was posted. A
  /// job recorded as posted with a note is one the owner had already approved himself (nothing was posted).
  func botReviews() -> [String: [Double]] {
    guard let text = try? FS.readText(JSPath.join(ctx.paths.stateDir, "reviews.json")), let v = try? JSONParser.parse(text) else { return [:] }
    var out: [String: [Double]] = [:]
    for j in v["jobs"]?.arrayValue ?? [] {
      guard j["status"]?.stringValue == "posted", j["githubUrl"]?.stringValue != nil, (j["note"]?.stringValue ?? "").isEmpty,
        let repo = j["repo"]?.stringValue, let n = j["number"]?.intValue, let at = j["finishedAt"]?.numberValue
      else { continue }
      out[WorkStatusText.botKey(repo, n), default: []].append(at)
    }
    return out
  }

  /// trigger.channelNames (id → name; setup saves it for the app, the bot's config type does not carry it).
  func channelNames() -> [String: String] {
    guard let text = try? FS.readText(ctx.paths.configFile), let v = try? JSONParser.parse(text),
      let o = v["trigger"]?["channelNames"]?.objectValue
    else { return [:] }
    var out: [String: String] = [:]
    for k in o.keys { if let s = o[k]?.stringValue { out[k] = s } }
    return out
  }

  /// decisions.md, and the archived months the window reaches (archive/YYYY-MM.md).
  func slackDocs(since: String) -> [String] {
    var docs: [String] = []
    if let d = try? FS.readText(JSPath.join(ctx.knowledgeDir, "decisions.md")) { docs.append(d) }
    let archive = JSPath.join(ctx.knowledgeDir, "archive")
    let first = jsSlice(since, 0, 7)
    for name in (try? Knowledge.readdir(archive)) ?? [] where jsEndsWith(name, ".md") && jsSlice(name, 0, 7) >= first {
      if let d = try? FS.readText(JSPath.join(archive, name)) { docs.append(d) }
    }
    return docs
  }
}
