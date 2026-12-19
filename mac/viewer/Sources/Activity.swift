// Activity model: reads state/activity.jsonl (written by src/activity.ts) and turns events into rows.

import AppKit
import SwiftUI

// MARK: - Files

/// The bot's state folder in the data root (Paths.swift); SLACKME_TEST_STATE_DIR points at a fixture.
let stateDir = Env.test("STATE_DIR").map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: AppPaths.dataRoot).appendingPathComponent("state")
let activityURL = stateDir.appendingPathComponent("activity.jsonl")
let pidURL = stateDir.appendingPathComponent("poll.pid")
/// The bot's config; SLACKME_TEST_CONFIG points at another (fixture channel names for snapshots).
let configURL = Env.test("CONFIG").map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: AppPaths.configFile(AppPaths.dataRoot))
/// "<config slack.workspaceUrl>/archives". Without one there are no Slack links (no workspace address is built in).
var slackBase: String? {
  guard let u = AppConfig.string(["slack", "workspaceUrl"]).flatMap(URL.init(string:)), u.scheme == "https", let host = u.host, !host.isEmpty
  else { return nil }
  return "https://\(host)/archives"
}

// MARK: - Model

func nonEmpty(_ v: Any?) -> String? {
  guard let s = v as? String, !s.isEmpty else { return nil }
  return s
}

struct Event: Identifiable {
  let id: Int
  let date: Date
  let kind: String  // post | answer | review | action
  let channel: String?
  let threadTs: String?
  let ts: String?
  let status: String?
  let reason: String?
  let route: String?
  let model: String?
  let requester: String?
  let user: String?
  let text: String?
  let note: String?
  let repo: String?
  let number: Int?
  let url: String?
  let shadow: Bool
  /// Rebuilt from the bot's text log when the activity log started: metadata only, no texts.
  let backfill: Bool

  var isNoise: Bool { kind == "answer" && (status == "skipped" || status == "duplicate") }

  init?(id: Int, json: [String: Any]) {
    guard let t = json["t"] as? String, let d = Event.parseDate(t), let kind = json["kind"] as? String else { return nil }
    self.id = id
    date = d
    self.kind = kind
    channel = nonEmpty(json["channel"])
    threadTs = nonEmpty(json["threadTs"])
    ts = nonEmpty(json["ts"])
    user = nonEmpty(json["user"])
    status = json["status"] as? String
    reason = json["reason"] as? String
    route = json["route"] as? String
    model = json["model"] as? String
    requester = json["requester"] as? String
    text = json["text"] as? String
    note = json["note"] as? String
    repo = json["repo"] as? String
    number = json["number"] as? Int
    url = json["url"] as? String
    shadow = json["shadow"] as? Bool ?? false
    backfill = json["backfill"] as? Bool ?? false
  }

  static let isoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  static let iso = ISO8601DateFormatter()
  static func parseDate(_ s: String) -> Date? { isoFrac.date(from: s) ?? iso.date(from: s) }

  /// Slack permalink of the message this event is about (or the link a review or an action records).
  var link: URL? {
    if let u = url, u.hasPrefix("http") { return URL(string: u) }
    guard let base = slackBase, let ch = channel, let mts = ts ?? threadTs else { return nil }
    var s = "\(base)/\(ch)/p\(mts.replacingOccurrences(of: ".", with: ""))"
    if let th = threadTs, th != mts { s += "?thread_ts=\(th)&cid=\(ch)" }
    return URL(string: s)
  }
}

// MARK: - Store

@MainActor
final class Store: ObservableObject {
  @Published var events: [Event] = []
  @Published var botRunning = false
  @Published var channelNames: [String: String] = [:]
  /// Slack user id → display name, and DM channel → the person on the other side (both learned from answer events).
  @Published var people: [String: String] = [:]
  @Published var dmNames: [String: String] = [:]
  private var lastStamp = ""
  /// The config file as channelNames was last read from it (설정 › 채널 saves names the bot found).
  private var namesStamp = ""
  private var timer: Timer?

