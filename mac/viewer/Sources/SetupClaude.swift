// 시작하기 with Claude: the first-time setup that Claude fills in and the owner confirms. The app asks the bot's `onboard`
// commands and shows what they say; it writes nothing itself (시작 still sends the save tool's one init request, then the
// preset patch, and the secret save only for a token typed on the page).
//
//   slackme-bot onboard status   --data-root <D>   fast, no model: the owner's Claude Code (installed, logged in), the
//                                                  bot's own Claude (a login of its own, or a token it sees), gh
//   slackme-bot onboard discover --data-root <D>   ~30–90 s: one Claude run over the owner's claude.ai Slack connector
//                                                  (profile, channels) plus a scan of this Mac's git repos
//   slackme-bot onboard login    --data-root <D>   the bot's own Claude login, approved in the browser (up to ~5 min)
//   slackme-bot onboard channel  --data-root <D> <link-or-id> …   the names of pasted channels (Channels.swift; 90 s)
//
// Each prints ONE JSON line on stdout and exits 0 (a soft failure is "ok": false with "error"); progress goes to stderr.
// A slackme-bot without `onboard` (an older build) or the node engine leaves the manual path, exactly as before.

import AppKit
import SwiftUI

// MARK: - The contract (lenient readers: a missing, null or odd field is "not known", never a failure)

private func text(_ v: Any?) -> String? {
  guard let s = v as? String else { return nil }
  let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
  return t.isEmpty ? nil : t
}

private func flag(_ v: Any?) -> Bool { (v as? Bool) ?? false }

/// `onboard status`: {"ok":true,"claude":{"path","version","user":{"loggedIn","authMethod","email"},"bot":{"loggedIn",
/// "authMethod","token"}},"gh":{"path","loggedIn"}} — the bot's login sits inside "claude", beside the owner's.
struct OnboardStatus: Equatable {
  /// The owner's Claude Code (discover runs as the owner, over the owner's claude.ai connectors).
  var claudePath: String?
  var claudeVersion: String?
  var userLoggedIn = false
  var userAuth: String?
  var userEmail: String?
  /// The bot's own Claude: a login of its own, or a token (.env) it sees.
  var botLoggedIn = false
  var botAuth: String?
  var botToken = false
  var ghPath: String?
  var ghLoggedIn = false

  var botConnected: Bool { botLoggedIn || botToken }
  /// "2.1.346" of "2.1.346 (Claude Code)".
  var version: String? { claudeVersion?.split(separator: " ").first.map(String.init) }

  static func parse(_ reply: [String: Any]) -> OnboardStatus? {
    guard reply["ok"] as? Bool == true else { return nil }
    let c = reply["claude"] as? [String: Any] ?? [:], u = c["user"] as? [String: Any] ?? [:]
    // "claude"."bot" is the contract (slackme-bot onboard status); a top-level "bot" is read only when that is absent.
    let b = (c["bot"] as? [String: Any]) ?? (reply["bot"] as? [String: Any]) ?? [:], g = reply["gh"] as? [String: Any] ?? [:]
    var s = OnboardStatus()
    s.claudePath = text(c["path"])
    s.claudeVersion = text(c["version"])
    s.userLoggedIn = flag(u["loggedIn"])
    s.userAuth = text(u["authMethod"])
    s.userEmail = text(u["email"])
    s.botLoggedIn = flag(b["loggedIn"])
    s.botAuth = text(b["authMethod"])
    s.botToken = flag(b["token"])
    s.ghPath = text(g["path"])
    s.ghLoggedIn = flag(g["loggedIn"])
    return s
  }
}

struct OnboardProfile: Equatable {
  var userId: String?
  var name: String?
  var realName: String?
  var title: String?
  var teamUrl: String?
}

struct OnboardChannel: Equatable {
  var id: String
  var name: String
  var link: String?
  var reason: String
  var suggested: Bool
}

struct OnboardRepo: Equatable {
  /// https://github.com/owner/repo
  var url: String
  var localPath: String?
  var reason: String
  var suggested: Bool
}

/// `onboard discover`: {"ok":true,"profile":{"userId","name","realName","title","teamUrl"}|null,"channels":[{"id","name",
/// "link","reason","suggested"}],"repos":[{"url","localPath","reason","suggested"}],"problems":["…"]}. Only what the save
/// tool's init accepts gets through (it refuses the whole request on one bad item): channel ids C…/G…, GitHub repos
/// (normalised), each once.
struct OnboardDiscovery: Equatable {
  var profile: OnboardProfile?
  var channels: [OnboardChannel] = []
  var repos: [OnboardRepo] = []
  var problems: [String] = []

  static func parse(_ reply: [String: Any]) -> OnboardDiscovery? {
    guard reply["ok"] as? Bool == true else { return nil }
    var d = OnboardDiscovery()
    if let p = reply["profile"] as? [String: Any] {
      let prof = OnboardProfile(userId: text(p["userId"]), name: text(p["name"]), realName: text(p["realName"]), title: text(p["title"]), teamUrl: text(p["teamUrl"]))
      d.profile = prof == OnboardProfile() ? nil : prof
    }
    for case let c as [String: Any] in reply["channels"] as? [Any] ?? [] {
      guard let id = text(c["id"])?.uppercased(), SetupAssist.isChannelId(id), !d.channels.contains(where: { $0.id == id }) else { continue }
      var name = text(c["name"]) ?? ""
      while name.hasPrefix("#") { name.removeFirst() }
      name = name.trimmingCharacters(in: .whitespaces)
      d.channels.append(OnboardChannel(id: id, name: name.isEmpty ? id : name, link: text(c["link"]), reason: text(c["reason"]) ?? "", suggested: flag(c["suggested"])))
    }
    for case let r as [String: Any] in reply["repos"] as? [Any] ?? [] {
      guard let url = text(r["url"]).flatMap(SetupAssist.repoURL), !d.repos.contains(where: { $0.url == url }) else { continue }
      d.repos.append(OnboardRepo(url: url, localPath: text(r["localPath"]), reason: text(r["reason"]) ?? "", suggested: flag(r["suggested"])))
    }
    d.problems = (reply["problems"] as? [Any] ?? []).compactMap(text)
    return d
  }
}

/// `onboard login`: {"ok":true,"bot":{"loggedIn":true,"authMethod"}} | {"ok":false,"error"}.
enum OnboardLogin {
  /// nil: the bot is logged in now; else why not.
  static func failure(_ reply: [String: Any]) -> String? {
    guard reply["ok"] as? Bool == true else { return text(reply["error"]) ?? "연결하지 못했어요" }
    if let b = reply["bot"] as? [String: Any], !flag(b["loggedIn"]) { return "로그인이 끝나지 않았어요 · 다시 눌러 주세요" }
    return nil
  }
}

/// What the app knows about the bot's own Claude.
enum ClaudeLinkState: Equatable {
  /// Not asked yet, or the first answer is on its way.
  case unknown
  /// This bot has no `onboard` (an older build, the node engine): only a token in .env counts, as before.
  case unsupported
  /// `onboard status` answered with an error (or not at all).
  case failed(String)
  case known(OnboardStatus)
}

/// One line of the 준비 card: the value (with its level) and what to do about it.
struct ReadyLine: Equatable {
  var value: String
  var level: Level
  var detail = ""
}

/// One channel on the page: found by Claude or pasted, with its switches (Channels.swift).
struct SetupChannelItem: Equatable, Identifiable {
  let id: String
  /// "" (or the id) while not known.
  var name: String
  var reason: String
  /// Its link (or its workspace's address, from the bot): where init's workspaceUrl comes from.
  var link: String?
  var suggested: Bool
  /// 부르면 답해요 · 질문에도 답해요 · 결정을 모아요: a suggested one starts as a new channel, the other candidates off.
  var on: ChannelSwitches
  /// Pasted on this page: its link's workspace comes before Claude's.
  var typed = false
  /// As the shared row shows it.
  var row: ChannelEntry { ChannelEntry(id: id, name: ChannelRules.cleanName(name, id: id), on: on) }
}

/// One found (or the team's preset) repo on the page, ticked or not.
struct SetupRepoItem: Equatable, Identifiable {
  /// https://github.com/owner/repo
  let url: String
  var reason: String
  var localPath: String?
  var suggested: Bool
  var checked: Bool
  var id: String { url }
  /// owner/repo
  var slug: String { url.hasPrefix(SetupAssist.github) ? String(url.dropFirst(SetupAssist.github.count)) : url }
}

// MARK: - The page's rules (pure, --selftest)

enum SetupAssist {
  static let connectorsURL = URL(string: "https://claude.ai/settings/connectors")!
  static let claudeCodeURL = URL(string: "https://docs.claude.com/en/docs/claude-code")!
  static let github = "https://github.com/"
  /// GitHub's ssh user and host, put together here: written out it reads as a mail address to the release privacy gate.
  static let gitAt = ["git", "github.com"].joined(separator: "@")
  static let privacy = "Claude가 내 Slack 프로필과 최근 대화가 오간 채널을 읽기만 해요. 결과는 이 맥에만 저장돼요"
  static let steps = ["Slack 프로필 읽는 중", "최근 대화가 많은 채널 찾는 중", "이 맥의 코드 레포 찾는 중"]

  /// The step shown while discover runs, by time alone (the contract gives progress no format): the last one stays until
  /// the answer comes.
  static func step(elapsed: Double) -> Int { elapsed < 12 ? 0 : elapsed < 40 ? 1 : 2 }

  /// A channel id as the save tool's init takes it.
  static func isChannelId(_ s: String) -> Bool { s.range(of: "^[CG][A-Z0-9]{6,20}$", options: .regularExpression) != nil }

