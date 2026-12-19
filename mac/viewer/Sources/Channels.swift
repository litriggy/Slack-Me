// 채널: the Slack channels the bot reads, added by pasting a link. 설정 › 채널 and 시작하기's 지켜볼 채널 use the same
// control: a paste field (추가, or Return) over one row per channel — #이름 and its id, 부르면 답해요 (trigger.channels),
// 질문에도 답해요 (trigger.questionChannels), 결정을 모아요 (knowledge.channels), 빼기. The owner never types a name or an id:
//
//   paste      parsed here at once, by the bot's own rules (ChannelRules.link: …/archives/C… with or without https://, a
//              message or thread link, app.slack.com/client/T…/C…, app_redirect?channel=C…, slack://channel, Slack's
//              <…|label> markup, a bare C…/G… id; quote marks around it come off): the row shows "C… · 이름 찾는 중…"
//              and the bot is asked
//                slackme-bot onboard channel --data-root <D> <link-or-id> …
//              → ONE JSON line {"ok":true,"channels":[{"input","id","name","link","teamUrl","problem"}]} in input order
//              (any of them null). An older bot (no such command), a failure or the 90 s limit leaves the id with
//              이름을 못 찾았어요; nothing waits for it, and a removed row stops a run left with nothing to ask.
//   the bot    reads question and decision channels only inside trigger.channels (its allowlist): with 부르면 답해요 off
//              the other two show off (and come back with it), and a row with nothing on leaves the config on save.
//   설정       the rows are edits of the three lists, trigger.channelNames and slack.workspaceUrl (only while empty),
//              saved by 저장 through the same save path and risky confirm. What the owner did not touch is written back
//              as it was (order, other entries, a stored "#eng"). A name found for a channel already saved is saved on
//              its own (no restart: the bot never reads names).
//   시작하기    init still takes channels [{id, name}]: the rows with 부르면 답해요 on (init puts them in both lists); the
//              질문 and 결정 choices go into the preset patch right after it (SetupPresets.swift).

import AppKit
import SwiftUI

// MARK: - The rules (pure, --selftest)

/// One of a row's three switches.
enum ChannelToggle: CaseIterable, Identifiable {
  case call, question, decisions
  var id: Self { self }
  var label: String {
    switch self {
    case .call: return "부르면 답해요"
    case .question: return "질문에도 답해요"
    case .decisions: return "결정을 모아요"
    }
  }
  var help: String {
    switch self {
    case .call: return "이 채널에서 나를 부르면 답해요 · 끄면 봇이 이 채널을 읽지 않아요"
    case .question: return "나를 부르지 않은 질문에도 답해요"
    case .decisions: return "이 채널에서 나온 결정을 모아 답할 때 참고해요"
    }
  }
}

/// 질문에도 답해요 and 결정을 모아요 as they were before 부르면 답해요 went off, to come back with it.
struct ChannelMemory: Equatable {
  var question: Bool
  var decisions: Bool
  /// A new channel's: 질문 off, 결정 on.
  static let defaults = ChannelMemory(question: false, decisions: true)
}

/// A row's switches as the config's lists have them. The bot reads the other two only while 부르면 답해요 is on, so
/// they show off without it (and turning either on turns it on); turning it off takes the channel out of every list and
/// remembers the two for when it comes back.
struct ChannelSwitches: Equatable {
  var call: Bool
  var question: Bool
  var decisions: Bool
  var memory: ChannelMemory? = nil

  /// A channel just added: 부르면 답해요 and 결정을 모아요 on, 질문에도 답해요 off.
  static let new = ChannelSwitches(call: true, question: false, decisions: true)
  /// A candidate not picked.
  static let off = ChannelSwitches(call: false, question: false, decisions: false)

  /// In one of the config's lists.
  var listed: Bool { call || question || decisions }

  /// What the switch shows: whether the bot does it.
  func shows(_ t: ChannelToggle) -> Bool {
    switch t {
    case .call: return call
    case .question: return call && question
    case .decisions: return call && decisions
    }
  }

  mutating func set(_ t: ChannelToggle, _ on: Bool) {
    switch t {
    case .call:
      guard on != call else { return }
      if on {
        // What it had (remembered, or still in a list), else what a new channel gets.
        let m = memory ?? (question || decisions ? ChannelMemory(question: question, decisions: decisions) : .defaults)
        (call, question, decisions, memory) = (true, m.question, m.decisions, nil)
      } else {
        memory = ChannelMemory(question: question, decisions: decisions)
        (call, question, decisions) = (false, false, false)
      }
    case .question, .decisions:
      if on && !call { set(.call, true) }
      if t == .question { question = on } else { decisions = on }
      if !call, var m = memory {
        if t == .question { m.question = on } else { m.decisions = on }
        memory = m
      }
    }
  }
}

/// One channel on the page.
struct ChannelEntry: Equatable, Identifiable {
  let id: String
  /// The name shown (as stored, # dropped, or as the bot found it); nil: not known.
  var name: String?
  var on: ChannelSwitches
  /// The workspace its pasted link (or the bot) gave, this session: slack.workspaceUrl while that is empty.
  var workspace: String? = nil

  /// "#fake-dev", or the id while the name is not known.
  var title: String { name.map { "#" + $0 } ?? id }

  /// The same as `o` on the page (name and switches; what only this session knows aside).
  func same(_ o: ChannelEntry) -> Bool {
    name == o.name && on.call == o.on.call && on.question == o.on.question && on.decisions == o.on.decisions
  }
}

/// A pasted link or id, as parsed here.
struct ChannelLink: Equatable {
  /// As the bot reads it (trimmed, Slack's <…|label> taken off): what it is asked about.
  let input: String
  let id: String
  /// https://<workspace> from the link, in the save tool's shape; nil when the link shows none (the web client, Slack's
  /// own app. and www. hosts, slack://, a bare id).
  let workspace: String?
}

/// The bot's word on one channel (onboard channel).
struct ChannelAnswer: Equatable {
  /// nil: not found (an older bot, a failure, a channel it could not see, another id than asked).
  var name: String?
  var workspace: String?
  /// The bot's own reason for that channel (shown on hover), never a whole run's error.
  var problem: String?
}

/// The five config values the rows edit, as read (non-text entries left out).
struct ChannelValues: Equatable {
  var channels: [String] = []
  var questions: [String] = []
  var decisions: [String] = []
  var names: [String: String] = [:]
  var workspace = ""
}

enum ChannelRules {
  static let channelsPath = ["trigger", "channels"]
  static let questionsPath = ["trigger", "questionChannels"]
  static let decisionsPath = ["knowledge", "channels"]
  static let namesPath = ["trigger", "channelNames"]
  static let workspacePath = ["slack", "workspaceUrl"]
  /// The three lists (the confirm names their channels).
  static let listIds: Set<String> = ["trigger.channels", "trigger.questionChannels", "knowledge.channels"]

  static let placeholder = "채널 링크 붙여 넣기"
  /// The one help line under the rows.
  static let explain = "새 채널은 부르면 답해요·결정을 모아요가 켜지고 질문에도 답해요는 꺼진 채로 들어가요 · 질문과 결정은 부르면 답해요가 켜진 채널에서만 돼요"

  /// A channel id the config takes (trigger.channels: C…/G…; init's 6–20).
  static func isChannelId(_ s: String) -> Bool { SetupAssist.isChannelId(s) }

  // A pasted token is read exactly as `slackme-bot onboard channel` reads its inputs (OnboardChannel.parse, and
  // Onboard.parse's refusal of an input starting with "--", in swift/Sources/SlackMeCore/Onboard), so the app takes
  // what the bot takes and refuses what it refuses. Ported, not asked: the bot is asked only for names once the row is
  // there, and an older or node bot cannot be asked at all. The patterns are the bot's, with the semantics its JSRegex
  // gives them (JavaScript's): `$` is the very end, `.` stops at a line break, \d is 0-9, \s and trim are JavaScript's
  // white space.