  init(live: Bool = true) {
    reload()
    guard live else { return }
    timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.reload() }
    }
  }

  /// The bot's state, from the SAME source as the dashboard (Probe + health.json → statusBoard), so the popover and the
  /// dashboard can never disagree (they did: kill(pid, 0) alone vs the executable check + health; and in snapshots one was stubbed).
  @Published var botLevel: Level = .neutral
  @Published var botText = "확인 중"
  /// The data root has a config; until setup writes one, nothing runs and the popover points to the setup page.
  @Published var configured = true

  func reload() {
    configured = FileManager.default.fileExists(atPath: configURL.path)
    (botLevel, botText) = configured ? botOverall(Files.loadHealth(), Probe.read(scanWatcher: false), now: Env.now) : (.neutral, "설정 전")
    botRunning = botText != "꺼짐"
    let cfgAttrs = try? FileManager.default.attributesOfItem(atPath: configURL.path)
    let cfgStamp = "\((cfgAttrs?[.size] as? NSNumber)?.int64Value ?? -1)-\((cfgAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    if cfgStamp != namesStamp, let data = try? Data(contentsOf: configURL),
      let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let trig = cfg["trigger"] as? [String: Any], let names = trig["channelNames"] as? [String: String]
    {
      namesStamp = cfgStamp
      if names != channelNames { channelNames = names }
    }
    let attrs = try? FileManager.default.attributesOfItem(atPath: activityURL.path)
    let stamp = "\((attrs?[.size] as? NSNumber)?.int64Value ?? -1)-\((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    if stamp == lastStamp { return }
    lastStamp = stamp
    events = Store.readTail(maxBytes: 768 * 1024, maxEvents: 1500)
    var who: [String: String] = [:]
    var dmCounts: [String: [String: Int]] = [:]
    // newest first: the first name seen for an id is the current one. Boot events name the owner.
    for e in events where e.kind == "answer" || e.kind == "boot" {
      if let u = e.user, let r = e.requester, r != u, who[u] == nil { who[u] = r }
      if e.kind == "answer", let ch = e.channel, ch.hasPrefix("D"), let r = e.requester { dmCounts[ch, default: [:]][r, default: 0] += 1 }
    }
    people = who
    // In a 1:1 DM almost every handled message comes from the other person: the most frequent asker names it.
    dmNames = dmCounts.compactMapValues { $0.max(by: { $0.value < $1.value })?.key }
  }

  static func pollerAlive() -> Bool {
    guard let s = try? String(contentsOf: pidURL, encoding: .utf8), let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else {
      return false
    }
    return kill(pid, 0) == 0
  }

  static func readTail(maxBytes: Int, maxEvents: Int) -> [Event] {
    guard let fh = try? FileHandle(forReadingFrom: activityURL) else { return [] }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
    try? fh.seek(toOffset: start)
    guard let data = try? fh.readToEnd(), let text = String(data: data, encoding: .utf8) else { return [] }
    // Each event's id is its line's byte offset in the file: stable across reloads, so an expanded row stays put
    // when new lines arrive (an index into the visible window would shift once the window starts sliding).
    var out: [Event] = []
    var offset = Int(start)
    for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      defer { offset += line.utf8.count + 1 }
      if n == 0, start > 0 { continue }  // a partial first line
      if line.isEmpty { continue }
      if let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let e = Event(id: offset, json: obj) {
        out.append(e)
      }
    }
    return Array(out.suffix(maxEvents).reversed())  // newest first
  }

  func channelName(_ id: String?) -> String {
    guard let id else { return "" }
    if let n = channelNames[id] { return n }
    if id.hasPrefix("D") { return dmNames[id].map { "DM · \($0)" } ?? "DM" }
    return id
  }

  /// Slack mrkdwn → readable text: mentions, channel refs and links become names/labels, common emoji codes
  /// become emoji, *bold* markers go, and entities are decoded last (so an escaped &lt;…&gt; never turns into a link).
  func plain(_ raw: String) -> String {
    var s = raw
    s = replacing(s, "<@([UW][A-Z0-9]+)(?:\\|([^>]+))?>") { g in "@" + (g[2] ?? self.people[g[1] ?? ""] ?? "사용자") }
    s = replacing(s, "<#([CDG][A-Z0-9]+)(?:\\|([^>]*))?>") { g in
      if let n = g[2], !n.isEmpty { return "#" + n }
      let n = self.channelName(g[1])
      return n.hasPrefix("#") || n.hasPrefix("DM") ? n : "#" + n
    }
    s = replacing(s, "<!([a-z]+)(?:\\^[A-Z0-9]+)?(?:\\|([^>]+))?>") { g in g[2] ?? "@" + (g[1] ?? "") }
    s = replacing(s, "<((?:https?|mailto):[^|>]+)(?:\\|([^>]+))?>") { g in g[2] ?? g[1] ?? "" }
    s = replacing(s, "\\*([^*\\n]+)\\*") { g in g[1] ?? "" }
    s = replacing(s, ":([a-z0-9_+\\-]+):") { g in emoji[g[1] ?? ""] ?? (g[0] ?? "") }
    return s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
      .replacingOccurrences(of: "&amp;", with: "&")
  }

  /// The one line (or paragraph) a row shows.
  func summary(_ e: Event) -> String {
    switch e.kind {
    case "post": return plain(stripBotMarker(e.text ?? ""))
    case "answer":
      if let t = e.text, !t.isEmpty { return plain(t) }
      let why: [String: String] = ["mention": "멘션", "bot-mention": "멘션", "dm": "DM", "question": "채널 질문", "followup": "스레드 후속", "thread": "스레드"]
      let via = why[e.reason ?? ""] ?? (e.reason ?? "")
      switch e.status {
      case "skipped": return "답하지 않음 · \(via)\(e.note.map { " · \($0)" } ?? "")"
      case "posted": return "\(via) 요청에 답함\(e.backfill ? " · 복원 기록" : "")"
      case "refused": return "\(via) 요청을 거절함\(e.note.map { " · \($0)" } ?? "")"
      default: return e.note ?? via
      }
    case "review":
      let pr = "\(e.repo?.split(separator: "/").last.map(String.init) ?? "")#\(e.number ?? 0)"
      return [pr, e.text, e.note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    default: return [e.text, e.note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
  }

  /// Messages sent today: recorded posts, plus replies recovered from the old log (those have no post records).
  var sentToday: Int {
    let cal = Calendar.current
    return events.filter {
      cal.isDate($0.date, inSameDayAs: Env.now) && (($0.kind == "post" && $0.status == "sent") || ($0.backfill && $0.kind == "answer" && $0.status == "posted"))
    }.count
  }
  var lastActivity: Date? { events.first { $0.kind != "boot" }?.date }
}

// MARK: - Views

enum Filter: String, CaseIterable, Identifiable {
  case all = "전체"
  case sent = "보낸 메시지"
  case asked = "받은 요청"
  case reviews = "리뷰·실행"
  var id: String { rawValue }
  func keep(_ e: Event) -> Bool {
    if e.kind == "boot" { return false }  // metadata for the viewer (owner name), not something the bot did
    switch self {
    case .all: return true
    // Same rule as the header count: posts, plus replies recovered from the old log (they have no post records).
    case .sent: return e.kind == "post" || (e.backfill && e.kind == "answer" && e.status == "posted")
    case .asked: return e.kind == "answer"
    case .reviews: return e.kind == "review" || e.kind == "action"
    }
  }
}

/// How a row is marked: one outline glyph in muted ink (faint for noise). Colour, plus a word, only when something failed.
enum Tone { case muted, faint, bad }

struct Look {
  let icon: String
  let tone: Tone
  /// What the glyph means (row tooltip).
  let badge: String
  /// Failures also say it in the row: a red glyph alone is not enough.
  var word: String? { tone == .bad ? badge : nil }
}

func look(_ e: Event) -> Look {
  switch (e.kind, e.status ?? "") {
  case ("post", "sent"): return Look(icon: "paperplane", tone: .muted, badge: "보냄")
  case ("post", "shadow"): return Look(icon: "eye", tone: .faint, badge: "기록만")
  case ("post", _): return Look(icon: "exclamationmark.triangle", tone: .bad, badge: "전송 실패")
  case ("answer", "posted"): return Look(icon: "arrowshape.turn.up.left", tone: .muted, badge: "답함")
  case ("answer", "refused"): return Look(icon: "hand.raised", tone: .muted, badge: "거절")
  case ("answer", "skipped"): return Look(icon: "eye.slash", tone: .faint, badge: "건너뜀")
  case ("answer", "duplicate"): return Look(icon: "doc.on.doc", tone: .faint, badge: "중복")
  case ("answer", _): return Look(icon: "exclamationmark.triangle", tone: .bad, badge: "답변 오류")
  case ("review", "queued"): return Look(icon: "text.magnifyingglass", tone: .muted, badge: "리뷰 접수")
  case ("review", "reviewed"): return Look(icon: "checklist", tone: .muted, badge: "리뷰 완료")
  case ("review", "github"): return Look(icon: "checkmark.circle", tone: .muted, badge: "GitHub 게시")
  case ("review", "failed"): return Look(icon: "xmark.circle", tone: .bad, badge: "리뷰 실패")
  case ("review", "declined"): return Look(icon: "xmark.circle", tone: .muted, badge: "리뷰 거절")
  case ("review", _): return Look(icon: "minus.circle", tone: .faint, badge: e.status == "rejected" ? "올리지 않음 · 거절" : "올리지 않음")
  case ("action", "success"): return Look(icon: "bolt", tone: .muted, badge: "작업 실행")
  // The Swift bot under shadow: the decision on a request is recorded, the action is never run.
  case ("action", "shadow"): return Look(icon: "eye", tone: .faint, badge: "기록만")
  case ("action", _): return Look(icon: "bolt.slash", tone: .bad, badge: "실행 실패")
  default: return Look(icon: "circle", tone: .faint, badge: e.status ?? e.kind)
  }
}

/// One-line previews drop colour emoji (✅ from message text outshouted the muted line); the expanded text keeps them.
func previewText(_ s: String) -> String {
  var out = String.UnicodeScalarView()
  for u in s.unicodeScalars where !(u.properties.isEmojiPresentation || u.value == 0xFE0F || u.value == 0x200D) { out.append(u) }
  return String(out).replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
}

/// The bot's own Slack marker (":robot_face:", src/trigger.ts BOT_PREFIX) — shown nowhere in the viewer.
func stripBotMarker(_ s: String) -> String {
  let t = s.drop { $0 == " " || $0 == "\n" }
  for m in [":robot_face:", "🤖"] where t.hasPrefix(m) { return String(t.dropFirst(m.count)).trimmingCharacters(in: .whitespaces) }
  return s
}

let emoji: [String: String] = [
  "robot_face": "🤖", "white_check_mark": "✅", "heavy_check_mark": "✔️", "x": "❌", "hourglass": "⌛",
  "hourglass_flowing_sand": "⏳", "test_tube": "🧪", "eyes": "👀", "warning": "⚠️", "rotating_light": "🚨",
  "memo": "📝", "link": "🔗", "mag": "🔍", "bulb": "💡", "tada": "🎉", "+1": "👍", "thumbsup": "👍",
  "point_right": "👉", "red_circle": "🔴", "large_green_circle": "🟢", "large_yellow_circle": "🟡",
  "question": "❓", "exclamation": "❗", "pushpin": "📌", "gear": "⚙️", "rocket": "🚀", "fire": "🔥",
  "construction": "🚧", "lock": "🔒", "no_entry": "⛔", "zap": "⚡", "pray": "🙏", "thinking_face": "🤔",
  "slightly_smiling_face": "🙂", "smile": "😄", "sweat_smile": "😅", "chart_with_upwards_trend": "📈",
]

/// Regex replace with a closure over the match's groups (nil for a group that did not take part).
func replacing(_ s: String, _ pattern: String, _ f: ([String?]) -> String) -> String {
  guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
  let ns = s as NSString
  var out = ""
  var last = 0
  for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
    out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
    let groups: [String?] = (0..<m.numberOfRanges).map { i in
      let r = m.range(at: i)
      return r.location == NSNotFound ? nil : ns.substring(with: r)
    }
    out += f(groups)
    last = m.range.location + m.range.length
  }
  return out + ns.substring(from: last)
}

let timeFmt: DateFormatter = {
  let f = DateFormatter()
  f.dateFormat = "HH:mm"
  return f
}()
let dayFmt: DateFormatter = {
  let f = DateFormatter()
  f.locale = Locale(identifier: "ko_KR")
  f.dateFormat = "M월 d일 (E)"
  return f
}()
func dayLabel(_ d: Date) -> String {
  let cal = Calendar.current
  if cal.isDate(d, inSameDayAs: Env.now) { return "오늘" }
  if let y = cal.date(byAdding: .day, value: -1, to: Env.now), cal.isDate(d, inSameDayAs: y) { return "어제" }
  return dayFmt.string(from: d)
}