  /// A GitHub repo as init takes it (https://github.com/owner/repo), from a git remote (https, ssh, git@) or a web
  /// address; nil for anything else (another host, a local path, a bare owner/repo).
  static func repoURL(_ raw: String) -> String? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for prefix in [gitAt + ":", "ssh://" + gitAt + "/", "git://github.com/"] where s.lowercased().hasPrefix(prefix) {
      s = github + s.dropFirst(prefix.count)
    }
    let lower = s.lowercased()
    guard !s.contains("\n"), ["https://github.com/", "http://github.com/", "github.com/"].contains(where: lower.hasPrefix) else { return nil }
    let r = SetupModel.parseRepos(s)
    return r.error == nil && r.repos.count == 1 ? r.repos[0] : nil
  }

  /// At most `limit` UTF-16 units (how the save tool's JavaScript-shaped rules count), whole characters only.
  static func clip(_ s: String, _ limit: Int) -> String {
    var out = "", n = 0
    for ch in s {
      n += ch.utf16.count
      if n > limit { break }
      out.append(ch)
    }
    return out
  }

  private static let nameForbidden = Set("\"'\\#=$`")

  /// A profile name as init accepts it: one line, at most 60, none of " ' \ # = $ `.
  static func cleanName(_ raw: String?) -> String? {
    guard let line = raw?.split(whereSeparator: \.isNewline).first else { return nil }
    let kept = String(line.filter { !nameForbidden.contains($0) }).split(separator: " ").joined(separator: " ")
    let out = clip(kept, 60).trimmingCharacters(in: .whitespaces)
    return out.isEmpty ? nil : out
  }

  /// A profile title as the role line: its first line, at most 120.
  static func cleanRole(_ raw: String?) -> String? {
    guard let line = raw?.split(whereSeparator: \.isNewline).first else { return nil }
    let out = clip(line.trimmingCharacters(in: .whitespaces), 120).trimmingCharacters(in: .whitespaces)
    return out.isEmpty ? nil : out
  }

  /// Said before 시작 sends a name the save tool would refuse.
  static func nameProblem(_ name: String) -> String? {
    let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty { return "이름을 넣어 주세요" }
    if t.utf16.count > 60 || t.contains(where: { nameForbidden.contains($0) || $0.isNewline }) { return "이름은 60자 안으로, 따옴표·#·=·$ 없이 적어 주세요" }
    return nil
  }

  static func roleProblem(_ role: String) -> String? {
    role.utf16.count > 120 || role.contains(where: \.isNewline) ? "역할은 한 줄, 120자 안으로 적어 주세요" : nil
  }

  // MARK: Prefill

  /// The fields Claude may fill (호칭 stays the owner's choice).
  struct Fields: Equatable {
    var name = ""
    var role = ""
    var slackId = ""
  }

  /// Claude's profile into the fields: a field takes the new value only while it still holds what Claude last put there
  /// (nothing at first, so an empty field fills), never over what the owner typed or cleared. Returns the fields and
  /// what Claude has put in them.
  static func prefill(_ cur: Fields, last: Fields, profile: OnboardProfile?) -> (fields: Fields, filled: Fields) {
    guard let p = profile else { return (cur, last) }
    func pick(_ c: String, _ l: String, _ new: String?) -> (String, String) {
      guard let new, !new.isEmpty else { return (c, l) }
      let blank = c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      return c == l || (blank && l.isEmpty) ? (new, new) : (c, l)
    }
    var f = cur, l = last
    (f.name, l.name) = pick(cur.name, last.name, cleanName(p.name) ?? cleanName(p.realName))
    (f.role, l.role) = pick(cur.role, last.role, cleanRole(p.title))
    (f.slackId, l.slackId) = pick(cur.slackId, last.slackId, p.userId.flatMap(SetupModel.memberId))
    return (f, l)
  }

  /// Found channels into the list: a new one as a new channel when Claude suggests it (else off); one already listed
  /// keeps the owner's switches and place (its name and reason refreshed).
  static func mergeChannels(_ cur: [SetupChannelItem], _ found: [OnboardChannel]) -> [SetupChannelItem] {
    var out = cur
    for c in found {
      if let i = out.firstIndex(where: { $0.id == c.id }) {
        out[i].name = c.name
        if !c.reason.isEmpty { out[i].reason = c.reason }
        out[i].link = c.link ?? out[i].link
        out[i].suggested = out[i].suggested || c.suggested
      } else {
        out.append(SetupChannelItem(id: c.id, name: c.name, reason: c.reason, link: c.link, suggested: c.suggested, on: c.suggested ? .new : .off))
      }
    }
    return out
  }

  /// The same for repos, by address.
  static func mergeRepos(_ cur: [SetupRepoItem], _ found: [OnboardRepo]) -> [SetupRepoItem] {
    var out = cur
    for r in found {
      if let i = out.firstIndex(where: { $0.url == r.url }) {
        if !r.reason.isEmpty { out[i].reason = r.reason }
        out[i].localPath = r.localPath ?? out[i].localPath
        out[i].suggested = out[i].suggested || r.suggested
      } else {
        out.append(SetupRepoItem(url: r.url, reason: r.reason, localPath: r.localPath, suggested: r.suggested, checked: r.suggested))
      }
    }
    return out
  }

  /// The team's preset repos (templates/team-preset.json, one per line) as ticked items; lines that are no GitHub repo
  /// are left out.
  static func presetItems(_ lines: String) -> [SetupRepoItem] {
    var out: [SetupRepoItem] = []
    for line in lines.split(whereSeparator: \.isNewline) {
      guard let url = SetupModel.parseRepos(String(line)).repos.first, !out.contains(where: { $0.url == url }) else { continue }
      out.append(SetupRepoItem(url: url, reason: "팀에서 미리 넣어 둔 레포", localPath: nil, suggested: true, checked: true))
    }
    return out
  }

  // MARK: 시작

  /// Everything 시작 sends, as on the page.
  struct Draft {
    var name = ""
    var role = ""
    var pronoun = "they"
    var slackId = ""
    /// Found and pasted, with their switches.
    var channels: [SetupChannelItem] = []
    var repos: [SetupRepoItem] = []
    var typedRepos = ""
    /// Claude's profile.teamUrl.
    var teamUrl: String?
  }

  /// 시작's init request, the same one the page sent before it had lists: principal (name, pronoun, role when given),
  /// slackUserId, postMode shadow, then channels [{id, name}] (those with 부르면 답해요 on, in the list's order; the id
  /// while the name is not known) and repos [url] (the ticked ones, then the typed ones, each once) when there are any,
  /// and the workspace address (a pasted link's, else Claude's profile's, else a listed channel's link). Or why it
  /// cannot be sent. init puts the channels in both trigger.channels and knowledge.channels: channelSettings says the
  /// rest.
  static func request(_ d: Draft) -> (op: [String: Any]?, error: String?) {
    if let e = nameProblem(d.name) { return (nil, e) }
    guard let member = SetupModel.memberId(d.slackId) else { return (nil, "Slack 멤버 ID를 확인해 주세요 · U로 시작하는 ID예요") }
    let role = d.role.trimmingCharacters(in: .whitespacesAndNewlines)
    if let e = roleProblem(role) { return (nil, e) }
    let typedRepos = SetupModel.parseRepos(d.typedRepos)
    if let e = typedRepos.error { return (nil, e) }
    var channels: [SetupModel.Channel] = []
    for c in d.channels where c.on.call && !channels.contains(where: { $0.id == c.id }) {
      channels.append(SetupModel.Channel(id: c.id, name: c.row.name ?? c.id))
    }
    var repos: [String] = []
    for r in d.repos.filter(\.checked).map(\.url) + typedRepos.repos where !repos.contains(r) { repos.append(r) }
    var principal: [String: Any] = ["name": d.name.trimmingCharacters(in: .whitespacesAndNewlines), "pronoun": d.pronoun]
    if !role.isEmpty { principal["role"] = role }
    var op: [String: Any] = ["kind": "init", "principal": principal, "slackUserId": member, "postMode": "shadow"]
    if !channels.isEmpty { op["channels"] = channels.map { ["id": $0.id, "name": $0.name] } }
    if !repos.isEmpty { op["repos"] = repos }
    let on = d.channels.filter(\.on.call)
    if let w = on.filter(\.typed).lazy.compactMap({ workspace($0.link) }).first ?? workspace(d.teamUrl) ?? on.lazy.compactMap({ workspace($0.link) }).first {
      op["workspaceUrl"] = w
    }
    return (op, nil)
  }

  /// What init cannot take, for the preset patch that follows it: trigger.questionChannels and knowledge.channels as
  /// switched (init made the second every channel it got). A patch value that is what init wrote is left out there.
  static func channelSettings(_ items: [SetupChannelItem]) -> [PresetSetting] {
    let on = items.filter(\.on.call)
    return [
      PresetSetting(path: ChannelRules.questionsPath, value: on.filter(\.on.question).map(\.id)),
      PresetSetting(path: ChannelRules.decisionsPath, value: on.filter(\.on.decisions).map(\.id)),
    ]
  }

  /// A choice init alone does not keep (a 질문 channel, or one with 결정 off): said if the preset patch fails.
  static func channelChoices(_ items: [SetupChannelItem]) -> Bool { items.contains { $0.on.call && ($0.on.question || !$0.on.decisions) } }

  /// A workspace address in the save tool's shape from any https link into it.
  static func workspace(_ link: String?) -> String? {
    guard let link, let u = URL(string: link), u.scheme == "https", let host = u.host else { return nil }
    return SetupModel.workspaceURL(host: host)
  }

  /// Whether the bot will have Claude once set up: a token typed on the page or already in .env, or what the status
  /// says (its own login, or a token it sees).
  static func connected(_ link: ClaudeLinkState, envToken: Bool, typed: String) -> Bool {
    if envToken || typed.contains(where: { !$0.isWhitespace }) { return true }
    if case .known(let s) = link { return s.botConnected }
    return false
  }

  /// What still keeps 시작 off (nil: it can start): a name, a Slack member ID in shape, Claude for the bot.
  static func startBlocker(name: String, slackId: String, connected: Bool) -> String? {
    if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "이름을 넣어 주세요" }
    let id = slackId.trimmingCharacters(in: .whitespacesAndNewlines)
    if id.isEmpty { return "Slack 멤버 ID를 넣어 주세요" }
    if SetupModel.memberId(id) == nil { return "Slack 멤버 ID를 확인해 주세요 · U로 시작하는 ID예요" }
    if !connected { return "봇의 Claude 연결이 필요해요 · 위에서 연결하거나 토큰을 붙여 넣어 주세요" }
    return nil
  }

  /// The dashboard strip (and 설정 › 나): Claude 연결 필요 only when the bot has neither a login nor a token. Nothing is
  /// said until the status has answered, nor when it failed (the bot may well be logged in); a bot without `onboard`
  /// (no login of its own is possible) falls back to the token in .env alone, as before.
  static func needsConnect(tokenSet: Bool?, link: ClaudeLinkState) -> Bool {
    guard tokenSet == false else { return false }
    switch link {
    case .unknown, .failed: return false
    case .unsupported: return true
    case .known(let s): return !s.botConnected
    }
  }

  // MARK: The 준비 card

  static func claudeLine(_ s: OnboardStatus) -> ReadyLine {
    guard let path = s.claudePath else {
      return ReadyLine(value: "설치 안 됨", level: .warn, detail: "Claude Code를 설치하고, 터미널에서 claude를 한 번 실행해 로그인해 주세요")
    }
    let v = s.version ?? "버전 모름"
    guard s.userLoggedIn else {
      return ReadyLine(value: "\(v) · 로그인 안 됨", level: .warn, detail: "터미널에서 claude를 한 번 실행해 로그인해 주세요 · Claude에게 맡기려면 내 로그인이 필요해요")
    }
    return ReadyLine(value: "\(v) · 로그인됨", level: .ok, detail: [s.userEmail, shortPath(path)].compactMap { $0 }.joined(separator: " · "))
  }

  static func botLine(_ link: ClaudeLinkState, envToken: Bool, typed: Bool) -> ReadyLine {
    if typed { return ReadyLine(value: "토큰을 넣었어요", level: .ok, detail: "시작하면 이 맥의 .env에 저장해요") }
    switch link {
    case .known(let s) where s.botLoggedIn:
      return ReadyLine(value: "연결됨", level: .ok, detail: "봇이 쓸 Claude 로그인이 있어요")
    case .known(let s) where s.botToken:
      return ReadyLine(value: "연결됨 · 토큰", level: .ok, detail: "이 맥의 .env에 Claude 토큰이 있어요")
    case _ where envToken:
      return ReadyLine(value: "연결됨 · 토큰", level: .ok, detail: "이 맥의 .env에 Claude 토큰이 있어요")
    case .known:
      return ReadyLine(value: "연결 필요", level: .warn, detail: "봇은 내 Claude와 따로 로그인해요 · 브라우저에서 한 번 승인하면 돼요")
    case .unsupported:
      return ReadyLine(value: "토큰 필요", level: .warn, detail: "이 봇은 여기서 로그인하지 못해요 · 아래에 토큰을 붙여 넣어 주세요")
    case .failed(let why):
      return ReadyLine(value: "확인하지 못했어요", level: .warn, detail: why)
    case .unknown:
      return ReadyLine(value: "확인 중…", level: .neutral)
    }
  }

  static func ghLine(_ s: OnboardStatus) -> ReadyLine {
    guard s.ghPath != nil else { return ReadyLine(value: "gh 없음", level: .neutral, detail: "코드 레포와 PR 리뷰에 써요 · 없어도 시작할 수 있어요") }
    guard s.ghLoggedIn else { return ReadyLine(value: "로그인 안 됨", level: .neutral, detail: "터미널에서 gh auth login을 실행해 주세요 · 없어도 시작할 수 있어요") }
    return ReadyLine(value: "로그인됨", level: .ok)
  }

  /// 설정 › 나 › Claude 연결's word; nil while nothing is known yet.
  static func settingsLine(tokenSet: Bool?, link: ClaudeLinkState) -> ReadyLine? {
    if case .known(let s) = link, s.botLoggedIn { return ReadyLine(value: "연결됨 · 봇의 Claude 로그인", level: .ok) }
    if tokenSet == true { return ReadyLine(value: "연결됨 · 토큰", level: .ok) }
    if case .known(let s) = link, s.botToken { return ReadyLine(value: "연결됨 · 토큰", level: .ok) }
    if case .failed(let why) = link { return ReadyLine(value: "확인하지 못했어요", level: .warn, detail: why) }
    return needsConnect(tokenSet: tokenSet, link: link) ? ReadyLine(value: "연결 필요 — 답을 쓰려면 있어야 해요", level: .warn) : nil
  }

  // MARK: After discover

  enum ProblemKind: Equatable { case slackConnector, claudeLogin, ghLogin, other }

  /// What a problem the bot reports is about (its words are shown as they are; this only adds what to do).
  static func problemKind(_ text: String) -> ProblemKind {
    let t = text.lowercased()
    func has(_ words: [String]) -> Bool { words.contains { t.contains($0) } }
    let login = ["login", "log in", "logged", "로그인", "auth", "인증"]
    if t.contains("slack") && has(["connector", "커넥터", "connect", "연결", "mcp"]) { return .slackConnector }
    if t.contains("claude") && has(login) { return .claudeLogin }
    if (t.hasPrefix("gh ") || t.contains(" gh ") || t.contains("github")) && has(login) { return .ghLogin }
    return .other
  }

  static func problemHint(_ k: ProblemKind) -> String? {
    switch k {
    case .slackConnector: return "claude.ai 설정 → 커넥터에서 Slack을 연결한 뒤 다시 찾아 주세요"
    case .claudeLogin: return "터미널에서 claude를 한 번 실행해 로그인한 뒤 다시 찾아 주세요"
    case .ghLogin: return "터미널에서 gh auth login을 실행하면 레포를 더 찾아요 · 직접 넣어도 돼요"
    case .other: return nil
    }
  }

  /// The problems shown after discover: the bot's own, plus the connector hint when no profile came back and none of
  /// them says why.
  static func problems(_ d: OnboardDiscovery) -> [String] {
    var out = d.problems
    if d.profile == nil && !out.contains(where: { problemKind($0) == .slackConnector }) {
      out.append("Slack 프로필을 읽지 못했어요 · claude.ai의 Slack 커넥터가 연결돼 있는지 확인해 주세요")
    }
    return out
  }

  static func summary(_ d: OnboardDiscovery) -> String {
    let parts = (d.profile != nil ? ["내 프로필"] : []) + ["채널 \(d.channels.count)개", "레포 \(d.repos.count)개"]
    return parts.joined(separator: " · ") + "를 찾았어요. 아래에서 확인하고 고쳐 주세요."
  }
}