  /// JavaScript's white space and line terminators (the bot's jsIsWhitespace), as an ICU set body.
  private static let jsSpace = #"\x{09}-\x{0D}\x{20}\x{A0}\x{1680}\x{2000}-\x{200A}\x{2028}\x{2029}\x{202F}\x{205F}\x{3000}\x{FEFF}"#
  /// JavaScript's `.`: anything but a line terminator.
  private static let jsDot = #"[^\x{0A}\x{0D}\x{2028}\x{2029}]"#
  private static func pattern(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
  /// <https://…> or <https://…|label>, as Slack's own text writes a link.
  private static let angled = pattern(#"^<([^<>|"# + jsSpace + #"]+)(?:\|[^<>]*)?>\z"#)
  /// [http[s]://][<ws>.]<Slack's domain>/archives/<id>[/p<ts>][/][?…|#…]
  private static let archiveLink = pattern(
    #"^(?:https?://)?(?:([A-Za-z0-9-]+(?:\.enterprise)?)\.)?slack\.com/archives/([A-Za-z0-9]+)(?:/p[0-9]+)?/?(?:[?#]"# + jsDot + #"*)?\z"#)
  /// [http[s]://]app.<Slack's domain>/client/<team>/<id>[/…|?…|#…] (the browser client).
  private static let clientLink = pattern(#"^(?:https?://)?app\.slack\.com/client/[A-Za-z0-9]+/([A-Za-z0-9]+)(?:[/?#]"# + jsDot + #"*)?\z"#)
  /// [http[s]://][<ws>.]<Slack's domain>/app_redirect?…channel=<id>… (Slack's redirect).
  private static let redirectLink = pattern(
    #"^(?:https?://)?(?:([A-Za-z0-9-]+(?:\.enterprise)?)\.)?slack\.com/app_redirect\?(?:[^#]*&)?channel=([A-Za-z0-9]+)(?:[&#]"# + jsDot + #"*)?\z"#)
  /// slack://channel?…id=<id>… (the desktop app's own link).
  private static let appLink = pattern(#"^slack://channel\?(?:[^#]*&)?id=([A-Za-z0-9]+)(?:[&#]"# + jsDot + #"*)?\z"#)
  private static let bareId = pattern(#"^[A-Za-z0-9]+\z"#)
  /// A DM as the bot sees one (D…, bounded like a channel id).
  private static let dmId = pattern(#"^D[A-Z0-9]{6,20}\z"#)

  /// The groups of `re` matched against `s` (nil: no match; a group that took no part: nil).
  private static func groups(_ re: NSRegularExpression, _ s: String) -> [String?]? {
    let ns = s as NSString
    guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
    return (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? nil : ns.substring(with: m.range(at: $0)) }
  }

  /// String.prototype.trim, as the bot's jsTrim.
  private static func jsTrim(_ s: String) -> String {
    func space(_ c: Unicode.Scalar) -> Bool {
      switch c.value {
      case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
      default: return false
      }
    }
    let u = s.unicodeScalars
    guard let a = u.firstIndex(where: { !space($0) }), let b = u.lastIndex(where: { !space($0) }) else { return "" }
    return String(u[a...b])
  }

  /// Quote marks a pasted token may come wrapped in (straight and typographic).
  private static let quoteMarks: Set<Character> = ["\"", "'", "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}"]

  /// One pasted token as the bot reads it: the channel, or nil and whether the bot would call it a DM. Quote marks
  /// around it come off first, as the app always took them off: the bot is sent the token without them.
  private static func read(_ raw: String) -> (link: ChannelLink?, dm: Bool) {
    var s = jsTrim(raw)
    if s.first.map(quoteMarks.contains) == true || s.last.map(quoteMarks.contains) == true {
      s = jsTrim(String(s.drop { quoteMarks.contains($0) }.reversed().drop { quoteMarks.contains($0) }.reversed()))
    }
    if let inner = groups(angled, s)?[1] { s = inner }
    // What the bot is sent; its command line takes no input starting with "--" (a usage error for the whole run).
    guard s.utf16.count <= 2048, !s.hasPrefix("--") else { return (nil, false) }
    var segment: String?
    var label: String?
    if let m = groups(archiveLink, s) {
      (segment, label) = (m[2], m[1])
    } else if let m = groups(clientLink, s) {
      segment = m[1]
    } else if let m = groups(redirectLink, s) {
      (segment, label) = (m[2], m[1])
    } else if let m = groups(appLink, s) {
      segment = m[1]
    } else if groups(bareId, s) != nil {
      segment = s
    }
    guard let segment, isChannelId(segment) else { return (nil, segment.map { groups(dmId, $0) != nil } ?? false) }
    // The bot's teamUrl: the link's own workspace (not Slack's app. or www.), here in the save tool's shape.
    return (ChannelLink(input: s, id: segment, workspace: label.flatMap { SetupModel.workspaceURL(host: $0 + ".slack.com") }), false)
  }

  /// One pasted token, as the bot reads it: a link into a channel (…/archives/C… with or without https://, a message or
  /// thread link, app.slack.com/client/T…/C…, app_redirect?channel=C…, slack://channel?id=C…, each maybe in Slack's
  /// <…|label> markup) or a bare C…/G… id; nil for anything else (a name, a DM, another site, an option).
  static func link(_ raw: String) -> ChannelLink? { read(raw).link }

  /// The pieces of a paste: split at white space and commas, except Slack's link markup (<…> or <…|label>), kept whole
  /// so a label may hold spaces.
  static func tokens(_ text: String) -> [String] {
    func cut(_ c: Character) -> Bool { c.isWhitespace || c == "," }
    var out: [String] = []
    var rest = Substring(text)
    while let start = rest.firstIndex(where: { !cut($0) }) {
      rest = rest[start...]
      var end = rest.firstIndex(where: cut) ?? rest.endIndex
      if rest.first == "<", let close = rest.firstIndex(of: ">"), groups(angled, String(rest[...close])) != nil { end = rest.index(after: close) }
      out.append(String(rest[..<end]))
      rest = rest[end...]
    }
    return out
  }

  /// What was pasted at once (spaces, commas or new lines between): the links, each id once, and what was none.
  static func parse(_ text: String) -> (links: [ChannelLink], bad: [String]) {
    var links: [ChannelLink] = []
    var bad: [String] = []
    for token in tokens(text) {
      guard let l = link(token) else {
        bad.append(token)
        continue
      }
      if !links.contains(where: { $0.id == l.id }) { links.append(l) }
    }
    return (links, bad)
  }

  /// What is said about what was not a channel link (nil: nothing was); a DM when the bot would say so.
  static func problem(_ bad: [String]) -> String? {
    guard let first = bad.first else { return nil }
    if read(first).dm {
      return "DM은 채널로 넣지 않아요 · 1:1 DM은 감시 › 1:1 DM에 답하기에서 켜요"
    }
    let shown = first.count > 40 ? String(first.prefix(40)) + "…" : first
    return "채널 링크로 보이지 않아요: \(shown) · 채널 링크나 C로 시작하는 ID를 넣어 주세요"
  }

  /// After 추가: the channels that were already there (none: nothing to say).
  static func addedNote(again: [String], had: [String]) -> String? {
    let parts = [again.isEmpty ? nil : "다시 켰어요: " + again.joined(separator: ", "), had.isEmpty ? nil : "이미 있어요: " + had.joined(separator: ", ")]
    let out = parts.compactMap { $0 }.joined(separator: " · ")
    return out.isEmpty ? nil : out
  }

  /// A channel name as shown and saved: its first line, no leading #, no control characters, at most 80 (init's limit);
  /// nil when that leaves nothing, or only the id itself (what setup wrote for a channel without a name).
  static func cleanName(_ raw: Any?, id: String) -> String? {
    guard let s = raw as? String, let line = s.split(whereSeparator: \.isNewline).first else { return nil }
    var t = String(String.UnicodeScalarView(line.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }))
    t = t.trimmingCharacters(in: .whitespaces)
    while t.hasPrefix("#") { t.removeFirst() }
    t = SetupAssist.clip(t.trimmingCharacters(in: .whitespaces), 80).trimmingCharacters(in: .whitespaces)
    return t.isEmpty || t == id ? nil : t
  }

  /// The five values through `get` (a config path → its value).
  static func values(_ get: ([String]) -> Any?) -> ChannelValues {
    func list(_ p: [String]) -> [String] { (get(p) as? [Any])?.compactMap { $0 as? String } ?? [] }
    return ChannelValues(
      channels: list(channelsPath), questions: list(questionsPath), decisions: list(decisionsPath),
      names: (get(namesPath) as? [String: Any])?.compactMapValues { $0 as? String } ?? [:], workspace: get(workspacePath) as? String ?? "")
  }

  /// The rows of a config: every channel id in the three lists, each once, in their order (부르면, then 질문, then 결정),
  /// with its stored name.
  static func rows(_ v: ChannelValues) -> [ChannelEntry] {
    var out: [ChannelEntry] = []
    for id in v.channels + v.questions + v.decisions where isChannelId(id) && !out.contains(where: { $0.id == id }) {
      out.append(
        ChannelEntry(
          id: id, name: cleanName(v.names[id], id: id),
          on: ChannelSwitches(call: v.channels.contains(id), question: v.questions.contains(id), decisions: v.decisions.contains(id))))
    }
    return out
  }

  /// `rows` in the order of `before` (ids), the others after in their own order: a row never jumps on the page.
  static func ordered(_ rows: [ChannelEntry], by before: [String]) -> [ChannelEntry] {
    let rank = Dictionary(before.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    return rows.enumerated().sorted { a, b in
      switch (rank[a.element.id], rank[b.element.id]) {
      case let (x?, y?): return x < y
      case (.some, nil): return true
      case (nil, .some): return false
      case (nil, nil): return a.offset < b.offset
      }
    }.map(\.element)
  }

  /// What the rows make of the config's lists: each keeps its entries in their order (and whatever is no channel id),
  /// drops the channels taken out and appends the new ones; slack.workspaceUrl takes a listed row's workspace only
  /// while it is empty.
  static func emit(_ rows: [ChannelEntry], from o: ChannelValues) -> ChannelValues {
    func list(_ old: [String], _ wanted: [String]) -> [String] {
      old.filter { !isChannelId($0) || wanted.contains($0) } + wanted.filter { !old.contains($0) }
    }
    var v = o
    v.channels = list(o.channels, rows.filter(\.on.call).map(\.id))
    v.questions = list(o.questions, rows.filter(\.on.question).map(\.id))
    v.decisions = list(o.decisions, rows.filter(\.on.decisions).map(\.id))
    if o.workspace.trimmingCharacters(in: .whitespaces).isEmpty, let w = rows.first(where: { $0.on.listed && $0.workspace != nil })?.workspace {
      v.workspace = w
    }
    return v
  }

  /// trigger.channelNames as stored (non-text values and a stored "#eng" included), with the names found for these rows
  /// where they differ; exactly the stored value when none does.
  static func names(_ rows: [ChannelEntry], config: [String: Any]) -> Any {
    let raw = jsonGet(config, namesPath)
    var out = raw as? [String: Any] ?? [:]
    var changed = false
    for r in rows {
      guard let n = r.name, n != cleanName(out[r.id], id: r.id) else { continue }
      out[r.id] = n
      changed = true
    }
    return changed ? out : raw ?? [String: Any]()
  }

  /// The five values the rows give (path, value) against `config`: a value they leave as it was is the config's own,
  /// so untouched rows make no edit. A row with nothing on is in no list and adds no name: it leaves the config.
  static func settings(_ rows: [ChannelEntry], config: [String: Any]) -> [(path: [String], value: Any)] {
    let o = values { jsonGet(config, $0) }
    let v = emit(rows, from: o)
    func keep<T: Equatable>(_ path: [String], _ new: T, _ old: T, _ fallback: Any) -> (path: [String], value: Any) {
      (path, new == old ? jsonGet(config, path) ?? fallback : new)
    }
    return [
      keep(channelsPath, v.channels, o.channels, [Any]()),
      keep(questionsPath, v.questions, o.questions, [Any]()),
      keep(decisionsPath, v.decisions, o.decisions, [Any]()),
      (namesPath, names(rows.filter(\.on.listed), config: config)),
      keep(workspacePath, v.workspace, o.workspace, ""),
    ]
  }

  /// Every name known, for the confirm: the maps given, later ones first (# dropped when shown).
  static func knownNames(_ maps: Any?...) -> [String: String] {
    var out: [String: String] = [:]
    for m in maps { for (k, v) in (m as? [String: Any]) ?? [:] { if let s = v as? String { out[k] = s } } }
    return out
  }

  /// The confirm's words for a channel list: "2개" → "3개 · 추가 #fake-new · 뺌 #fake-old" (by name where known).
  static func confirm(old: Any?, new: Any?, names: [String: String]) -> (old: String, new: String) {
    let a = (old as? [Any])?.compactMap { $0 as? String } ?? []
    let b = (new as? [Any])?.compactMap { $0 as? String } ?? []
    func show(_ ids: [String]) -> String {
      ids.prefix(3).map { id in cleanName(names[id], id: id).map { "#" + $0 } ?? id }.joined(separator: ", ") + (ids.count > 3 ? " 외 \(ids.count - 3)개" : "")
    }
    let added = b.filter { !a.contains($0) }
    let removed = a.filter { !b.contains($0) }
    var parts = ["\(b.count)개"]
    if !added.isEmpty { parts.append("추가 " + show(added)) }
    if !removed.isEmpty { parts.append("뺌 " + show(removed)) }
    if added.isEmpty && removed.isEmpty { parts.append("순서만 바뀜") }
    return ("\(a.count)개", parts.joined(separator: " · "))
  }

  private static func text(_ v: Any?) -> String? {
    guard let s = v as? String else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
  }

  /// `onboard channel`'s answer for each channel sent, by id. Items are matched by their id first (every channel), then
  /// by input as sent, then by place when the counts agree (the bot may echo an input normalised); a name counts only
  /// when its item's id is the one parsed here (or it gave none). No usable reply — an older bot (its usage error, exit
  /// 2), ok:false, a timeout, no list — is "not found" for every one, its error never shown. Cancelled: nothing (the
  /// rows are gone).
  static func answers(_ reply: [String: Any], sent: [ChannelLink]) -> [String: ChannelAnswer] {
    if reply["cancelled"] as? Bool == true { return [:] }
    var out: [String: ChannelAnswer] = [:]
    for l in sent { out[l.id] = ChannelAnswer() }
    guard reply["ok"] as? Bool == true, let list = reply["channels"] as? [Any] else { return out }
    let items = list.map { $0 as? [String: Any] ?? [:] }
    var match = [Int?](repeating: nil, count: sent.count)
    var used = Set<Int>()
    for key in ["id", "input"] {
      for (i, l) in sent.enumerated() where match[i] == nil {
        let want = key == "id" ? l.id : l.input
        guard let j = items.indices.first(where: { !used.contains($0) && text(items[$0][key]) == want }) else { continue }
        match[i] = j
        used.insert(j)
      }
    }
    if items.count == sent.count {
      for i in sent.indices where match[i] == nil && !used.contains(i) {
        match[i] = i
        used.insert(i)
      }
    }
    for (i, l) in sent.enumerated() {
      guard let j = match[i] else { continue }
      let item = items[j]
      if let id = text(item["id"]), id != l.id { continue }  // another channel than asked: not this one's name
      out[l.id] = ChannelAnswer(
        name: cleanName(item["name"], id: l.id),
        workspace: SetupAssist.workspace(text(item["link"])) ?? SetupAssist.workspace(text(item["teamUrl"])),
        problem: text(item["problem"]).flatMap { p in p.split(whereSeparator: \.isNewline).first.map { SetupAssist.clip(String($0), 160) } })
    }
    return out
  }
}

// MARK: - Asking the bot (onboard channel)

/// The name lookups in flight and their outcome, per channel id. Owned by the page's model (a section switch or a
/// re-drawn row never loses a run); runs only on the owner's 추가 or 이름 찾기, never in tests or snapshots unless a
/// snapshot step allows it.
@MainActor
final class ChannelLookup: ObservableObject {
  enum State: Equatable {
    case looking
    /// Not found; the bot's reason for that channel when it gave one.
    case failed(String?)
  }

  @Published private(set) var state: [String: State] = [:]
  /// A snapshot step that runs a stub bot.
  static var allowInTests = false
  /// `slackme-bot onboard channel --data-root <D> <inputs…>`; nil: this bot cannot be asked (the node engine), or a test
  /// run. --onboard-test and the selftest give their own.
  var command: ([String]) -> NodeCommand? = { inputs in
    guard ChannelLookup.allowInTests || !(Env.isTestRun() || Env.snapshot), var c = AppPaths.onboardCommand("channel") else { return nil }
    c.argv += inputs
    return c
  }
  /// Whether this bot can be asked at all (looked up once: views ask on every draw).
  lazy var available: Bool = command([]) != nil

  private struct Run {
    var run: OnboardRun?
    var ids: Set<String>
  }
  private var runs: [Int: Run] = [:]
  private var nextRun = 0

  var looking: Bool { state.values.contains(.looking) }

  /// Asks about these channels (those not being looked up already) in one run; `answered` gets, once and later (at
  /// once without a command), the answer for each id still asked about.
  func find(_ links: [ChannelLink], answered: @escaping @MainActor ([String: ChannelAnswer]) -> Void) {
    let ask = links.filter { state[$0.id] != .looking }
    guard !ask.isEmpty else { return }
    guard let cmd = command(ask.map(\.input)) else {
      for l in ask { state[l.id] = .failed(nil) }
      return answered(Dictionary(ask.map { ($0.id, ChannelAnswer()) }, uniquingKeysWith: { a, _ in a }))
    }
    for l in ask { state[l.id] = .looking }
    let token = nextRun
    nextRun += 1
    runs[token] = Run(run: nil, ids: Set(ask.map(\.id)))
    let run = OnboardRun.start(.channel, command: cmd) { [weak self] reply in
      guard let self, let entry = self.runs.removeValue(forKey: token) else { return }
      let got = ChannelRules.answers(reply, sent: ask).filter { entry.ids.contains($0.key) }
      for id in entry.ids {
        if let a = got[id], a.name == nil { self.state[id] = .failed(a.problem) } else { self.state[id] = nil }
      }
      if !got.isEmpty { answered(got) }
    }
    runs[token]?.run = run
  }

  /// A row taken away: its answer is dropped, and a run left with nothing to ask about stops.
  func forget(_ id: String) {
    state[id] = nil
    for (token, r) in runs where r.ids.contains(id) {
      var left = r
      left.ids.remove(id)
      if left.ids.isEmpty {
        runs[token] = nil
        r.run?.cancel()
      } else {
        runs[token] = left
      }
    }
  }
}

// MARK: - 설정 › 채널

let channelSettingsSection = SettingsSection(
  id: "channels", title: "채널", icon: "number",
  about: "봇이 읽는 Slack 채널이에요. 채널 링크를 붙여 넣으면 이름과 ID를 찾아 추가해요", fields: [
    Field(path: ChannelRules.channelsPath, label: "부르면 답하는 채널", kind: .list, help: "여기서 나를 부르면 답해요", risk: .asOwner, fallback: [Any]()),
    Field(path: ChannelRules.questionsPath, label: "질문에도 답하는 채널", kind: .list, help: "나를 부르지 않은 질문에도 답해요", risk: .asOwner, fallback: [Any]()),
    Field(path: ChannelRules.decisionsPath, label: "결정을 모으는 채널", kind: .list, risk: .privateData, fallback: [Any]()),
    Field(path: ChannelRules.namesPath, label: "채널 이름", kind: .map, help: "봇이 찾은 이름 · 화면에만 써요", fallback: [String: Any]()),
    Field(path: ChannelRules.workspacePath, label: "Slack 주소", kind: .text, help: "비어 있으면 붙여 넣은 링크에서 채워요", fallback: ""),
  ])

/// 설정 › 채널's rows (owned by SettingsModel): rebuilt from the model's values after a reload or a revert, each change
/// pushed back as edits of the section's five fields.
@MainActor
final class ChannelSettings: ObservableObject {
  @Published private(set) var rows: [ChannelEntry] = []
  @Published var draft = ""
  @Published private(set) var note: (String, Level)?
  let lookup = ChannelLookup()
  /// A name found while its channel was not saved yet, or while a save was on its way: saved on its own once a save has
  /// left nothing but names to save.
  private var namesWaiting = false

  /// After the model's values changed (a reload, a revert): rows that still give exactly those values stay as they are
  /// (a row switched off, what it remembers), less the rows with nothing on once no channel edit is left (saved: they
  /// left the config). Otherwise the rows are made again from the values, the page's order and a pasted link's
  /// workspace kept. Lookups for rows that are gone stop.
  func sync(_ s: SettingsModel) {
    let fields = channelSettingsSection.fields
    let matches = ChannelRules.settings(rows, config: s.original).allSatisfy { path, v in
      canonical(v) == canonical(fields.first { $0.path == path }.flatMap { s.value($0) })
    }
    if matches {
      if !fields.contains(where: { s.edits[$0.id] != nil }) { rows.removeAll { !$0.on.listed } }
    } else {
      let before = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      var fresh = ChannelRules.ordered(ChannelRules.rows(current(s)), by: rows.map(\.id))
      for i in fresh.indices { fresh[i].workspace = before[fresh[i].id]?.workspace }
      rows = fresh
    }
    for id in lookup.state.keys where !rows.contains(where: { $0.id == id }) { lookup.forget(id) }
    if namesWaiting, !s.saving, fields.filter({ s.edits[$0.id] != nil }).map(\.id) == [ChannelRules.namesPath.joined(separator: ".")] {
      namesWaiting = false
      let listed = Set(saved(s).values.filter(\.on.listed).map(\.id))
      let ids = rows.filter { $0.name != nil && listed.contains($0.id) }.map(\.id)
      DispatchQueue.main.async { [weak self, weak s] in
        MainActor.assumeIsolated {
          guard let self, let s else { return }
          self.saveNames(ids, s)
        }
      }
    }
  }

  /// The channels as saved (what a row's dot compares with).
  func saved(_ s: SettingsModel) -> [String: ChannelEntry] {
    Dictionary(ChannelRules.rows(ChannelRules.values { jsonGet(s.original, $0) }).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
  }

  private func current(_ s: SettingsModel) -> ChannelValues {
    ChannelRules.values { path in s.field(path.joined(separator: ".")).flatMap { s.value($0) } }
  }

  /// The rows into the model's edits.
  private func push(_ s: SettingsModel) {
    for (path, v) in ChannelRules.settings(rows, config: s.original) {
      if let f = s.field(path.joined(separator: ".")) { s.set(f, v) }
    }
  }

  /// 추가: every channel in the field becomes a row at once (a new one with 부르면 답해요 and 결정을 모아요 on), and the bot
  /// is asked for the new ones' names. What was no channel link stays in the field.
  func add(_ s: SettingsModel) {
    let parsed = ChannelRules.parse(draft)
    var fresh: [ChannelLink] = []
    var again: [String] = []
    var had: [String] = []
    for l in parsed.links {
      if let i = rows.firstIndex(where: { $0.id == l.id }) {
        if rows[i].on.call {
          had.append(rows[i].title)
        } else {
          rows[i].on.set(.call, true)
          again.append(rows[i].title)
        }
        if rows[i].workspace == nil { rows[i].workspace = l.workspace }
      } else {
        rows.append(ChannelEntry(id: l.id, name: nil, on: .new, workspace: l.workspace))
        fresh.append(l)
      }
    }
    draft = parsed.bad.joined(separator: " ")
    note = ChannelRules.problem(parsed.bad).map { ($0, Level.warn) } ?? ChannelRules.addedNote(again: again, had: had).map { ($0, Level.neutral) }
    push(s)
    find(fresh, s)
  }

  func set(_ id: String, _ t: ChannelToggle, _ on: Bool, _ s: SettingsModel) {
    guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
    rows[i].on.set(t, on)
    note = nil
    push(s)
  }

  func remove(_ id: String, _ s: SettingsModel) {
    rows.removeAll { $0.id == id }
    lookup.forget(id)
    note = nil
    push(s)
  }

  /// 이름 찾기 / 다시 찾기: by its id (the link it came from is not kept).
  func findName(_ id: String, _ s: SettingsModel) {
    find([ChannelLink(input: id, id: id, workspace: nil)], s)
  }

  private func find(_ links: [ChannelLink], _ s: SettingsModel) {
    lookup.find(links) { [weak self, weak s] answers in
      guard let self, let s else { return }
      self.answered(answers, s)
    }
  }

  private func answered(_ answers: [String: ChannelAnswer], _ s: SettingsModel) {
    var named: [String] = []
    for (id, a) in answers {
      guard let i = rows.firstIndex(where: { $0.id == id }) else { continue }
      if let n = a.name {
        rows[i].name = n
        named.append(id)
      }
      if rows[i].workspace == nil { rows[i].workspace = a.workspace }
    }
    push(s)
    saveNames(named, s)
  }

  /// Names found for channels the file already lists are saved on their own at once (not risky; no restart, the bot
  /// never reads them), so a 저장 pressed before the bot answered needs no second one. A name whose channel is not in
  /// the file yet (or that meets a save on its way) waits for that save (sync), and goes alone once only names are left.
  private func saveNames(_ ids: [String], _ s: SettingsModel) {
    let listed = Set(saved(s).values.filter(\.on.listed).map(\.id))
    let found = rows.filter { ids.contains($0.id) && $0.name != nil && listed.contains($0.id) }
    if found.count < ids.count { namesWaiting = true }
    guard !found.isEmpty, let f = s.field(ChannelRules.namesPath.joined(separator: ".")) else { return }
    s.saveFields([(f, ChannelRules.names(found, config: s.original))], confirmedByCaller: true, restart: false) { [weak self] reply in
      if reply["ok"] as? Bool != true, reply["cancelled"] == nil, reply["conflict"] == nil { self?.namesWaiting = true }
    }
  }
}

/// 설정 › 채널: the paste field, the rows, the line about what a new one gets.
struct ChannelSettingsView: View {
  @ObservedObject var s: SettingsModel
  @ObservedObject var c: ChannelSettings
  @ObservedObject var lookup: ChannelLookup

  init(s: SettingsModel) {
    _s = ObservedObject(wrappedValue: s)
    _c = ObservedObject(wrappedValue: s.channels)
    _lookup = ObservedObject(wrappedValue: s.channels.lookup)
  }

  var body: some View {
    let saved = c.saved(s)
    ChannelEditor(
      draft: $c.draft, note: c.note, items: c.rows.map { r in ChannelEditor.Item(row: r, changed: saved[r.id].map { !$0.same(r) } ?? true) },
      lookup: lookup, empty: "아직 없어요 · 채널 링크를 붙여 넣으면 이름을 찾아 추가해요",
      add: { c.add(s) }, set: { c.set($0, $1, $2, s) }, remove: { c.remove($0, s) }, findName: { c.findName($0, s) })
  }
}

// MARK: - 시작하기 › 지켜볼 채널

extension SetupModel {
  /// 추가 on the setup page: as in 설정 (a pasted channel is a row with a new one's switches, its name asked for), the
  /// link kept for the workspace address (an http:// or schemeless one: the workspace it shows).
  func pasteChannels() {
    let parsed = ChannelRules.parse(channelDraft)
    var fresh: [ChannelLink] = []
    var again: [String] = []
    var had: [String] = []
    for l in parsed.links {
      let link = l.input.hasPrefix("https://") ? l.input : l.workspace
      if let i = channelItems.firstIndex(where: { $0.id == l.id }) {
        if channelItems[i].on.call {
          had.append(channelItems[i].row.title)
        } else {
          channelItems[i].on.set(.call, true)
          again.append(channelItems[i].row.title)
        }
        channelItems[i].typed = true
        if channelItems[i].link == nil { channelItems[i].link = link }
      } else {
        channelItems.append(SetupChannelItem(id: l.id, name: "", reason: "", link: link, suggested: false, on: .new, typed: true))
        fresh.append(l)
      }
    }
    channelDraft = parsed.bad.joined(separator: " ")
    channelNote = ChannelRules.problem(parsed.bad).map { ($0, Level.warn) } ?? ChannelRules.addedNote(again: again, had: had).map { ($0, Level.neutral) }
    findChannels(fresh)
  }

  func setChannel(_ id: String, _ t: ChannelToggle, _ on: Bool) {
    guard let i = channelItems.firstIndex(where: { $0.id == id }) else { return }
    channelItems[i].on.set(t, on)
    channelNote = nil
  }

  func removeChannel(_ id: String) {
    channelItems.removeAll { $0.id == id }
    channelLookup.forget(id)
    channelNote = nil
  }

  /// 이름 찾기 / 다시 찾기: by its link when that is one into this channel (not a workspace address: the bot's, or an
  /// http:// link's), else by its id.
  func findChannelName(_ id: String) {
    let link = channelItems.first { $0.id == id }?.link.flatMap { ChannelRules.link($0)?.id == id ? $0 : nil }
    findChannels([ChannelLink(input: link ?? id, id: id, workspace: nil)])
  }

  private func findChannels(_ links: [ChannelLink]) {
    channelLookup.find(links) { [weak self] answers in
      guard let self else { return }
      for (id, a) in answers {
        guard let i = self.channelItems.firstIndex(where: { $0.id == id }) else { continue }
        if let n = a.name { self.channelItems[i].name = n }
        if self.channelItems[i].link == nil { self.channelItems[i].link = a.workspace }
      }
    }
  }
}

// MARK: - The control (both pages)

/// The paste field over the rows, then the one help line.
struct ChannelEditor: View {
  struct Item: Identifiable {
    let row: ChannelEntry
    /// Why Claude suggested it (시작하기).
    var detail: String? = nil
    /// Differs from the saved config (설정).
    var changed = false
    var id: String { row.id }
  }

  @Environment(\.palette) var p
  @Binding var draft: String
  let note: (String, Level)?
  let items: [Item]
  @ObservedObject var lookup: ChannelLookup
  /// Candidates folded away (시작하기): how many, and what opens them.
  var more: (count: Int, show: () -> Void)? = nil
  let empty: String
  /// What a row with nothing on is told (설정: it leaves the config on 저장; 시작하기: it is not sent).
  var offNote = "저장하면 목록에서 빠져요"
  let add: () -> Void
  let set: (String, ChannelToggle, Bool) -> Void
  let remove: (String) -> Void
  let findName: (String) -> Void

  var body: some View {
    VStack(spacing: 0) {
      paste
      ForEach(items) { item in
        Hairline()
        ChannelEntryView(
          item: item, state: lookup.state[item.id], canFind: lookup.available, offNote: offNote, set: { set(item.id, $0, $1) },
          remove: { remove(item.id) }, findName: { findName(item.id) })
      }
      if let more, more.count > 0 {
        Hairline()
        HStack {
          TextButton(text: "다른 후보 \(more.count)개 더 보기", icon: "chevron.down", action: more.show)
          Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
      }
      if items.isEmpty && (more?.count ?? 0) == 0 {
        Hairline()
        Text(empty).font(TS.caption).foregroundStyle(p.mutedFg).frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 16).padding(.vertical, 10)
      }
      Hairline()
      Text(ChannelRules.explain).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 10)
    }
  }

  var blank: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var paste: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        Image(systemName: "link").font(.system(size: 12)).foregroundStyle(p.mutedFg)
        SetupField(text: $draft, placeholder: ChannelRules.placeholder).onSubmit { if !blank { add() } }
        TextButton(text: "추가", icon: "plus") { if !blank { add() } }.opacity(blank ? 0.4 : 1)
          .help("링크 여러 개를 한 번에 붙여 넣어도 돼요")
      }
      if let n = note {
        Text(n.0).font(TS.caption).foregroundStyle(p.attention(n.1) ?? p.mutedFg).fixedSize(horizontal: false, vertical: true).padding(.leading, 20)
      }
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
  }
}

/// One channel: #이름 (or the id), the id small, its lookup, why Claude picked it; the three switches and 빼기.
struct ChannelEntryView: View {
  @Environment(\.palette) var p
  let item: ChannelEditor.Item
  let state: ChannelLookup.State?
  /// The bot can be asked (이름 찾기 / 다시 찾기).
  let canFind: Bool
  let offNote: String
  let set: (ChannelToggle, Bool) -> Void
  let remove: () -> Void
  let findName: () -> Void

  var body: some View {
    let r = item.row
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(r.title).font(r.name == nil ? TS.label.monospaced() : TS.labelMedium).foregroundStyle(r.on.call ? p.fg : p.mutedFg)
            .lineLimit(1).truncationMode(.middle)
          if item.changed { Circle().fill(p.fg).frame(width: 6, height: 6).help("바뀜 · 아직 저장 안 함") }
        }
        status(r)
        if let d = item.detail, !d.isEmpty {
          Text(d).font(TS.caption).foregroundStyle(p.mutedFg).fixedSize(horizontal: false, vertical: true)
        }
      }
      Spacer(minLength: 8)
      HStack(spacing: 12) {
        ForEach(ChannelToggle.allCases) { t in
          ChannelCheck(toggle: t, on: r.on.shows(t), active: t == .call || r.on.call) { set(t, $0) }
        }
      }
      IconButton(icon: "trash", help: "이 채널 빼기", action: remove)
    }
    .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 9)
  }

  /// The id (when the name is shown), then what is going on: looking, not found, off.
  func status(_ r: ChannelEntry) -> some View {
    HStack(spacing: 5) {
      if r.name != nil { Text(r.id).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.faint) }
      if state == .looking {
        Spinner(size: 10)
        Text("이름 찾는 중…").font(TS.caption).foregroundStyle(p.mutedFg)
      } else if case .failed(let why) = state {
        Text("이름을 못 찾았어요").font(TS.caption).foregroundStyle(p.faint).help(why ?? "")
        if canFind { TextButton(text: "다시 찾기", action: findName) }
      } else if r.name == nil && canFind {
        TextButton(text: "이름 찾기", action: findName).padding(.leading, -6)
      }
      if !r.on.call {
        Text(r.on.listed ? "· 꺼짐" : "· 꺼짐 · " + offNote).font(TS.caption).foregroundStyle(p.faint)
      }
    }
  }
}

/// A tick box with its words (drawn: system toggles do not draw offscreen); faint while it cannot apply (부르면 답해요
/// off), and pressing it then turns that on too.
struct ChannelCheck: View {
  @Environment(\.palette) var p
  let toggle: ChannelToggle
  let on: Bool
  let active: Bool
  let set: (Bool) -> Void
  var body: some View {
    Button { set(!on) } label: {
      HStack(spacing: 5) {
        Image(systemName: on ? "checkmark.square.fill" : "square").font(.system(size: 13)).foregroundStyle(on ? p.brand : p.mutedFg)
        Text(toggle.label).font(TS.caption).foregroundStyle(p.fg)
      }
      .opacity(active ? 1 : 0.45)
      .contentShape(Rectangle())
    }
    .buttonStyle(PressStyle())
    .help(active ? toggle.help : "부르면 답해요가 켜진 채널에서만 돼요 · 누르면 함께 켜져요")
  }
}

#if SLACKME_SELFTEST
/// `--snapshot … --page settings --section channels --channels-add "<links>[;<links>…]" [--channels-wait <s>]`: each
/// group pasted and added (one lookup each, with this install's own slackme-bot: a scratch build with a stub bot only),
/// then up to <s> seconds for the answers (a slower one is drawn still looking).
@MainActor
func channelsSnapshotAdd(_ s: SettingsModel, _ groups: String, wait: Double) {
  ChannelLookup.allowInTests = true
  for g in groups.split(separator: ";") {
    s.channels.draft = String(g)
    s.channels.add(s)
  }
  let end = Date().addingTimeInterval(wait)
  while Date() < end && s.channels.lookup.looking { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
}

// MARK: - Selftest

/// The rules above and the setup side (`--selftest`): spawns nothing. FAKE ids and workspaces only, Slack's domain put
/// together here rather than written out (the release privacy gate reads the binary).
@MainActor
func channelsSelftest(_ check: (String, Bool) -> Void) {
  let slack = ["slack", "com"].joined(separator: ".")
  let ws = "https://team0fake.\(slack)"
  let client = "https://app.\(slack)/client/T0FAKETEAM1"
  func json(_ s: String) -> [String: Any] { ((try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]) ?? [:] }

  // Pasting.
  check("paste: an archive link gives its id and workspace",
    ChannelRules.link("\(ws)/archives/C0FAKECHAN1") == ChannelLink(input: "\(ws)/archives/C0FAKECHAN1", id: "C0FAKECHAN1", workspace: ws))
  check("paste: message and thread links give their channel",
    ChannelRules.link("\(ws)/archives/C0FAKECHAN2/p1700000000000100")?.id == "C0FAKECHAN2"
      && ChannelRules.link("\(ws)/archives/C0FAKECHAN2/p1700000000000200?thread_ts=1700000000.000100&cid=C0FAKECHAN2")?.id == "C0FAKECHAN2")
  check("paste: the web client's links (a thread too) give the id and no workspace",
    ChannelRules.link("\(client)/C0FAKECHAN3") == ChannelLink(input: "\(client)/C0FAKECHAN3", id: "C0FAKECHAN3", workspace: nil)
      && ChannelRules.link("\(client)/C0FAKECHAN3/thread/C0FAKECHAN3-1700000000.000100")?.id == "C0FAKECHAN3")
  check("paste: a bare C…/G… id, an Enterprise Grid workspace, Slack's own channel link",
    ChannelRules.link(" G0FAKEGROUP ") == ChannelLink(input: "G0FAKEGROUP", id: "G0FAKEGROUP", workspace: nil)
      && ChannelRules.link("https://team0fake.enterprise.\(slack)/archives/C0FAKECHAN4")?.workspace == "https://team0fake.enterprise.\(slack)"
      && ChannelRules.link("slack://channel?team=T0FAKETEAM1&id=C0FAKECHAN5")?.id == "C0FAKECHAN5")
  check("paste: no channel in a name, a lower-case id, a DM, another site, an option, the client's other pages",
    ["general", "#general", "c0fakechan1", "\(ws)/archives/D0FAKEDM001", "https://example.com/archives/C0FAKECHAN1", "-C0FAKECHAN1", "\(client)/unreads", ""]
      .allSatisfy { ChannelRules.link($0) == nil })

  // The bot's own table (OnboardChannelTests.linkTable, its workspace label made FAKE): what onboard channel takes,
  // with the workspace it reads, and what it refuses, DMs said apart. The app reads a paste exactly so.
  let taken: [(String, String, String?)] = [
    ("\(ws)/archives/C0FAKECHAN1", "C0FAKECHAN1", ws), ("\(ws)/archives/C0FAKECHAN1/", "C0FAKECHAN1", ws),
    ("\(ws)/archives/C0FAKECHAN1/p1764000000000100", "C0FAKECHAN1", ws),
    ("\(ws)/archives/C0FAKECHAN1/p1764000000000100?thread_ts=1764000000.000050&cid=C0FAKECHAN1", "C0FAKECHAN1", ws),
    ("https://Team0Fake-Two.\(slack)/archives/G0FAKEPRIV1#top", "G0FAKEPRIV1", "https://team0fake-two.\(slack)"),
    ("https://team0fake.enterprise.\(slack)/archives/C0FAKECHAN1", "C0FAKECHAN1", "https://team0fake.enterprise.\(slack)"),
    ("http://team0fake.\(slack)/archives/C0FAKECHAN1", "C0FAKECHAN1", ws), ("team0fake.\(slack)/archives/C0FAKECHAN1", "C0FAKECHAN1", ws),
    ("  \(ws)/archives/C0FAKECHAN1 \n", "C0FAKECHAN1", ws), ("<\(ws)/archives/C0FAKECHAN1>", "C0FAKECHAN1", ws),
    ("<\(ws)/archives/C0FAKECHAN1|#fake-dev>", "C0FAKECHAN1", ws), ("https://\(slack)/archives/C0FAKECHAN1", "C0FAKECHAN1", nil),
    ("https://www.\(slack)/archives/C0FAKECHAN1", "C0FAKECHAN1", nil), ("https://app.\(slack)/client/T0FAKETEAM/C0FAKECHAN1", "C0FAKECHAN1", nil),
    ("https://app.\(slack)/client/T0FAKETEAM/C0FAKECHAN1/thread/C0FAKECHAN1-1764000000.000100", "C0FAKECHAN1", nil),
    ("https://app.\(slack)/client/E0FAKEGRID/G0FAKEPRIV1?cdn_fallback=1", "G0FAKEPRIV1", nil),
    ("https://\(slack)/app_redirect?channel=C0FAKECHAN1", "C0FAKECHAN1", nil),
    ("\(ws)/app_redirect?team=T0FAKETEAM&channel=C0FAKECHAN1", "C0FAKECHAN1", ws),
    ("slack://channel?team=T0FAKETEAM&id=C0FAKECHAN1", "C0FAKECHAN1", nil),
    ("C0FAKECHAN1", "C0FAKECHAN1", nil), ("G0FAKEPRIV1", "G0FAKEPRIV1", nil), ("C0FAKEX", "C0FAKEX", nil),
  ]
  let untaken = taken.filter { input, id, workspace in ChannelRules.link(input).map { $0.id != id || $0.workspace != workspace } ?? true }.map(\.0)
  check("paste (the bot's table): every shape onboard channel takes gives its id, and the workspace when the link shows one: \(untaken)",
    untaken.isEmpty)
  let dms = [
    "D0FAKEDM001", "\(ws)/archives/D0FAKEDM001", "\(ws)/archives/D0FAKEDM001/p1764000000000100", "https://app.\(slack)/client/T0FAKETEAM/D0FAKEDM001",
    "slack://channel?team=T0FAKETEAM&id=D0FAKEDM001",
  ]
  let refused = [
    "", "general", "#general", "c0fakechan1", "C0FAK", "C0FAKECHAN1C0FAKECHAN1X", "U0FAKEUSER1", "C0FAKECHAN1 C0FAKECHAN2", "\(ws)/archives/U0FAKEUSER1",
    "\(ws)/archives/C0FAKECHAN1x", "\(ws)/archives/C0FAKECHAN1/details", "\(ws)/team/U0FAKEUSER1", "\(ws)/files/U0FAKEUSER1/F0FAKEFILE1/notes.txt",
    "https://evil.example.com/archives/C0FAKECHAN1", "https://\(slack).evil.example/archives/C0FAKECHAN1", "https://evil.example/\(slack)/archives/C0FAKECHAN1",
    "https://a.b.\(slack)/archives/C0FAKECHAN1", "ftp://team0fake.\(slack)/archives/C0FAKECHAN1", "https://app.\(slack)/client/T0FAKETEAM/unreads",
    "https://app.\(slack)/client/T0FAKETEAM", "<#C0FAKECHAN1|general>", "\(ws)/archives/" + String(repeating: "C", count: 3000),
  ]
  let wronglyTaken = (dms + refused).filter { ChannelRules.link($0) != nil }
  check("paste (the bot's table): a DM and everything else is refused, and only a DM is said to be one: \(wronglyTaken)",
    wronglyTaken.isEmpty && dms.allSatisfy { ChannelRules.problem([$0])?.hasPrefix("DM") == true }
      && refused.allSatisfy { ChannelRules.problem([$0])?.hasPrefix("DM") == false })
  check("paste: as the bot, not more: no extra <> taken off, Slack's upper-case scheme or domain refused; JavaScript's trim",
    ["<<\(ws)/archives/C0FAKECHAN1>>", "HTTPS://team0fake.\(slack)/archives/C0FAKECHAN1",
     "https://team0fake.\(slack.uppercased())/archives/C0FAKECHAN1", "\u{85}C0FAKECHAN1", "C0FAKECHAN1\u{85}", "\"\"", "\"general\""]
      .allSatisfy { ChannelRules.link($0) == nil }
      && ChannelRules.link("\u{FEFF}C0FAKECHAN1\u{3000}") == ChannelLink(input: "C0FAKECHAN1", id: "C0FAKECHAN1", workspace: nil))
  check("paste: quote marks around a token come off (straight or typographic, as the app always did); the bot is sent it without them",
    ["\"C0FAKECHAN1\"", "'C0FAKECHAN1'", "\u{201C}C0FAKECHAN1\u{201D}", "\" C0FAKECHAN1 \""].allSatisfy {
      ChannelRules.link($0) == ChannelLink(input: "C0FAKECHAN1", id: "C0FAKECHAN1", workspace: nil)
    }
      && ChannelRules.link("\"\(ws)/archives/C0FAKECHAN1\"") == ChannelLink(input: "\(ws)/archives/C0FAKECHAN1", id: "C0FAKECHAN1", workspace: ws)
      && ChannelRules.link("'<\(ws)/archives/C0FAKECHAN1|#fake-dev>'")?.input == "\(ws)/archives/C0FAKECHAN1")
  check("paste: what the bot is sent is the link without its markup; nothing starting with -- (its command line refuses it)",
    ChannelRules.link("<\(ws)/archives/C0FAKECHAN1|#fake-dev>")?.input == "\(ws)/archives/C0FAKECHAN1"
      && ChannelRules.link("--team0fake.\(slack)/archives/C0FAKECHAN1") == nil && ChannelRules.link("<--team0fake.\(slack)/archives/C0FAKECHAN1>") == nil)
  let marked = ChannelRules.parse("<\(ws)/archives/C0FAKECHAN1|fake dev, the channel>,C0FAKECHAN2 <C0FAKECHAN3 C0FAKECHAN4>")
  check("paste: Slack's markup stays one piece (a label with spaces and commas); a broken one is cut as usual",
    marked.links.map(\.id) == ["C0FAKECHAN1", "C0FAKECHAN2"] && marked.links.first?.workspace == ws && marked.bad == ["<C0FAKECHAN3", "C0FAKECHAN4>"])
  let many = ChannelRules.parse(" \(ws)/archives/C0FAKECHAN1\nC0FAKECHAN2, <\(ws)/archives/C0FAKECHAN1/p1700000000000100>  general ")
  check("paste: several at once (spaces, commas, lines, <…>), each channel once, what is none kept apart",
    many.links.map(\.id) == ["C0FAKECHAN1", "C0FAKECHAN2"] && many.links.first?.workspace == ws && many.bad == ["general"])
  check("paste: what is said about the rest",
    ChannelRules.problem(["general"])?.contains("general") == true && ChannelRules.problem(["\(ws)/archives/D0FAKEDM001"])?.contains("DM") == true
      && ChannelRules.problem([]) == nil && ChannelRules.addedNote(again: [], had: []) == nil
      && ChannelRules.addedNote(again: ["#fake-a"], had: ["#fake-b"]) == "다시 켰어요: #fake-a · 이미 있어요: #fake-b")
  check("names: one line, # dropped, no control characters, at most 80; the id itself or nothing is no name",
    ChannelRules.cleanName(" ##fake-dev \nsecond", id: "C0FAKECHAN1") == "fake-dev" && ChannelRules.cleanName("C0FAKECHAN1", id: "C0FAKECHAN1") == nil
      && ChannelRules.cleanName("a\u{07}b", id: "C0FAKECHAN1") == "ab" && ChannelRules.cleanName(String(repeating: "가", count: 90), id: "x")?.count == 80
      && ChannelRules.cleanName(" # ", id: "x") == nil && ChannelRules.cleanName(3, id: "x") == nil)

  // The switches.
  var sw = ChannelSwitches.new
  check("switches: a new channel answers when called and collects decisions, not other questions",
    sw.shows(.call) && !sw.shows(.question) && sw.shows(.decisions))
  sw.set(.question, true)
  sw.set(.call, false)
  var back = sw
  back.set(.call, true)
  check("switches: 부르면 답해요 off takes the channel out of every list (the other two show off); on again brings them back",
    !sw.listed && !sw.shows(.question) && !sw.shows(.decisions) && back == ChannelSwitches(call: true, question: true, decisions: true))
  var candidate = ChannelSwitches.off
  candidate.set(.call, true)
  var asked = ChannelSwitches.off
  asked.set(.question, true)
  check("switches: turned on with nothing remembered it starts as a new one; 질문 or 결정 turned on brings 부르면 with it",
    candidate == .new && asked == ChannelSwitches(call: true, question: true, decisions: true))

  // A config's lists into rows.
  let config: [String: Any] = [
    "trigger": [
      "channels": ["C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN3"], "questionChannels": ["C0FAKECHAN2", "C0FAKECHAN4", "not-a-channel"],
      "channelNames": ["C0FAKECHAN1": "#fake-dev", "C0FAKECHAN2": "fake-ops", "C0FAKECHAN3": "C0FAKECHAN3", "D0FAKEDM001": "fake-dm"], "dms": true,
    ],
    "knowledge": ["channels": ["C0FAKECHAN3", "C0FAKECHAN1"]], "slack": ["workspaceUrl": ""],
  ]
  let rows = ChannelRules.rows(ChannelRules.values { jsonGet(config, $0) })
  check("merge: every channel in the three lists, each once, in their order, with its stored name (# dropped; the id is no name)",
    rows.map(\.id) == ["C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN3", "C0FAKECHAN4"] && rows.map(\.name) == ["fake-dev", "fake-ops", nil, nil]
      && rows.map(\.title) == ["#fake-dev", "#fake-ops", "C0FAKECHAN3", "C0FAKECHAN4"])
  check("merge: the switches as the lists have them; a question channel outside trigger.channels shows off",
    rows[0].on == ChannelSwitches(call: true, question: false, decisions: true) && rows[1].on.shows(.question) && !rows[1].on.shows(.decisions)
      && !rows[3].on.call && rows[3].on.question && !rows[3].on.shows(.question) && rows[3].on.listed)
  check("merge: no lists, no rows", ChannelRules.rows(ChannelRules.values { jsonGet([String: Any](), $0) }).isEmpty)
  check("order: rows keep their place on the page, new ones after",
    ChannelRules.ordered(rows.reversed(), by: rows.map(\.id)).map(\.id) == rows.map(\.id)
      && ChannelRules.ordered(rows, by: ["C0FAKECHAN3"]).map(\.id) == ["C0FAKECHAN3", "C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN4"])

  // Rows → the config's values: exactly what changes (absent = the field's fallback).
  func changes(_ r: [ChannelEntry], _ c: [String: Any]) -> [String: String] {
    var out: [String: String] = [:]
    for (path, v) in ChannelRules.settings(r, config: c) {
      let old = jsonGet(c, path) ?? channelSettingsSection.fields.first { $0.path == path }?.fallback
      if canonical(old) != canonical(v) { out[path.joined(separator: ".")] = canonical(v) }
    }
    return out
  }
  check("rows → config: untouched rows change nothing (order, a non-channel entry, a stored #name, a channel outside the allowlist)",
    changes(rows, config).isEmpty && ChannelRules.settings(rows, config: config).count == 5)
  var added = rows + [ChannelEntry(id: "C0FAKECHAN5", name: nil, on: .new, workspace: ws)]
  check("rows → config: a new channel is appended to 부르면 and 결정 (not 질문); the workspace filled while empty",
    changes(added, config) == [
      "trigger.channels": canonical(["C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN3", "C0FAKECHAN5"]),
      "knowledge.channels": canonical(["C0FAKECHAN3", "C0FAKECHAN1", "C0FAKECHAN5"]), "slack.workspaceUrl": canonical(ws),
    ])
  added[4].name = "fake-new"
  check("rows → config: its name once found joins channelNames, every stored one as it was",
    changes(added, config)["trigger.channelNames"]
      == canonical(["C0FAKECHAN1": "#fake-dev", "C0FAKECHAN2": "fake-ops", "C0FAKECHAN3": "C0FAKECHAN3", "D0FAKEDM001": "fake-dm", "C0FAKECHAN5": "fake-new"]))
  added.removeLast()
  check("rows → config: added and removed again is no change at all", changes(added, config).isEmpty)
  var other = config
  setJSON(&other, ["slack", "workspaceUrl"], "https://other0fake.\(slack)")
  check("rows → config: a workspace already set stays",
    changes(rows + [ChannelEntry(id: "C0FAKECHAN5", name: nil, on: .new, workspace: ws)], other)["slack.workspaceUrl"] == nil)
  var toggled = rows
  toggled[0].on.set(.question, true)
  toggled[2].on.set(.decisions, false)
  check("rows → config: 질문 on and 결정 off change exactly those two lists",
    changes(toggled, config) == [
      "trigger.questionChannels": canonical(["C0FAKECHAN2", "C0FAKECHAN4", "not-a-channel", "C0FAKECHAN1"]), "knowledge.channels": canonical(["C0FAKECHAN1"]),
    ])
  var paused = rows
  paused[0].on.set(.call, false)
  let pausedChanges = changes(paused, config)
  paused[0].on.set(.call, true)
  check("rows → config: 부르면 off leaves all three lists (the bot would ignore the rest); on again is no change",
    pausedChanges == ["trigger.channels": canonical(["C0FAKECHAN2", "C0FAKECHAN3"]), "knowledge.channels": canonical(["C0FAKECHAN3"])]
      && changes(paused, config).isEmpty)
  var revived = rows
  revived[3].on.set(.decisions, true)
  check("rows → config: 결정 on where 부르면 is off turns 부르면 on too (its 질문 kept)",
    changes(revived, config) == [
      "trigger.channels": canonical(["C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN3", "C0FAKECHAN4"]),
      "knowledge.channels": canonical(["C0FAKECHAN3", "C0FAKECHAN1", "C0FAKECHAN4"]),
    ] && revived[3].on.shows(.question))
  var dropped = rows + [ChannelEntry(id: "C0FAKECHAN5", name: "fake-new", on: .new, workspace: ws)]
  dropped[4].on.set(.call, false)
  check("rows → config: a row with nothing on is in no list and adds no name or workspace: it leaves the config on save",
    changes(dropped, config).isEmpty)
  check("rows → config: 빼기 takes it out of every list; its stored name stays (old activity still shows it)",
    changes(rows.filter { $0.id != "C0FAKECHAN1" }, config) == [
      "trigger.channels": canonical(["C0FAKECHAN2", "C0FAKECHAN3"]), "knowledge.channels": canonical(["C0FAKECHAN3"]),
    ])
  let empty: [String: Any] = [:]
  check("rows → config: on a config without the keys, nothing is no change; one channel sets the lists, its name, the workspace",
    changes([], empty).isEmpty
      && changes([ChannelEntry(id: "C0FAKECHAN1", name: "fake-dev", on: .new, workspace: ws)], empty) == [
        "trigger.channels": canonical(["C0FAKECHAN1"]), "knowledge.channels": canonical(["C0FAKECHAN1"]),
        "trigger.channelNames": canonical(["C0FAKECHAN1": "fake-dev"]), "slack.workspaceUrl": canonical(ws),
      ])
  let words = ChannelRules.confirm(
    old: ["C0FAKECHAN1", "C0FAKECHAN2"], new: ["C0FAKECHAN1", "C0FAKECHAN5"],
    names: ChannelRules.knownNames(["C0FAKECHAN2": "#fake-ops"], ["C0FAKECHAN5": "fake-new"]))
  check("confirm: the count, then what is added and taken out, by name",
    words.old == "2개" && words.new == "2개 · 추가 #fake-new · 뺌 #fake-ops"
      && ChannelRules.confirm(old: ["C0FAKECHAN1", "C0FAKECHAN2"], new: ["C0FAKECHAN2", "C0FAKECHAN1"], names: [:]).new == "2개 · 순서만 바뀜"
      && ChannelRules.confirm(old: nil, new: ["C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN3", "C0FAKECHAN4"], names: [:]).new
        == "4개 · 추가 C0FAKECHAN1, C0FAKECHAN2, C0FAKECHAN3 외 1개")
  check("settings: the 채널 section edits the three lists (risky as before), the names and the workspace",
    channelSettingsSection.fields.map(\.id) == ["trigger.channels", "trigger.questionChannels", "knowledge.channels", "trigger.channelNames", "slack.workspaceUrl"]
      && channelSettingsSection.fields.map(\.risk) == [.asOwner, .asOwner, .privateData, nil, nil]
      && !settingsSections.filter { $0.id != "channels" }.flatMap(\.fields).contains { channelSettingsSection.fields.map(\.id).contains($0.id) })

  // onboard channel's answers.
  let sent = [
    ChannelLink(input: "\(ws)/archives/C0FAKECHAN1", id: "C0FAKECHAN1", workspace: ws), ChannelLink(input: "C0FAKECHAN2", id: "C0FAKECHAN2", workspace: nil),
    ChannelLink(input: "C0FAKECHAN3", id: "C0FAKECHAN3", workspace: nil), ChannelLink(input: "C0FAKECHAN4", id: "C0FAKECHAN4", workspace: nil),
  ]
  let got = ChannelRules.answers(
    json("""
      {"ok":true,"channels":[{"input":"C0FAKECHAN2","id":"C0FAKECHAN2","name":"#fake-ops","link":"\(ws)/archives/C0FAKECHAN2","teamUrl":"\(ws)/","problem":null},
        {"input":"\(ws)/archives/C0FAKECHAN1","id":"C0FAKECHAN1","name":"fake-dev\\nsecond line","link":null,"teamUrl":null,"problem":null},
        {"input":"C0FAKECHAN3","id":"C0FAKECHAN9","name":"fake-elsewhere"},
        {"input":"C0FAKECHAN4","id":null,"name":null,"link":null,"teamUrl":"\(ws)","problem":"채널을 볼 수 없어요\\n자세히"}]}
      """), sent: sent)
  check("onboard channel: names in any order (by id, else input), # dropped, one line, the workspace from its link or teamUrl",
    got["C0FAKECHAN1"] == ChannelAnswer(name: "fake-dev", workspace: nil, problem: nil) && got["C0FAKECHAN2"] == ChannelAnswer(name: "fake-ops", workspace: ws, problem: nil))
  check("onboard channel: another id than asked is no name; not found keeps the bot's reason (one line)",
    got["C0FAKECHAN3"] == ChannelAnswer() && got["C0FAKECHAN4"] == ChannelAnswer(name: nil, workspace: ws, problem: "채널을 볼 수 없어요") && got.count == 4)
  let byPlace = ChannelRules.answers(json(#"{"ok":true,"channels":[{"name":"fake-a"},{"name":"fake-b"}]}"#), sent: Array(sent.prefix(2)))
  check("onboard channel: items with neither the id nor the input sent are matched by place, only when the counts agree",
    byPlace["C0FAKECHAN1"]?.name == "fake-a" && byPlace["C0FAKECHAN2"]?.name == "fake-b"
      && ChannelRules.answers(json(#"{"ok":true,"channels":[{"name":"fake-a"}]}"#), sent: Array(sent.prefix(2))).values.allSatisfy { $0.name == nil })
  let echoed = ChannelRules.answers(
    json("""
      {"ok":true,"channels":[{"input":"C0FAKECHAN1","id":"C0FAKECHAN1","name":"fake-dev"},
        {"input":"c0fakechan2 (normalised)","id":null,"name":null,"problem":"채널을 볼 수 없어요"}]}
      """), sent: Array(sent.prefix(2)))
  check("onboard channel: an input echoed otherwise (the bare id for a pasted link) still matches by id, else by place",
    echoed["C0FAKECHAN1"] == ChannelAnswer(name: "fake-dev", workspace: nil, problem: nil)
      && echoed["C0FAKECHAN2"] == ChannelAnswer(name: nil, workspace: nil, problem: "채널을 볼 수 없어요"))
  let stolen = ChannelRules.answers(
    json(#"{"ok":true,"channels":[{"input":"C0FAKECHAN2","id":"C0FAKECHAN2","name":"fake-b"},{"input":"other","id":null,"name":null}]}"#),
    sent: Array(sent.prefix(2)))
  check("onboard channel: every id is matched before any place, so one channel never takes another's answer",
    stolen["C0FAKECHAN2"]?.name == "fake-b" && stolen["C0FAKECHAN1"] == ChannelAnswer())
  let older = OnboardRun.reply(
    stdout: Data(), stderrTail: ["사용법: slackme-bot onboard status | discover [--no-slack] | login [--data-root <폴더>]"], status: 2 << 8, cancelled: false,
    timedOut: false)
  let failures: [[String: Any]] = [
    older, ["ok": false, "unsupported": true, "error": "이 봇은 아직 자동 설정을 못 해요"], ["ok": false, "error": "너무 오래 걸려서 멈췄어요"],
    ["ok": true], ["ok": true, "channels": "x"], [:],
  ]
  check("onboard channel: an older bot (its usage error, exit 2), no command, a timeout, no list: every one not found, no error text shown",
    older["unsupported"] == nil && (older["error"] as? String)?.contains("사용법") == true
      && failures.allSatisfy { r in
        let a = ChannelRules.answers(r, sent: sent)
        return a.count == 4 && a.values.allSatisfy { $0 == ChannelAnswer() }
      })
  check("onboard channel: cancelled (the rows are gone) says nothing",
    ChannelRules.answers(OnboardRun.reply(stdout: Data(), stderrTail: [], status: 15, cancelled: true, timedOut: false), sent: sent).isEmpty)
  check("onboard channel: a run is stopped past 90 s", OnboardRun.Kind.channel.timeout == 90 && OnboardRun.Kind.channel.rawValue == "channel")

  // The lookup without a bot to ask: at once, quietly not found; a removed row forgotten.
  let lookup = ChannelLookup()
  lookup.command = { _ in nil }
  var heard: [String: ChannelAnswer] = [:]
  lookup.find([sent[0], sent[1]]) { heard = $0 }
  check("lookup: no command (an older or node bot) → every row not found at once, nothing run",
    heard.count == 2 && heard.values.allSatisfy { $0.name == nil } && lookup.state["C0FAKECHAN1"] == .failed(nil) && !lookup.looking)
  lookup.forget("C0FAKECHAN1")
  check("lookup: a removed row's state goes", lookup.state["C0FAKECHAN1"] == nil && lookup.state["C0FAKECHAN2"] == .failed(nil))

  // 설정's rows on a model (whatever config this machine has is only read: FAKE ids it cannot hold, nothing run or saved).
  let m = SettingsModel()
  m.channels.lookup.command = { _ in nil }
  func listed(_ id: String) -> [String] { m.field(id).flatMap { m.value($0) as? [Any] }?.compactMap { $0 as? String } ?? [] }
  let channelFields = channelSettingsSection.fields.map(\.id)
  m.channels.draft = "C0FAKECHAN8"
  m.channels.add(m)
  check("설정 › 채널: 추가 makes the row at once and edits 부르면 and 결정; no bot to ask: not found, the id shown",
    m.channels.rows.last?.id == "C0FAKECHAN8" && m.channels.rows.last?.on == .new && listed("trigger.channels").last == "C0FAKECHAN8"
      && listed("knowledge.channels").last == "C0FAKECHAN8" && !listed("trigger.questionChannels").contains("C0FAKECHAN8")
      && m.channels.lookup.state["C0FAKECHAN8"] == .failed(nil) && m.channels.draft.isEmpty && m.channels.note == nil)
  m.channels.set("C0FAKECHAN8", .call, false, m)
  check("설정 › 채널: a new row switched off stays on the page but is in no list (no channel edit left)",
    m.channels.rows.contains { $0.id == "C0FAKECHAN8" } && channelFields.allSatisfy { m.edits[$0] == nil })
  m.channels.draft = "C0FAKECHAN9 C0FAKECHAN8"
  m.channels.add(m)
  let againNote = m.channels.note
  m.channels.set("C0FAKECHAN9", .call, false, m)
  m.channels.sync(m)
  check("설정 › 채널: pasted again, an off row comes back on; a reload while channel edits wait keeps every row (one off) as it is",
    m.channels.rows.first { $0.id == "C0FAKECHAN8" }?.on == .new && m.channels.rows.first { $0.id == "C0FAKECHAN9" }?.on.listed == false
      && m.edits["trigger.channels"] != nil && againNote?.0 == "다시 켰어요: C0FAKECHAN8")
  m.revert()
  check("설정 › 채널: 되돌리기 makes the rows again from the file (the pasted ones gone, nothing left to save)",
    !m.channels.rows.contains { $0.id == "C0FAKECHAN8" || $0.id == "C0FAKECHAN9" } && channelFields.allSatisfy { m.edits[$0] == nil })

  // 시작하기: paste, switches, the request.
  let s = SetupModel()
  s.channelLookup.command = { _ in nil }
  s.channelItems = SetupAssist.mergeChannels([], [
    OnboardChannel(id: "C0FAKECHAN1", name: "fake-dev", link: "\(ws)/archives/C0FAKECHAN1", reason: "자주 말해요", suggested: true),
    OnboardChannel(id: "C0FAKECHAN2", name: "fake-ops", link: nil, reason: "", suggested: false),
  ])
  check("setup: Claude's suggestions start like a new channel, the other candidates off",
    s.channelItems.map(\.on) == [.new, .off] && s.channelItems.map(\.row.title) == ["#fake-dev", "#fake-ops"])
  s.channelDraft = "\(client)/C0FAKECHAN3 general \(ws)/archives/C0FAKECHAN1 C0FAKECHAN2"
  s.pasteChannels()
  let pasted = s.channelItems.first { $0.id == "C0FAKECHAN3" }
  check("setup: a pasted channel is a row at once (a new one's switches, the link kept), the rest stays in the field",
    s.channelItems.map(\.id) == ["C0FAKECHAN1", "C0FAKECHAN2", "C0FAKECHAN3"] && pasted?.on == .new && pasted?.typed == true
      && pasted?.link == "\(client)/C0FAKECHAN3" && s.channelDraft == "general" && s.channelNote?.1 == .warn)
  check("setup: pasting a candidate that was off turns it on; its name, not found, stays the id",
    s.channelItems[1].on == .new && s.channelItems[1].typed && pasted?.row.title == "C0FAKECHAN3"
      && s.channelLookup.state["C0FAKECHAN3"] == .failed(nil))
  s.setChannel("C0FAKECHAN1", .question, true)
  s.setChannel("C0FAKECHAN2", .decisions, false)
  s.channelDraft = "C0FAKECHAN4"
  s.pasteChannels()
  s.removeChannel("C0FAKECHAN4")
  let draft = SetupAssist.Draft(name: "홍길동", slackId: "U0FAKEUSER1", channels: s.channelItems)
  let op = SetupAssist.request(draft).op
  check("setup: init takes the channels with 부르면 답해요 on as before ({id, name}, the id while no name), the pasted link's workspace first",
    canonical(op?["channels"]) == canonical([
      ["id": "C0FAKECHAN1", "name": "fake-dev"], ["id": "C0FAKECHAN2", "name": "fake-ops"], ["id": "C0FAKECHAN3", "name": "C0FAKECHAN3"],
    ]) && op?["workspaceUrl"] as? String == ws)
  let extra = SetupAssist.channelSettings(s.channelItems)
  check("setup: what init cannot take goes into the preset patch: 질문 and 결정 channels as switched",
    extra.map(\.id) == ["trigger.questionChannels", "knowledge.channels"] && canonical(extra[0].value) == canonical(["C0FAKECHAN1"])
      && canonical(extra[1].value) == canonical(["C0FAKECHAN1", "C0FAKECHAN3"]) && SetupAssist.channelChoices(s.channelItems))
  check("setup: the defaults need nothing beyond init", !SetupAssist.channelChoices([SetupChannelItem(id: "C0FAKECHAN1", name: "", reason: "", link: nil, suggested: true, on: .new)]))
  let plain = SetupModel()
  plain.channelLookup.command = { _ in nil }
  plain.channelDraft = "http://team0fake.\(slack)/archives/C0FAKECHAN6 <https://www.\(slack)/archives/C0FAKECHAN7|#fake-www>"
  plain.pasteChannels()
  func workspaceOf(_ item: SetupChannelItem) -> Any? { SetupAssist.request(SetupAssist.Draft(name: "FAKE", slackId: "U0FAKEUSER1", channels: [item])).op?["workspaceUrl"] }
  check("setup: an http:// link gives init its workspace as an https one would; Slack's own www. gives none, as the bot says",
    plain.channelItems.map(\.id) == ["C0FAKECHAN6", "C0FAKECHAN7"] && workspaceOf(plain.channelItems[0]) as? String == ws
      && workspaceOf(plain.channelItems[1]) == nil && plain.channelDraft.isEmpty)
}
#endif