// MARK: - Running an onboard command

/// One `slackme-bot onboard <kind>` run: the leader of its own process group (취소 and quitting stop the claude it runs
/// too), stdout read for its last line, stderr passed on line by line, stopped past its time.
@MainActor
final class OnboardRun {
  enum Kind: String {
    case status, discover, login, channel
    /// Past this the run is stopped: status is quick, discover takes ~30–90 s, login waits for the browser up to ~5 min,
    /// channel (a pasted channel's name) is one short look.
    var timeout: Double {
      switch self {
      case .status: return 45
      case .discover: return 240
      case .login: return 360
      case .channel: return 90
      }
    }
  }

  /// Runs in flight (quitting the app stops them).
  private static var live: [pid_t: OnboardRun] = [:]

  let kind: Kind
  private(set) var pid: pid_t = 0
  private var cancelled = false
  private var timedOut = false
  private var finished = false
  /// The program has exited and its group was swept: its id is never signalled again.
  private var reaped = false

  private init(kind: Kind) { self.kind = kind }

  /// Starts `command` and hands `done` its reply on the main thread, later, exactly once: the JSON line it printed, or
  /// {"ok": false, "error"} (with "unsupported": true when this bot has no `onboard`, "cancelled": true after 취소).
  /// Each stderr line goes to `progress` as it comes. nil: nothing started (`done` still gets why).
  @discardableResult
  static func start(
    _ kind: Kind, command: NodeCommand?, timeout: Double? = nil, progress: @escaping @MainActor (String) -> Void = { _ in },
    done: @escaping @MainActor ([String: Any]) -> Void
  ) -> OnboardRun? {
    func later(_ reply: [String: Any]) { DispatchQueue.main.async { MainActor.assumeIsolated { done(reply) } } }
    guard let c = command else {
      later(["ok": false, "unsupported": true, "error": "이 봇은 아직 자동 설정을 못 해요"])
      return nil
    }
    let spawned: (pid: pid_t, out: Int32, err: Int32)
    do {
      spawned = try spawnPiped(c.argv, cwd: c.cwd, env: c.env)
    } catch {
      later(["ok": false, "error": "봇을 실행하지 못했어요: \(error)"])
      return nil
    }
    let run = OnboardRun(kind: kind)
    let pid = spawned.pid
    run.pid = pid
    live[pid] = run

    final class Sink: @unchecked Sendable {
      let lock = NSLock()
      var out = Data()
      var tail: [String] = []
      var status: Int32 = 0
    }
    let sink = Sink()
    /// Once: when both pipes have ended after the exit, or 2 s after the exit (something that left the group may
    /// still hold a pipe), with what came by then.
    func deliver() {
      guard !run.finished else { return }
      run.finished = true
      live[pid] = nil
      sink.lock.lock()
      let (out, tail, st) = (sink.out, sink.tail, sink.status)
      sink.lock.unlock()
      done(reply(stdout: out, stderrTail: tail, status: st, cancelled: run.cancelled, timedOut: run.timedOut))
    }
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      readLines(spawned.out, chunk: { d in
        sink.lock.lock()
        if sink.out.count < 4 << 20 { sink.out.append(d) }
        sink.lock.unlock()
      }, line: { _ in })
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      readLines(spawned.err, chunk: { _ in }, line: { line in
        sink.lock.lock()
        sink.tail = Array((sink.tail + [String(line.prefix(300))]).suffix(5))
        sink.lock.unlock()
        DispatchQueue.main.async { MainActor.assumeIsolated { if !run.finished { progress(line) } } }
      })
      group.leave()
    }
    group.enter()
    DispatchQueue.global(qos: .utility).async {
      var st: Int32 = 0
      while waitpid(pid, &st, 0) == -1 && errno == EINTR {}
      sink.lock.lock()
      sink.status = st
      sink.lock.unlock()
      // What it left in its group (a claude it started) goes with it, and so do the pipes it held: TERM, then KILL.
      var waited = 0
      if groupAlive(pid) { signalGroup(pid, SIGTERM) }
      while groupAlive(pid) && waited < 10 {
        usleep(100_000)
        waited += 1
      }
      if groupAlive(pid) { signalGroup(pid, SIGKILL) }
      DispatchQueue.main.async { MainActor.assumeIsolated { run.reaped = true } }
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { deliver() } }
      group.leave()
    }
    group.notify(queue: .main) { MainActor.assumeIsolated { deliver() } }
    DispatchQueue.main.asyncAfter(deadline: .now() + (timeout ?? kind.timeout)) {
      MainActor.assumeIsolated {
        guard !run.finished, !run.cancelled else { return }
        run.timedOut = true
        run.stop()
      }
    }
    return run
  }

  /// 취소: stops the whole group; `done` then gets {"ok": false, "cancelled": true}.
  func cancel() {
    guard !finished, !cancelled else { return }
    cancelled = true
    stop()
  }

  /// Quitting the app: every run stops with it.
  static func stopAll() { live.values.forEach { $0.cancel() } }

  /// SIGTERM to its group (the claude it runs included), SIGKILL 3 s later if it has not exited by then.
  private func stop() {
    guard !reaped else { return }
    let pid = self.pid
    signalGroup(pid, SIGTERM)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.finished, !self.reaped else { return }
        signalGroup(pid, SIGKILL)
      }
    }
  }

  /// What a finished run hands back (pure): its last stdout line when that is a JSON object with "ok" (after a timeout
  /// only if it still exited by itself); an older slackme-bot's "unknown command" (exit 2) as unsupported; anything
  /// else as an error naming the exit and the last stderr lines.
  nonisolated static func reply(stdout: Data, stderrTail: [String], status: Int32, cancelled: Bool, timedOut: Bool) -> [String: Any] {
    if cancelled { return ["ok": false, "cancelled": true, "error": "취소했어요"] }
    let lines = String(decoding: stdout, as: UTF8.self).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    if let last = lines.last(where: { !$0.isEmpty }), let obj = (try? JSONSerialization.jsonObject(with: Data(last.utf8))) as? [String: Any], obj["ok"] != nil,
      !timedOut || status & 0x7f == 0
    {
      return obj
    }
    if timedOut { return ["ok": false, "error": "너무 오래 걸려서 멈췄어요 · 다시 해 보거나 직접 입력해 주세요"] }
    let exited2 = status & 0x7f == 0 && (status >> 8) & 0xff == 2
    if exited2 && stderrTail.contains(where: { $0.contains("unknown command") }) {
      return ["ok": false, "unsupported": true, "error": "이 봇은 아직 자동 설정을 못 해요"]
    }
    let tail = stderrTail.suffix(2).joined(separator: " · ")
    return ["ok": false, "error": "봇이 답하지 않았어요 (\(exitText(status)))" + (tail.isEmpty ? "" : " · \(tail)")]
  }
}

/// Reads `fd` to its end and closes it: each chunk to `chunk` as it arrives, each complete non-empty line to `line`.
private func readLines(_ fd: Int32, chunk: (Data) -> Void, line: (String) -> Void) {
  defer { close(fd) }
  var pending = Data()
  var buf = [UInt8](repeating: 0, count: 8192)
  func emit(_ bytes: Data) {
    let s = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if !s.isEmpty { line(s) }
  }
  while true {
    let n = read(fd, &buf, buf.count)
    if n < 0 && errno == EINTR { continue }
    if n <= 0 { break }
    let data = Data(buf[0..<n])
    chunk(data)
    pending.append(data)
    while let nl = pending.firstIndex(of: 0x0A) {
      emit(pending[pending.startIndex..<nl])
      pending = Data(pending[pending.index(after: nl)...])
    }
  }
  emit(pending)
}

// MARK: - The bot's Claude (shared by 시작하기, 설정 › 나 and the dashboard strip)

@MainActor
final class ClaudeLinkModel: ObservableObject {
  @Published private(set) var state: ClaudeLinkState = .unknown
  @Published private(set) var checking = false
  @Published private(set) var loggingIn = false
  /// The last login's outcome.
  @Published private(set) var loginNote: (String, Level)?
  /// After a login went through (the dashboard applies it as after a token save).
  var onLogin: (() -> Void)?
  /// Any change of `state` (the dashboard's strip).
  var onChange: (() -> Void)?
  private var again = false
  private var loginRun: OnboardRun?

  var status: OnboardStatus? {
    if case .known(let s) = state { return s }
    return nil
  }

  /// The bot can log in from here: it has `onboard` (as far as the app knows).
  var canLogin: Bool { state != .unsupported && hasCommand }
  /// Looked up once (views ask on every draw; login and status resolve the command again when they run).
  private lazy var hasCommand = AppPaths.onboardCommand("login") != nil

  /// Asks `onboard status` (one at a time: asked meanwhile, it asks once more after). Without the command it is known
  /// at once that the bot cannot tell; test runs and snapshots run nothing unless forced.
  func refresh(force: Bool = false) {
    guard let cmd = AppPaths.onboardCommand("status") else { return set(.unsupported) }
    guard force || !(Env.isTestRun() || Env.snapshot) else { return }
    guard !checking else { return again = true }
    checking = true
    OnboardRun.start(.status, command: cmd) { [weak self] reply in
      guard let self else { return }
      self.checking = false
      if reply["unsupported"] as? Bool == true {
        self.set(.unsupported)
      } else if let s = OnboardStatus.parse(reply) {
        self.set(.known(s))
      } else {
        self.set(.failed((reply["error"] as? String) ?? "확인하지 못했어요"))
      }
      if self.again {
        self.again = false
        self.refresh(force: true)
      }
    }
  }

  /// Claude 연결하기: `onboard login` (the browser opens for the owner to approve), then the status again.
  func login() {
    guard !loggingIn else { return }
    guard let cmd = AppPaths.onboardCommand("login") else {
      loginNote = ("여기서는 연결할 수 없어요 · 토큰을 붙여 넣어 주세요", .warn)
      return
    }
    loggingIn = true
    loginNote = nil
    loginRun = OnboardRun.start(.login, command: cmd) { [weak self] reply in
      guard let self else { return }
      self.loginRun = nil
      self.loggingIn = false
      if reply["cancelled"] as? Bool == true {
        self.loginNote = nil
      } else if reply["unsupported"] as? Bool == true {
        self.set(.unsupported)
        self.loginNote = ("이 봇은 아직 여기서 연결하지 못해요 · 토큰을 붙여 넣어 주세요", .warn)
      } else if let why = OnboardLogin.failure(reply) {
        self.loginNote = (why, .bad)
      } else {
        self.loginNote = ("연결했어요", .ok)
        self.onLogin?()
      }
      self.refresh(force: true)
    }
  }

  func cancelLogin() { loginRun?.cancel() }

  private func set(_ s: ClaudeLinkState) {
    state = s
    onChange?()
  }
}

// MARK: - Small drawn controls (system ones do not draw offscreen)

/// A turning arc.
struct Spinner: View {
  @Environment(\.palette) var p
  var size: CGFloat = 12
  @State private var turning = false
  var body: some View {
    Circle().trim(from: 0.08, to: 0.78)
      .stroke(p.mutedFg, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
      .frame(width: size, height: size)
      .rotationEffect(.degrees(turning ? 360 : 0))
      .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: turning)
      .onAppear { turning = true }
  }
}

/// A text button that opens and closes what follows it.
struct DisclosureButton: View {
  @Environment(\.palette) var p
  let text: String
  @Binding var open: Bool
  @State private var hover = false
  var body: some View {
    Button { open.toggle() } label: {
      HStack(spacing: 5) {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).rotationEffect(.degrees(open ? 90 : 0))
        Text(text).font(TS.captionMedium)
      }
      .foregroundStyle(hover ? p.fg : p.mutedFg)
      .padding(.vertical, 3)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

/// One found repo: a tick box, its owner/repo (as code), and why Claude picked it and where it is on this Mac.
struct ChecklistRow: View {
  @Environment(\.palette) var p
  let title: String
  let detail: String
  let checked: Bool
  let toggle: () -> Void
  @State private var hover = false
  var body: some View {
    Button(action: toggle) {
      HStack(alignment: .firstTextBaseline, spacing: 10) {
        Image(systemName: checked ? "checkmark.square.fill" : "square").font(.system(size: 14)).foregroundStyle(checked ? p.brand : p.mutedFg)
        VStack(alignment: .leading, spacing: 3) {
          Text(title).font(SetupType.monoLabel).foregroundStyle(checked ? p.fg : p.mutedFg).lineLimit(1).truncationMode(.middle)
          if !detail.isEmpty { CodeText(text: detail).multilineTextAlignment(.leading) }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 16).padding(.vertical, 10)
      .background(hover ? p.hover.opacity(0.6) : .clear)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .onHover { hover = $0 }
  }
}

/// One line of 준비 and Claude 연결 (CheckRow's look) with room for an action on the right: the accent's tick when it is
/// fine, colour only when something needs doing; commands and paths in the detail read as code.
struct ReadyRow<Action: View>: View {
  @Environment(\.palette) var p
  @Environment(\.ink) var tokens
  let label: String
  var optional = false
  /// nil: 확인 중.
  let line: ReadyLine?
  var spinning = false
  @ViewBuilder var action: Action
  var body: some View {
    let level = line?.level ?? .neutral
    let ink: Color = p.attention(level) ?? (line == nil ? p.mutedFg : p.fg)
    let glyph = level == .ok ? "checkmark.circle.fill" : level == .neutral ? "minus.circle" : "exclamationmark.circle.fill"
    return HStack(alignment: .firstTextBaseline, spacing: 12) {
      HStack(spacing: 6) {
        Text(label).font(TS.label).foregroundStyle(p.mutedFg)
        if optional { OptionalTag() }
      }
      .frame(width: 120, alignment: .leading)
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          if spinning || line == nil {
            Spinner()
          } else {
            Image(systemName: glyph).font(.system(size: 12)).foregroundStyle(level == .ok ? tokens.accent : p.attention(level) ?? p.faint)
          }
          Text(line?.value ?? "확인 중…").font(TS.label.monospacedDigit()).foregroundStyle(ink).lineLimit(1).truncationMode(.middle)
        }
        if let d = line?.detail, !d.isEmpty { CodeText(text: d).textSelection(.enabled) }
      }
      Spacer(minLength: 8)
      action
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
  }
}

#if SLACKME_SELFTEST
// MARK: - Selftest

/// The contract readers and the page's rules (`--selftest`). Spawns nothing. Fake ids only (…FAKE…), Slack's domain put
/// together here rather than written out, example.com mail, made-up paths: the release privacy gate reads the binary.
func setupClaudeSelftest(_ check: (String, Bool) -> Void) {
  let slack = ["slack", "com"].joined(separator: ".")
  let ws = "https://team0fake.\(slack)"
  func json(_ s: String) -> [String: Any] { ((try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]) ?? [:] }

  // onboard status
  let st = OnboardStatus.parse(json(#"""
    {"ok":true,"claude":{"path":"/home/o/.local/bin/claude","version":"2.1.346 (Claude Code)","user":{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.com"},
     "bot":{"loggedIn":false,"authMethod":"none","token":true}},"gh":{"path":"/opt/homebrew/bin/gh","loggedIn":true}}
    """#))
  check("onboard status: every field read",
    st?.claudePath == "/home/o/.local/bin/claude" && st?.version == "2.1.346" && st?.userLoggedIn == true && st?.userAuth == "claude.ai"
      && st?.userEmail == "owner@example.com" && st?.botLoggedIn == false && st?.botToken == true && st?.botConnected == true
      && st?.ghPath == "/opt/homebrew/bin/gh" && st?.ghLoggedIn == true)
  let real = OnboardStatus.parse(json(#"{"ok":true,"claude":{"path":"/x/claude","version":"2.1.352 (Claude Code)","user":{"loggedIn":true,"authMethod":"claude.ai","email":null},"bot":{"loggedIn":true,"authMethod":"claude.ai","token":false}},"gh":{"path":null,"loggedIn":false}}"#))
  check("onboard status: the bot's login as slackme-bot prints it (inside \"claude\") reads as connected",
    real?.botLoggedIn == true && real?.botAuth == "claude.ai" && real?.botToken == false && real?.botConnected == true)
  let bare = OnboardStatus.parse(json(#"{"ok":true,"claude":{"path":null,"version":null,"user":null},"bot":{"loggedIn":"yes"}}"#))
  check("onboard status: missing, null and odd fields read as not known (no Claude Code, the bot not connected, no gh)",
    bare == OnboardStatus() && bare?.botConnected == false && OnboardStatus.parse(json(#"{"ok":true}"#)) == OnboardStatus())
  check("onboard status: ok:false, or no object, is no status",
    OnboardStatus.parse(json(#"{"ok":false,"error":"x"}"#)) == nil && OnboardStatus.parse([:]) == nil && OnboardStatus.parse(json(#"{"claude":{}}"#)) == nil)
  let missing = SetupAssist.claudeLine(OnboardStatus())
  var loggedOut = OnboardStatus()
  loggedOut.claudePath = "/home/o/.local/bin/claude"
  check("준비: Claude Code missing says how to install, logged out says how to log in, ready says version · 로그인됨",
    missing.level == .warn && missing.detail.contains("설치") && SetupAssist.claudeLine(loggedOut).value == "버전 모름 · 로그인 안 됨"
      && SetupAssist.claudeLine(loggedOut).detail.contains("로그인") && st.map(SetupAssist.claudeLine)?.value == "2.1.346 · 로그인됨"
      && st.map(SetupAssist.claudeLine)?.detail == "owner@example.com · /home/o/.local/bin/claude")
  var botIn = OnboardStatus()
  botIn.botLoggedIn = true
  check("준비: the bot's Claude by its login, a token (the status's, .env's or typed), else 연결 필요; no onboard asks for a token",
    SetupAssist.botLine(.known(botIn), envToken: false, typed: false).value == "연결됨"
      && SetupAssist.botLine(.known(OnboardStatus()), envToken: true, typed: false).value == "연결됨 · 토큰"
      && SetupAssist.botLine(.known(OnboardStatus()), envToken: false, typed: true).level == .ok
      && SetupAssist.botLine(.known(OnboardStatus()), envToken: false, typed: false).value == "연결 필요"
      && SetupAssist.botLine(.unsupported, envToken: false, typed: false).value == "토큰 필요"
      && SetupAssist.botLine(.unknown, envToken: false, typed: false).level == .neutral)
  check("준비: gh is optional (neutral when missing or logged out)",
    SetupAssist.ghLine(OnboardStatus()).level == .neutral && SetupAssist.ghLine(loggedOut).level == .neutral && st.map(SetupAssist.ghLine)?.value == "로그인됨")

  // onboard discover
  let disc = OnboardDiscovery.parse(json("""
    {"ok":true,"profile":{"userId":"u0fakeuser1","name":"홍길동","realName":"Gildong Hong","title":"백엔드 엔지니어","teamUrl":"\(ws)/"},
     "channels":[{"id":"C0FAKECHAN1","name":"#fake-dev","link":"\(ws)/archives/C0FAKECHAN1","reason":"최근 2주에 40번 말했어요","suggested":true},
                 {"id":"c0fakechan2","name":"","link":null,"reason":"질문이 자주 와요","suggested":false},
                 {"id":"D0FAKEDM001","name":"dm","suggested":true},{"id":"C0FAKECHAN1","name":"dup","suggested":false},{"name":"no id"},"odd"],
     "repos":[{"url":"https://github.com/fakeorg/fake-api","localPath":"/home/o/code/fake-api","reason":"최근 커밋","suggested":true},
              {"url":"\(SetupAssist.gitAt):fakeorg/fake-web.git","localPath":"/home/o/code/fake-web","suggested":false},
              {"url":"https://gitlab.example.com/fakeorg/other","suggested":true},{"url":"/home/o/code/local-only"},
              {"url":"https://github.com/fakeorg/fake-api.git/"}],
     "problems":["gh auth login이 안 돼 있어요","",3]}
    """))
  check("onboard discover: the profile as given",
    disc?.profile == OnboardProfile(userId: "u0fakeuser1", name: "홍길동", realName: "Gildong Hong", title: "백엔드 엔지니어", teamUrl: ws + "/"))
  check("onboard discover: channel ids init takes (C…/G…, upper-cased), each once, # dropped, an empty name is the id",
    disc?.channels == [
      OnboardChannel(id: "C0FAKECHAN1", name: "fake-dev", link: ws + "/archives/C0FAKECHAN1", reason: "최근 2주에 40번 말했어요", suggested: true),
      OnboardChannel(id: "C0FAKECHAN2", name: "C0FAKECHAN2", link: nil, reason: "질문이 자주 와요", suggested: false),
    ])
  check("onboard discover: GitHub repos only, normalised (git@, .git, /), each once",
    disc?.repos == [
      OnboardRepo(url: "https://github.com/fakeorg/fake-api", localPath: "/home/o/code/fake-api", reason: "최근 커밋", suggested: true),
      OnboardRepo(url: "https://github.com/fakeorg/fake-web", localPath: "/home/o/code/fake-web", reason: "", suggested: false),
    ])
  check("onboard discover: problems as text, blanks and non-text dropped", disc?.problems == ["gh auth login이 안 돼 있어요"])
  let none = OnboardDiscovery.parse(json(#"{"ok":true,"profile":null,"channels":[],"repos":[]}"#))
  check("onboard discover: a null profile (and missing lists) read as nothing found",
    none == OnboardDiscovery() && OnboardDiscovery.parse(json(#"{"ok":true}"#)) == OnboardDiscovery()
      && OnboardDiscovery.parse(json(#"{"ok":true,"profile":{"name":"  ","userId":null}}"#))?.profile == nil)
  check("onboard discover: ok:false is no discovery", OnboardDiscovery.parse(json(#"{"ok":false,"error":"Slack 커넥터 없음"}"#)) == nil)
  check("onboard discover: no profile adds the connector hint unless a problem already says so",
    none.map(SetupAssist.problems)?.count == 1 && none.map(SetupAssist.problems)?.first.map(SetupAssist.problemKind) == .slackConnector
      && SetupAssist.problems(OnboardDiscovery(problems: ["Slack connector is not connected"])) == ["Slack connector is not connected"]
      && disc.map(SetupAssist.problems) == ["gh auth login이 안 돼 있어요"])
  check("onboard discover: the summary counts what was found",
    disc.map(SetupAssist.summary) == "내 프로필 · 채널 2개 · 레포 2개를 찾았어요. 아래에서 확인하고 고쳐 주세요."
      && none.map(SetupAssist.summary) == "채널 0개 · 레포 0개를 찾았어요. 아래에서 확인하고 고쳐 주세요.")
  check("problems: what each is about",
    SetupAssist.problemKind("Slack 커넥터가 연결되지 않았어요") == .slackConnector && SetupAssist.problemKind("Slack MCP not available") == .slackConnector
      && SetupAssist.problemKind("claude 로그인이 필요해요") == .claudeLogin && SetupAssist.problemKind("gh auth login이 안 돼 있어요") == .ghLogin
      && SetupAssist.problemKind("GitHub CLI not logged in") == .ghLogin && SetupAssist.problemKind("git 레포를 찾지 못했어요") == .other
      && SetupAssist.problemHint(.slackConnector) != nil && SetupAssist.problemHint(.other) == nil)

  // onboard login
  check("onboard login: logged in, not finished, the bot's error, no error",
    OnboardLogin.failure(json(#"{"ok":true,"bot":{"loggedIn":true,"authMethod":"claude.ai"}}"#)) == nil
      && OnboardLogin.failure(json(#"{"ok":true,"bot":{"loggedIn":false}}"#)) != nil
      && OnboardLogin.failure(json(#"{"ok":false,"error":"승인 시간이 지났어요"}"#)) == "승인 시간이 지났어요"
      && OnboardLogin.failure(json(#"{"ok":false}"#)) == "연결하지 못했어요" && OnboardLogin.failure(json(#"{"ok":true}"#)) == nil)

  // What a finished run hands back.
  let r1 = OnboardRun.reply(stdout: Data("onboard: a log line\n{\"ok\":true,\"bot\":{}}\n\n".utf8), stderrTail: [], status: 0, cancelled: false, timedOut: false)
  let r2 = OnboardRun.reply(stdout: Data(), stderrTail: ["slackme-bot: unknown command onboard (try help)"], status: 2 << 8, cancelled: false, timedOut: false)
  let r3 = OnboardRun.reply(stdout: Data("not json\n".utf8), stderrTail: ["a", "b", "boom"], status: 3 << 8, cancelled: false, timedOut: false)
  let r4 = OnboardRun.reply(stdout: Data(#"{"ok":true}"#.utf8), stderrTail: [], status: 15, cancelled: true, timedOut: false)
  check("run reply: the last JSON line past log lines; an older bot's unknown command is unsupported",
    r1["ok"] as? Bool == true && r1["bot"] != nil && r2["unsupported"] as? Bool == true && r2["ok"] as? Bool == false)
  check("run reply: no JSON is an error naming the exit and the last stderr lines; 취소 and a timeout say so",
    r3["ok"] as? Bool == false && (r3["error"] as? String) == "봇이 답하지 않았어요 (종료 코드 3) · b · boom" && r4["cancelled"] as? Bool == true
      && (OnboardRun.reply(stdout: Data(), stderrTail: [], status: 9, cancelled: false, timedOut: true)["error"] as? String)?.contains("오래") == true
      && OnboardRun.reply(stdout: Data(#"{"no":"ok key"}"#.utf8), stderrTail: [], status: 0, cancelled: false, timedOut: false)["ok"] as? Bool == false)
  check("run reply: an answer from a program that exited by itself wins over a timeout that came meanwhile; a killed one's does not",
    OnboardRun.reply(stdout: Data(#"{"ok":true}"#.utf8), stderrTail: [], status: 0, cancelled: false, timedOut: true)["ok"] as? Bool == true
      && OnboardRun.reply(stdout: Data(#"{"ok":true}"#.utf8), stderrTail: [], status: 15, cancelled: false, timedOut: true)["ok"] as? Bool == false)

  // Prefill: never over what the owner typed (or cleared).
  let profile = disc?.profile
  let first = SetupAssist.prefill(.init(), last: .init(), profile: profile)
  check("prefill: empty fields take the profile (name, title, member id upper-cased)",
    first.fields == .init(name: "홍길동", role: "백엔드 엔지니어", slackId: "U0FAKEUSER1") && first.filled == first.fields)
  let typed = SetupAssist.prefill(.init(name: "내 이름", role: "", slackId: "  "), last: .init(), profile: profile)
  check("prefill: a typed field is kept; a blank one fills", typed.fields == .init(name: "내 이름", role: "백엔드 엔지니어", slackId: "U0FAKEUSER1") && typed.filled.name == "")
  var edited = first.fields
  edited.role = ""  // cleared by the owner
  edited.name = "길동"  // edited by the owner
  let again = SetupAssist.prefill(
    edited, last: first.filled, profile: OnboardProfile(userId: "U0FAKEUSER2", name: "새 이름", realName: nil, title: "새 직함", teamUrl: nil))
  check("prefill: on a second run, what Claude filled and nobody touched updates; edited or cleared fields stay",
    again.fields == .init(name: "길동", role: "", slackId: "U0FAKEUSER2") && again.filled.slackId == "U0FAKEUSER2" && again.filled.name == "홍길동")
  let noProfile = SetupAssist.prefill(.init(name: "x"), last: .init(), profile: nil)
  check("prefill: no display name uses the real name; an id that is no member id, or no profile, fills nothing",
    SetupAssist.prefill(.init(), last: .init(), profile: OnboardProfile(userId: "C0FAKECHAN1", name: nil, realName: "Gildong Hong")).fields
      == .init(name: "Gildong Hong", role: "", slackId: "")
      && noProfile.fields == .init(name: "x") && noProfile.filled == .init())
  check("prefill: a name init would refuse is cleaned (quotes, #, one line, 60); a title is one line of 120",
    SetupAssist.cleanName("Kim \"K\"  Lee #1\nsecond") == "Kim K Lee 1" && SetupAssist.cleanName(String(repeating: "가", count: 70))?.count == 60
      && SetupAssist.cleanName("\"#\"") == nil && SetupAssist.cleanRole("한 줄\n두 줄") == "한 줄" && SetupAssist.cleanRole(String(repeating: "x", count: 130))?.count == 120)

  // The lists.
  let found = SetupAssist.mergeChannels([], disc?.channels ?? [])
  check("lists: found channels in order, the suggested ones on", found.map(\.id) == ["C0FAKECHAN1", "C0FAKECHAN2"] && found.map(\.on.call) == [true, false])
  var mine = found
  mine[0].on.set(.call, false)
  let rerun = SetupAssist.mergeChannels(mine, [OnboardChannel(id: "C0FAKECHAN1", name: "fake-dev", link: nil, reason: "", suggested: true),
    OnboardChannel(id: "C0FAKECHAN3", name: "fake-new", link: nil, reason: "새로 찾음", suggested: true)])
  check("lists: a second run keeps the owner's switches and order, adds new ones (on when suggested)",
    rerun.map(\.id) == ["C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN3"] && rerun.map(\.on.call) == [false, false, true] && rerun[0].reason == "최근 2주에 40번 말했어요"
      && rerun[0].link == ws + "/archives/C0FAKECHAN1")
  let preset = SetupAssist.presetItems("https://github.com/fakeorg/fake-api\nnot a repo line\nfakeorg/team-lib\nfakeorg/team-lib")
  let repos = SetupAssist.mergeRepos(preset, disc?.repos ?? [])
  check("lists: the team's preset repos are ticked items; a found one already there keeps its tick and gains its folder",
    preset.map(\.slug) == ["fakeorg/fake-api", "fakeorg/team-lib"] && preset.allSatisfy(\.checked)
      && repos.map(\.slug) == ["fakeorg/fake-api", "fakeorg/team-lib", "fakeorg/fake-web"] && repos.map(\.checked) == [true, true, false]
      && repos[0].localPath == "/home/o/code/fake-api" && repos[0].reason == "최근 커밋")

  // 시작: the exact init request.
  let pastedItem = SetupChannelItem(id: "C0FAKECHAN3", name: "팀-가짜", reason: "", link: nil, suggested: false, on: .new, typed: true)
  var draft = SetupAssist.Draft(
    name: " 홍길동 ", role: "백엔드 엔지니어", pronoun: "she", slackId: "u0fakeuser1", channels: found + [pastedItem],
    repos: repos, typedRepos: "fakeorg/fake-api\nhttps://github.com/fakeorg/extra.git", teamUrl: ws + "/")
  let want: [String: Any] = [
    "kind": "init", "principal": ["name": "홍길동", "pronoun": "she", "role": "백엔드 엔지니어"], "slackUserId": "U0FAKEUSER1", "postMode": "shadow",
    "channels": [["id": "C0FAKECHAN1", "name": "fake-dev"], ["id": "C0FAKECHAN3", "name": "팀-가짜"]],
    "repos": ["https://github.com/fakeorg/fake-api", "https://github.com/fakeorg/team-lib", "https://github.com/fakeorg/extra"], "workspaceUrl": ws,
  ]
  let built = SetupAssist.request(draft)
  check("시작: channels with 부르면 답해요 on (found, then pasted), ticked then typed repos, each once, the rest left out, the workspace from the profile, 연습 모드",
    built.error == nil && canonical(built.op) == canonical(want))
  let plain = SetupAssist.request(SetupAssist.Draft(name: "홍길동", slackId: "U0FAKEUSER1", repos: [SetupRepoItem(url: "https://github.com/fakeorg/x", reason: "", localPath: nil, suggested: false, checked: false)]))
  check("시작: nothing ticked or typed sends exactly the old minimal request (no role, channels, repos or workspace)",
    canonical(plain.op) == canonical(["kind": "init", "principal": ["name": "홍길동", "pronoun": "they"], "slackUserId": "U0FAKEUSER1", "postMode": "shadow"] as [String: Any]))
  draft.channels = found + [SetupChannelItem(id: "C0FAKECHAN4", name: "", reason: "", link: "https://other0fake.\(slack)/archives/C0FAKECHAN4", suggested: false, on: .new, typed: true)]
  draft.teamUrl = nil
  check("시작: a pasted link's workspace comes first", SetupAssist.request(draft).op?["workspaceUrl"] as? String == "https://other0fake.\(slack)")
  draft.channels = found
  check("시작: else a listed channel's link", SetupAssist.request(draft).op?["workspaceUrl"] as? String == ws)
  draft.channels = []
  check("시작: else none", SetupAssist.request(draft).op?["workspaceUrl"] == nil)
  func refused(_ change: (inout SetupAssist.Draft) -> Void) -> String? {
    var d = draft
    change(&d)
    return SetupAssist.request(d).error
  }
  check("시작: what init would refuse is said before anything is sent",
    refused { $0.name = "" } == "이름을 넣어 주세요" && refused { $0.name = "a \"b\"" }?.contains("따옴표") == true
      && refused { $0.slackId = "C0FAKECHAN1" }?.contains("멤버 ID") == true && refused { $0.role = "a\nb" }?.contains("한 줄") == true
      && refused { $0.typedRepos = "https://gitlab.example.com/x/y" }?.contains("레포") == true)

  // When 시작 is on.
  check("시작 on: a name, a member id in shape, then Claude for the bot",
    SetupAssist.startBlocker(name: " ", slackId: "U0FAKEUSER1", connected: true) == "이름을 넣어 주세요"
      && SetupAssist.startBlocker(name: "홍길동", slackId: "", connected: true) == "Slack 멤버 ID를 넣어 주세요"
      && SetupAssist.startBlocker(name: "홍길동", slackId: "C0FAKECHAN1", connected: true)?.contains("확인") == true
      && SetupAssist.startBlocker(name: "홍길동", slackId: "U0FAKEUSER1", connected: false)?.contains("Claude") == true
      && SetupAssist.startBlocker(name: "홍길동", slackId: "u0fakeuser1", connected: true) == nil)
  var tokenOnly = OnboardStatus()
  tokenOnly.botToken = true
  check("시작 on: Claude is the bot's login or a token (the status's, .env's, or typed); not a blank paste, an unknown or failed status",
    SetupAssist.connected(.known(botIn), envToken: false, typed: "") && SetupAssist.connected(.known(tokenOnly), envToken: false, typed: "")
      && SetupAssist.connected(.unknown, envToken: true, typed: "") && SetupAssist.connected(.unsupported, envToken: false, typed: " sk-ant-oat01-x ")
      && !SetupAssist.connected(.unknown, envToken: false, typed: "  \n") && !SetupAssist.connected(.known(OnboardStatus()), envToken: false, typed: "")
      && !SetupAssist.connected(.failed("x"), envToken: false, typed: "") && !SetupAssist.connected(.unsupported, envToken: false, typed: ""))

  // The dashboard strip and 설정 › 나.
  let states: [ClaudeLinkState] = [.unknown, .unsupported, .failed("x"), .known(botIn), .known(tokenOnly), .known(OnboardStatus())]
  check("strip: never with a token in .env, or before .env was looked at",
    states.allSatisfy { !SetupAssist.needsConnect(tokenSet: true, link: $0) && !SetupAssist.needsConnect(tokenSet: nil, link: $0) })
  check("strip: no token: said when the bot has no login, or has no `onboard` (the token rule, as before); not before the status answers or when it failed",
    states.map { SetupAssist.needsConnect(tokenSet: false, link: $0) } == [false, true, false, false, false, true])
  check("설정 › 나: the bot's login, a token, 연결 필요, or nothing yet",
    SetupAssist.settingsLine(tokenSet: false, link: .known(botIn))?.value == "연결됨 · 봇의 Claude 로그인"
      && SetupAssist.settingsLine(tokenSet: true, link: .unknown)?.value == "연결됨 · 토큰"
      && SetupAssist.settingsLine(tokenSet: false, link: .known(tokenOnly))?.value == "연결됨 · 토큰"
      && SetupAssist.settingsLine(tokenSet: false, link: .known(OnboardStatus()))?.level == .warn
      && SetupAssist.settingsLine(tokenSet: false, link: .failed("timeout")) == ReadyLine(value: "확인하지 못했어요", level: .warn, detail: "timeout")
      && SetupAssist.settingsLine(tokenSet: false, link: .unknown) == nil)

  check("discover steps: by time, the last one held until the answer",
    SetupAssist.step(elapsed: 0) == 0 && SetupAssist.step(elapsed: 20) == 1 && SetupAssist.step(elapsed: 600) == 2 && SetupAssist.steps.count == 3)
  check("repo addresses: GitHub remotes and web addresses only",
    SetupAssist.repoURL("ssh://\(SetupAssist.gitAt)/fakeorg/a.git") == "https://github.com/fakeorg/a" && SetupAssist.repoURL("github.com/fakeorg/b/") == "https://github.com/fakeorg/b"
      && SetupAssist.repoURL("fakeorg/c") == nil && SetupAssist.repoURL("https://github.com/fakeorg/d/tree/main") == nil)

  // The command the page runs, beside the bot's.
  let home = "/home/o", repo = "/home/o/repo", bin = "/home/o/repo/swift/.build/release/slackme-bot"
  let swiftLaunch = BotLaunch(node: "", path: "/n:/usr/bin", engine: "swift", bin: bin)
  let exec: (String) -> Bool = { $0.hasSuffix("/slackme-bot") }
  func onboard(_ engine: BotEngine, _ mode: AppMode, bundled: String? = nil, launch: BotLaunch? = nil, isExec: @escaping (String) -> Bool = exec) -> NodeCommand? {
    SwiftBot.onboardCommand(
      "discover", engine: engine, mode: mode, codeRoot: mode == .dev ? repo : "/A.app/Contents/Resources/bot", dataRoot: "/d r", base: ["HOME": home, "SLACKME_TEST_NOW": "x"],
      bundledBot: bundled, devLaunch: launch, claude: "/home/o/.local/bin/claude", home: home, isExecutable: isExec)
  }
  let dev = onboard(.swift, .dev, launch: swiftLaunch)
  let shipped = onboard(.swift, .bundled, bundled: "/A.app/Contents/MacOS/slackme-bot")
  check("onboard command: the bot's binary, `onboard <sub> --data-root <data root>`, its code root and environment",
    dev?.argv == [bin, "onboard", "discover", "--data-root", "/d r"] && dev?.cwd == repo && dev?.env["SLACKME_DATA_ROOT"] == "/d r" && dev?.env["PATH"] == "/n:/usr/bin"
      && dev?.env["SLACKME_TEST_NOW"] == nil && shipped?.argv.first == "/A.app/Contents/MacOS/slackme-bot"
      && shipped?.env["PATH"]?.hasPrefix("/A.app/Contents/MacOS:/home/o/.local/bin:") == true)
  check("onboard command: none for the node engine or without the binary (the manual path)",
    onboard(.node, .dev, launch: swiftLaunch) == nil && onboard(.swift, .dev, launch: swiftLaunch, isExec: { _ in false }) == nil
      && onboard(.swift, .bundled, bundled: nil) == nil)
  check("onboard command: a one-off run is never taken for a running bot", dev.map { !isBotProcess(exe: $0.argv[0], args: $0.argv) } == true)
}

// MARK: - --onboard-test

/// `SlackMe --onboard-test <empty dir>`: the runner against stub programs it writes into `dir` (never the real bot): the
/// JSON line read past stderr progress and stdout log lines, the subcommand and data root passed, an older bot's
/// "unknown command" as unsupported, no JSON as an error, 취소 stopping the whole group (a grandchild included), a run past
/// its time stopped, a child left holding the pipes stopped when its parent ends.
@MainActor
func onboardTest(_ dir: String) -> Bool {
  var ok = true
  func check(_ name: String, _ cond: Bool) {
    print("\(cond ? "PASS" : "FAIL") \(name)")
    ok = ok && cond
  }
  func wait(_ sec: Double, until: () -> Bool) {
    let end = Date().addingTimeInterval(sec)
    while Date() < end && !until() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
  }
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  func stub(_ name: String, _ body: String) -> String {
    let path = dir + "/" + name
    try? ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    chmod(path, 0o755)
    return path
  }
  func command(_ exe: String, _ kind: OnboardRun.Kind) -> NodeCommand {
    NodeCommand(argv: [exe, "onboard", kind.rawValue, "--data-root", dir + "/data r"], cwd: dir, env: ["PATH": "/usr/bin:/bin"], note: nil)
  }
  final class Got {
    var reply: [String: Any]?
    var lines: [String] = []
  }
  func run(_ kind: OnboardRun.Kind, _ exe: String, timeout: Double? = nil) -> (Got, OnboardRun?) {
    let g = Got()
    let r = OnboardRun.start(kind, command: command(exe, kind), timeout: timeout, progress: { g.lines.append($0) }) { g.reply = $0 }
    return (g, r)
  }
  func finish(_ g: Got, _ sec: Double = 10) -> [String: Any]? {
    wait(sec) { g.reply != nil }
    return g.reply
  }
  let slackDomain = ["slack", "com"].joined(separator: ".")

  let status = stub("status", """
    echo 'checking claude' >&2
    echo 'a log line on stdout'
    printf '%s\\n' '{"ok":true,"claude":{"path":"/home/o/.local/bin/claude","version":"2.1.346 (Claude Code)","user":{"loggedIn":true,"authMethod":"claude.ai","email":"owner@example.com"},"bot":{"loggedIn":false,"token":true}},"gh":{"path":null,"loggedIn":false}}'
    echo 'done' >&2
    """)
  let (g1, _) = run(.status, status)
  let s1 = finish(g1).flatMap(OnboardStatus.parse)
  wait(1) { g1.lines.count >= 2 }
  check("status: its JSON line read past a stdout log line; stderr lines passed on in order",
    s1?.userLoggedIn == true && s1?.botToken == true && g1.lines == ["checking claude", "done"])

  let args = stub("args", #"printf '{"ok":true,"args":"%s","pwd":"%s","path":"%s"}\n' "$*" "$(pwd -P)" "$PATH""#)
  let (g2, _) = run(.discover, args)
  let a2 = finish(g2)
  func real(_ p: String) -> String { URL(fileURLWithPath: p).resolvingSymlinksInPath().path }
  check("discover: the subcommand and data root reach the program, in its folder, with exactly its environment",
    a2?["args"] as? String == "onboard discover --data-root \(dir)/data r" && (a2?["pwd"] as? String).map { real($0) == real(dir) } == true
      && a2?["path"] as? String == "/usr/bin:/bin")

  let discover = stub("discover", """
    echo 'Slack 프로필 읽는 중' >&2
    printf '%s\\n' '{"ok":true,"profile":{"userId":"U0FAKEUSER1","name":"홍길동","teamUrl":"https://team0fake.\(slackDomain)/"},"channels":[{"id":"C0FAKECHAN1","name":"fake-dev","reason":"자주 말함","suggested":true}],"repos":[],"problems":[]}'
    """)
  let (g3, _) = run(.discover, discover)
  let d3 = finish(g3).flatMap(OnboardDiscovery.parse)
  check("discover: Korean progress and the reply read", d3?.profile?.name == "홍길동" && d3?.channels.first?.id == "C0FAKECHAN1" && g3.lines == ["Slack 프로필 읽는 중"])

  let unknown = stub("unknown", "echo 'slackme-bot: unknown command onboard (try help)' >&2\nexit 2")
  let (g4, _) = run(.status, unknown)
  check("an older slackme-bot (unknown command) is unsupported", finish(g4)?["unsupported"] as? Bool == true)

  let garbage = stub("garbage", "echo 'not json'\necho 'boom' >&2\nexit 3")
  let (g5, _) = run(.status, garbage)
  let r5 = finish(g5)
  let e5 = r5?["error"] as? String ?? ""
  check("no JSON: an error naming the exit and stderr", r5?["ok"] as? Bool == false && e5.contains("종료 코드 3") && e5.contains("boom"))

  let pidFile = dir + "/grandchild.pid"
  let slow = stub("slow", "sleep 300 &\necho $! > '\(pidFile)'\necho '최근 대화가 많은 채널 찾는 중' >&2\nwait")
  let (g6, r6) = run(.discover, slow)
  wait(5) { FileManager.default.fileExists(atPath: pidFile) && !g6.lines.isEmpty }
  let grandchild = (try? String(contentsOfFile: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
  let leader = r6?.pid ?? 0
  check("취소: started as the leader of its own group, a grandchild in it (\(leader), \(grandchild))",
    leader > 1 && getpgid(leader) == leader && grandchild > 1 && getpgid(grandchild) == leader)
  r6?.cancel()
  let c6 = finish(g6, 8)
  wait(3) { !isAlive(grandchild) && !groupAlive(leader) }  // an orphan is reaped by launchd a moment later
  check("취소: the reply says cancelled; the program and its grandchild are gone",
    c6?["cancelled"] as? Bool == true && !isAlive(leader) && !isAlive(grandchild) && !groupAlive(leader))

  let hang = stub("hang", "echo 'waiting' >&2\nsleep 300")
  let (g7, r7) = run(.login, hang, timeout: 1)
  let t7 = finish(g7, 8)
  wait(3) { !groupAlive(r7?.pid ?? 0) }
  check("timeout: a run past its time is stopped and says so",
    t7?["ok"] as? Bool == false && (t7?["error"] as? String)?.contains("오래") == true && !groupAlive(r7?.pid ?? 0))

  let left = stub("left", "(sleep 300 &)\necho '{\"ok\":true,\"left\":true}'")
  let started = Date()
  let (g8, r8) = run(.status, left)
  let l8 = finish(g8, 8)
  let took = Date().timeIntervalSince(started)
  wait(3) { !groupAlive(r8?.pid ?? 0) }
  check("a child left holding the pipes is stopped when its parent ends (answered in \(String(format: "%.1f", took)) s)",
    l8?["left"] as? Bool == true && took < 6 && !groupAlive(r8?.pid ?? 0))

  let escapedPid = dir + "/escaped.pid"
  let escaped = stub("escaped", "set -m\nsleep 30 &\necho $! > '\(escapedPid)'\necho '{\"ok\":true,\"escaped\":true}'")
  let started2 = Date()
  let (g10, _) = run(.status, escaped)
  let e10 = finish(g10, 10)
  let took2 = Date().timeIntervalSince(started2)
  if let p = (try? String(contentsOfFile: escapedPid, encoding: .utf8)).flatMap({ pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), p > 1 { kill(p, SIGKILL) }
  check("a descendant that left the group (job control) and holds the pipes does not hold the answer (answered in \(String(format: "%.1f", took2)) s)",
    e10?["escaped"] as? Bool == true && took2 < 5)

  // onboard channel (Channels.swift): the pasted inputs after the data root, each name back; a removed row stops a run
  // left with nothing to ask.
  let ws = "https://team0fake.\(slackDomain)"
  let channelArgs = stub("channel-args", #"printf '{"ok":true,"args":"%s"}\n' "$*""#)
  let g12 = Got()
  OnboardRun.start(
    .channel, command: NodeCommand(argv: [channelArgs, "onboard", "channel", "--data-root", dir + "/data r", "\(ws)/archives/C0FAKECHAN1", "C0FAKECHAN2"], cwd: dir, env: ["PATH": "/usr/bin:/bin"], note: nil)
  ) { g12.reply = $0 }
  check("channel: the pasted inputs reach the program after the data root, in order",
    finish(g12)?["args"] as? String == "onboard channel --data-root \(dir)/data r \(ws)/archives/C0FAKECHAN1 C0FAKECHAN2")
  let named = stub("channel-names", """
    shift 4
    printf '{"ok":true,"channels":['
    sep=''
    for a in "$@"; do
      case "$a" in
        *C0FAKECHAN1*) printf '%s{"input":"%s","id":"C0FAKECHAN1","name":"#fake-dev","link":null,"teamUrl":"\(ws)/","problem":null}' "$sep" "$a" ;;
        *) printf '%s{"input":"%s","id":null,"name":null,"link":null,"teamUrl":null,"problem":"채널을 볼 수 없어요"}' "$sep" "$a" ;;
      esac
      sep=','
    done
    printf ']}\\n'
    """)
  final class Heard { var answers: [String: ChannelAnswer]? }
  func lookup(_ exe: String) -> ChannelLookup {
    let l = ChannelLookup()
    l.command = { NodeCommand(argv: [exe, "onboard", "channel", "--data-root", dir + "/data r"] + $0, cwd: dir, env: ["PATH": "/usr/bin:/bin"], note: nil) }
    return l
  }
  let both = [ChannelLink(input: "\(ws)/archives/C0FAKECHAN1", id: "C0FAKECHAN1", workspace: ws), ChannelLink(input: "C0FAKECHAN2", id: "C0FAKECHAN2", workspace: nil)]
  let l1 = lookup(named)
  let h1 = Heard()
  l1.find(both) { h1.answers = $0 }
  let lookingAtFirst = l1.state["C0FAKECHAN1"] == .looking && l1.looking
  wait(10) { h1.answers != nil }
  check("channel: looking until the bot answers; then the name (# dropped) and the workspace, the other not found with its reason",
    lookingAtFirst && h1.answers?["C0FAKECHAN1"] == ChannelAnswer(name: "fake-dev", workspace: ws, problem: nil)
      && h1.answers?["C0FAKECHAN2"] == ChannelAnswer(name: nil, workspace: nil, problem: "채널을 볼 수 없어요")
      && l1.state["C0FAKECHAN1"] == nil && l1.state["C0FAKECHAN2"] == .failed("채널을 볼 수 없어요") && !l1.looking)
  let older = lookup(stub("channel-older", "echo '사용법: slackme-bot onboard status | discover | login' >&2\nexit 2"))
  let h2 = Heard()
  older.find(both) { h2.answers = $0 }
  wait(10) { h2.answers != nil }
  check("channel: an older bot (its usage error, exit 2) leaves both quietly not found",
    h2.answers?.count == 2 && h2.answers?.values.allSatisfy { $0 == ChannelAnswer() } == true && older.state["C0FAKECHAN2"] == .failed(nil))
  let slowPid = dir + "/channel-slow.pid"
  let slow2 = lookup(stub("channel-slow", "echo $$ > '\(slowPid)'\nsleep 300"))
  let h3 = Heard()
  slow2.find(both) { h3.answers = $0 }
  wait(5) { FileManager.default.fileExists(atPath: slowPid) }
  let slowLeader = (try? String(contentsOfFile: slowPid, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
  slow2.forget("C0FAKECHAN1")
  wait(1) { false }
  let stillAsking = slowLeader > 1 && isAlive(slowLeader) && slow2.state["C0FAKECHAN2"] == .looking
  slow2.forget("C0FAKECHAN2")
  wait(6) { !isAlive(slowLeader) && !groupAlive(slowLeader) }
  wait(1) { false }
  check("channel: one row removed, the run goes on for the other; the last removed, it stops and nothing is said",
    stillAsking && !isAlive(slowLeader) && !groupAlive(slowLeader) && h3.answers == nil && !slow2.looking)

  let g9 = Got()
  let missing = OnboardRun.start(.status, command: nil) { g9.reply = $0 }
  check("no command (the node engine): nothing runs, unsupported", missing == nil && finish(g9, 2)?["unsupported"] as? Bool == true)
  return ok
}
#endif
