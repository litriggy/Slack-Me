// The dashboard's numbers. Pure functions of (records, files, calendar, now), checked by `SlackMe --selftest`.
//
// Definitions:
//   오늘 / 7일 / 30일   calendar days in this Mac's time zone (KST), from the start of the first day up to now
//   받은 메시지          answer events except duplicates (what the bot looked at)
//   답한 요청            answers posted (빠르게 / 깊게 / 구분 없음 for records restored from the old log) — 거절 counted apart
//   보낸 메시지          post events sent, plus restored answers (the old log had no post records)
//   응답 시간            median of "done" = question's Slack ts → all posts sent; split 낮/밤 by the question's hour
//   작업                 requests that wait on the owner's ✅ (a pack's), counted by status; a pack's own numbers come
//                        display-ready in health.json packStatus

import Foundation

enum Range: String, CaseIterable, Identifiable {
  case today = "오늘"
  case week = "7일"
  case month = "30일"
  var id: String { rawValue }
  var days: Int { self == .today ? 1 : self == .week ? 7 : 30 }
}

struct Window {
  let start: Date
  let end: Date
  func contains(_ d: Date) -> Bool { d >= start && d <= end }
}

func window(_ r: Range, now: Date, cal: Calendar) -> Window {
  let first = cal.date(byAdding: .day, value: -(r.days - 1), to: cal.startOfDay(for: now))!
  return Window(start: first, end: now)
}

func median(_ xs: [Double]) -> Double? {
  guard !xs.isEmpty else { return nil }
  let s = xs.sorted()
  let m = s.count / 2
  return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2
}

// MARK: - Answers

struct AnswerCounts {
  var received = 0, answered = 0, quick = 0, deep = 0, unknown = 0, refused = 0, skipped = 0, errors = 0, sent = 0
  var costUsd = 0.0
  var restored = false  // the window includes records restored from the old text log
}

func answerCounts(_ recs: [Rec], _ w: Window) -> AnswerCounts {
  var c = AnswerCounts()
  for r in recs where w.contains(r.t) {
    if r.backfill { c.restored = true }
    if r.kind == "post", r.status == "sent" { c.sent += 1 }
    guard r.kind == "answer", r.status != "duplicate" else { continue }
    c.received += 1
    c.costUsd += r.costUsd ?? 0
    switch r.status {
    case "posted":
      c.answered += 1
      if r.backfill { c.sent += 1 }
      switch r.route {
      case "quick": c.quick += 1
      case "deep": c.deep += 1
      default: c.unknown += 1
      }
    case "refused": c.refused += 1
    case "skipped": c.skipped += 1
    default: c.errors += 1
    }
  }
  return c
}

// MARK: - Latency

struct Latency {
  var median: Double?  // seconds
  var day: Double?
  var night: Double?
  var first: Double?
  var n = 0
}

/// "done" seconds for one answer: the bot-measured value when there is one, else event time − question ts.
func doneSec(_ r: Rec) -> Double? {
  if let ms = r.doneMs { return ms / 1000 }
  guard let asked = slackDate(r.ts) else { return nil }
  let s = r.t.timeIntervalSince(asked)
  return s >= 0 ? s : nil
}

func isDayHour(_ d: Date, _ c: Cadence, _ cal: Calendar) -> Bool {
  let h = cal.component(.hour, from: d)
  return h >= c.dayStartHour && h < c.dayEndHour
}

func latency(_ recs: [Rec], _ w: Window, _ c: Cadence, _ cal: Calendar) -> Latency {
  var all: [Double] = [], day: [Double] = [], night: [Double] = [], first: [Double] = []
  for r in recs where r.kind == "answer" && w.contains(r.t) && (r.status == "posted" || r.status == "refused") {
    guard let s = doneSec(r) else { continue }
    all.append(s)
    if let asked = slackDate(r.ts) { isDayHour(asked, c, cal) ? day.append(s) : night.append(s) }
    if let f = r.firstMs { first.append(f / 1000) }
  }
  return Latency(median: median(all), day: median(day), night: median(night), first: median(first), n: all.count)
}

// MARK: - Per day (or per hour for 오늘)

struct Bucket: Identifiable {
  let id: Int
  let start: Date
  let label: String
  var quick = 0, deep = 0, unknown = 0, refused = 0, skipped = 0
  var latencies: [Double] = []
  var restored = false
  var answered: Int { quick + deep + unknown }
  var latencyMedian: Double? { median(latencies) }
}

func buckets(_ recs: [Rec], _ r: Range, now: Date, cal: Calendar) -> [Bucket] {
  let w = window(r, now: now, cal: cal)
  let hourly = r == .today
  let n = hourly ? 24 : r.days
  let step: Calendar.Component = hourly ? .hour : .day
  let fmt = DateFormatter()
  fmt.calendar = cal
  fmt.timeZone = cal.timeZone
  fmt.dateFormat = hourly ? "H시" : "M/d"
  var out: [Bucket] = (0..<n).map { i in
    let s = cal.date(byAdding: step, value: i, to: w.start)!
    return Bucket(id: i, start: s, label: fmt.string(from: s))
  }
  for rec in recs where rec.kind == "answer" && w.contains(rec.t) && rec.status != "duplicate" {
    let i = hourly
      ? cal.dateComponents([.hour], from: w.start, to: rec.t).hour ?? -1
      : cal.dateComponents([.day], from: w.start, to: cal.startOfDay(for: rec.t)).day ?? -1
    guard out.indices.contains(i) else { continue }
    if rec.backfill { out[i].restored = true }
    switch rec.status {
    case "posted":
      switch rec.route {
      case "quick": out[i].quick += 1
      case "deep": out[i].deep += 1
      default: out[i].unknown += 1
      }
      if let s = doneSec(rec) { out[i].latencies.append(s) }
    case "refused":
      out[i].refused += 1
      if let s = doneSec(rec) { out[i].latencies.append(s) }
    case "skipped": out[i].skipped += 1
    default: break
    }
  }
  return out
}

// MARK: - Per channel (DMs as one bucket: no people on the overview)

struct ChannelRow: Identifiable {
  let id: String  // channel id, or "DM"
  var received = 0, answered = 0, skipped = 0
  var latencies: [Double] = []
  var latencyMedian: Double? { median(latencies) }
}

func channelRows(_ recs: [Rec], _ w: Window) -> [ChannelRow] {
  var rows: [String: ChannelRow] = [:]
  for r in recs where r.kind == "answer" && w.contains(r.t) && r.status != "duplicate" {
    guard let ch = r.channel else { continue }
    let key = ch.hasPrefix("D") ? "DM" : ch
    var row = rows[key] ?? ChannelRow(id: key)
    row.received += 1
    if r.status == "posted" { row.answered += 1 }
    if r.status == "skipped" { row.skipped += 1 }
    if r.status == "posted" || r.status == "refused", let s = doneSec(r) { row.latencies.append(s) }
    rows[key] = row
  }
  return rows.values.sorted { $0.received != $1.received ? $0.received > $1.received : $0.id < $1.id }
}

// MARK: - Reviews and approved actions

struct ReviewCounts { var total = 0, github = 0, awaiting = 0, failed = 0, running = 0 }

func reviewCounts(_ jobs: [ReviewJob], _ w: Window) -> ReviewCounts {
  var c = ReviewCounts()
  for j in jobs {
    if j.status == "awaiting_approval" { c.awaiting += 1 }  // waiting now, whenever it started
    if j.status == "running" || j.status == "queued" { c.running += 1 }
    guard let d = msDate(j.createdAt), w.contains(d) else { continue }
    c.total += 1
    if j.status == "posted" { c.github += 1 }
    if j.status == "failed" || j.status == "expired" { c.failed += 1 }
  }
  return c
}

struct ActionCounts { var done = 0, failed = 0, pending = 0 }

func actionCounts(_ approvals: [Approval], _ w: Window) -> ActionCounts {
  var c = ActionCounts()
  for a in approvals {
    if a.status == "pending" { c.pending += 1 }  // waiting now, whenever it was asked
    guard let d = msDate(a.createdAt), w.contains(d) else { continue }
    if a.status == "done" { c.done += 1 }
    if a.status == "failed" { c.failed += 1 }
  }
  return c
}

// MARK: - 내 차례: what waits on the owner's ✅, soonest deadline first

struct TurnItem: Identifiable {
  let id: String
  let title: String
  let detail: String
  /// nil: the request gives no deadline (listed after those that do).
  let deadline: Date?
  let link: URL?
}

func myTurn(_ f: Files, _ c: Cadence) -> [TurnItem] {
  var out: [TurnItem] = []
  for j in f.reviews where j.status == "awaiting_approval" && j.approvalMsgTs != nil {
    let base = j.approvalAt ?? j.createdAt
    out.append(
      TurnItem(
        id: "r-\(j.id)", title: "PR 리뷰 코멘트 게시 승인", detail: "\(j.repo.split(separator: "/").last.map(String.init) ?? j.repo)#\(j.number)",
        deadline: Date(timeIntervalSince1970: (base + c.reviewApprovalTtlHours * 3_600_000) / 1000),
        link: slackLink(channel: j.channel, ts: j.approvalMsgTs, threadTs: j.threadTs)))
  }
  for a in f.approvals where a.status == "pending" && a.approvalMsgTs != nil {
    // The amount once: a summary often names it already.
    let amount = a.amountText.flatMap { a.label.contains($0) ? nil : $0 }
    out.append(
      TurnItem(
        id: "a-\(a.id)", title: "승인 요청", detail: [a.label, amount].compactMap { $0 }.joined(separator: " · "),
        deadline: msDate(a.expiresAt), link: slackLink(channel: a.channel, ts: a.approvalMsgTs, threadTs: a.threadTs)))
  }
  return out.sorted { ($0.deadline ?? .distantFuture) < ($1.deadline ?? .distantFuture) }
}

// MARK: - Status rows

enum Level: Int, Comparable {
  case neutral = 0, ok, warn, bad
  static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
}

struct StatusRow: Identifiable {
  let id: String
  let label: String
  let value: String
  let level: Level
  var detail: String = ""
}

func ago(_ d: Date?, now: Date) -> String {
  guard let d else { return "기록 없음" }
  let s = max(0, now.timeIntervalSince(d))
  if s < 60 { return "방금" }
  if s < 3600 { return "\(Int(s / 60))분 전" }
  if s < 86400 { return "\(Int(s / 3600))시간 전" }
  return "\(Int(s / 86400))일 전"
}

func until(_ d: Date, now: Date) -> String {
  let s = d.timeIntervalSince(now)
  if s <= 0 { return "지금" }
  if s < 60 { return "1분 안" }
  return "\(duration(s, rounding: .up)) 뒤"
}

enum Rounding { case down, up }

/// "45초", "2분 40초", "12분", "3시간 5분", "16시간" — never a "0분"/"0초" tail; minutes are dropped from 10 h on.
func duration(_ s: Double?, rounding: Rounding = .down) -> String {
  durationParts(s, rounding: rounding).map { "\($0.0)\($0.1)" }.joined(separator: " ").ifEmpty("—")
}

/// The same, as (number, unit) pairs for the KPI value (digits large, units small and muted).
func durationParts(_ s: Double?, rounding: Rounding = .down) -> [(String, String)] {
  guard let s, s.isFinite, s >= 0 else { return [] }
  let r = rounding == .up ? ceil(s / 60) * 60 : s
  if s < 60 { return [("\(Int(s.rounded()))", "초")] }
  if r < 600 {
    let m = Int(r / 60), sec = rounding == .up ? 0 : Int(r.truncatingRemainder(dividingBy: 60))
    return sec == 0 ? [("\(m)", "분")] : [("\(m)", "분"), ("\(sec)", "초")]
  }
  if r < 3600 { return [("\(Int(r / 60))", "분")] }
  let h = Int(r / 3600), m = Int(r.truncatingRemainder(dividingBy: 3600) / 60)
  return h >= 10 || m == 0 ? [("\(h)", "시간")] : [("\(h)", "시간"), ("\(m)", "분")]
}

extension String {
  func ifEmpty(_ s: String) -> String { isEmpty ? s : self }
}

private let phaseName = ["search": "Slack 검색", "answers": "답변 처리", "approvals": "승인 확인", "digest": "팀 결정 정리", "distill": "기억 갱신"]

/// Worst-case seconds for each step before it looks stuck (from the bot's own timeouts).
func phaseLimit(_ busy: Health.Busy, _ c: Cadence) -> Double {
  if busy.kind == "answer" { return c.answerTimeoutSec + 480 }
  switch busy.phase ?? "search" {
  case "search": return 180
  case "answers": return c.answerTimeoutSec + 480
  case "approvals": return 600
  case "digest": return 1200
  default: return 300
  }
}

struct StatusBoard {
  var rows: [StatusRow] = []
  var overall: Level = .neutral
  var overallText = "확인 중"
}

/// `practiceOK`: a shared build starts in 연습 모드 on purpose, so there it reads 정상; in the owner's checkout a bot left
/// in POST_MODE=shadow still warns, as it always has.
func statusBoard(_ f: Files, _ p: Probe, _ recs: [Rec], now: Date, cal: Calendar, practiceOK: Bool = AppPaths.mode == .bundled) -> StatusBoard {
  let c = f.health.map { Cadence($0.cfg) } ?? Cadence()
  var rows: [StatusRow] = []
  let h = f.health.flatMap { $0.pid == p.pollerPid ? $0 : nil }  // a stale file from an older process doesn't count

  // 봇
  let bot: StatusRow
  if !p.pollerAlive {
    let why = p.supervisor.flatMap { $0.level == .bad ? $0.value : nil } ?? "\(AppInfo.name)가 다시 시작하는 중"
    bot = StatusRow(id: "bot", label: "봇", value: "꺼짐", level: .bad, detail: why)
  } else if let h, h.mode == "shadow", practiceOK {
    // A shared install's 연습 모드 is not a fault: the dashboard's banner says it, the state stays 정상.
    bot = StatusRow(id: "bot", label: "봇", value: "실행 중 · 연습 모드", level: .ok, detail: "답을 쓰기만 하고 보내지 않음 · \(ago(msDate(h.startedAt), now: now)) 시작")
  } else if let h {
    let mode = h.mode == "shadow" ? " · 게시 안 함(shadow)" : ""
    bot = StatusRow(id: "bot", label: "봇", value: "실행 중\(mode)", level: h.mode == "shadow" ? .warn : .ok, detail: "\(ago(msDate(h.startedAt), now: now)) 시작")
  } else {
    bot = StatusRow(id: "bot", label: "봇", value: "실행 중 · 상태 파일 없음", level: .warn, detail: "다음 검색 후 표시")
  }
  rows.append(bot)

  // 게시 보류 (the Swift bot's post gate held a live post back; it counts toward the overall word, like shadow)
  if let h, let w = h.withheld {
    let since = w.since.map { " · \(ago(msDate($0), now: now))부터" } ?? ""
    rows.append(StatusRow(
      id: "withheld", label: "게시", value: "보류 중\(since)", level: .warn,
      detail: [w.reason, "보내려던 글은 state/shadow.log"].compactMap { $0 }.joined(separator: " · ")))
  }

  // 실행 관리 (the app runs the bot and the watcher; shown only when it has something to say)
  if let s = p.supervisor {
    rows.append(StatusRow(id: "supervisor", label: "실행 관리", value: s.value, level: s.level, detail: s.detail))
  }

  // 지금 하는 일
  if let h, let b = h.busy {
    let beat = now.timeIntervalSince(msDate(max(b.phaseAt ?? b.since, h.updatedAt))!)
    let limit = phaseLimit(b, c)
    let what = b.kind == "answer" ? "답변 만드는 중" : phaseName[b.phase ?? "search"] ?? "검색"
    let lvl: Level = beat <= limit ? .ok : beat <= 2 * limit ? .warn : .bad
    rows.append(StatusRow(id: "busy", label: "지금", value: lvl == .bad ? "\(what) · 멈춤 의심" : what, level: lvl, detail: "\(duration(now.timeIntervalSince(msDate(b.since)!))) 째"))
  } else if let h, let n = h.next {
    let at = msDate(n.at)!
    let late = now.timeIntervalSince(at) > 120
    rows.append(StatusRow(id: "busy", label: "다음 확인", value: late ? "늦어짐 · \(ago(at, now: now))" : until(at, now: now), level: late ? .warn : .ok, detail: "간격 \(duration(n.sec))"))
  }

  // Slack 읽기 (last successful search)
  if let h {
    let sec = h.next?.sec ?? c.daySec
    let okAt = msDate(h.tick.okAt)
    let age = okAt.map { now.timeIntervalSince($0) } ?? now.timeIntervalSince(msDate(h.startedAt)!)
    let streak = h.tick.streak
    var lvl: Level = .ok
    if streak >= 3 || age > 3 * sec + 300 { lvl = .bad } else if streak > 0 || age > sec + 300 { lvl = .warn }
    let value = okAt == nil ? (lvl == .ok ? "첫 검색 중" : "아직 성공 못 함") : ago(okAt, now: now)
    let fails = h.failures.filter { msDate($0).map { cal.isDate($0, inSameDayAs: now) } ?? false }.count
    rows.append(StatusRow(id: "slack", label: "Slack 읽기", value: streak > 0 ? "\(value) · \(streak)번 연속 실패" : value, level: lvl, detail: "오늘 검색 실패 \(fails)번"))
  } else if p.pollerAlive {
    rows.append(StatusRow(id: "slack", label: "Slack 읽기", value: "확인 중", level: .neutral))
  }

  // 알림 감시 (the watcher app; no notification for hours is normal)
  if !p.watcherEnabled {
    rows.append(StatusRow(id: "watcher", label: "알림 감시", value: "꺼 둠", level: .neutral, detail: "설정 → 확인 간격 → 즉시 깨우기 · 주기 확인은 계속"))
  } else if !p.watcherAlive {
    rows.append(StatusRow(id: "watcher", label: "알림 감시", value: "꺼짐", level: .bad, detail: "알림 없이도 주기 확인은 계속"))
  } else if case .waiting(let since)? = p.watcherRead, now.timeIntervalSince(since) > 15 {
    rows.append(StatusRow(id: "watcher", label: "알림 감시", value: "macOS 허용 대기", level: .warn, detail: "전체 디스크 접근 권한에 \(AppInfo.watcherName) 다시 추가"))
  } else if p.watcherRead == .denied {
    rows.append(StatusRow(id: "watcher", label: "알림 감시", value: "Slack 로그 못 읽음", level: .warn, detail: "전체 디스크 접근 권한 확인 후 감시 앱 재시작"))
  } else {
    let last = h?.signals.lastAt.map { " · 마지막 알림 \(ago(msDate($0), now: now))" } ?? ""
    rows.append(StatusRow(id: "watcher", label: "알림 감시", value: p.signalAuth ? "실행 중" : "실행 중 · 봇과 연결 안 됨", level: p.signalAuth ? .ok : .warn, detail: last.isEmpty ? "" : String(last.dropFirst(3))))
  }

  // 레포 동기화
  if let newest = f.repoFetch.values.max() {
    let age = now.timeIntervalSince(msDate(newest)!)
    let lvl: Level = age <= 2 * c.repoRefreshIntervalSec ? .ok : age <= 4 * c.repoRefreshIntervalSec ? .warn : .bad
    let each = f.repoFetch.sorted { $0.key < $1.key }.map { "\($0.key) \(ago(msDate($0.value), now: now))" }.joined(separator: " · ")
    rows.append(StatusRow(id: "repos", label: "레포 동기화", value: ago(msDate(newest), now: now), level: lvl, detail: each))
  }

  // 팀 결정 기록 (channel digest)
  if let d = f.lastDigestAt {
    let age = now.timeIntervalSince(msDate(d)!)
    let lvl: Level = age <= c.knowledgeIntervalSec + c.nightSec + 300 ? .ok : age <= 3 * c.knowledgeIntervalSec + c.nightSec ? .warn : .bad
    rows.append(StatusRow(id: "digest", label: "팀 결정 기록", value: ago(msDate(d), now: now), level: lvl, detail: "\(duration(c.knowledgeIntervalSec))마다 정리"))
  }

  // 대화 결정 (from the owner's Claude sessions; lastRunAt is when a run STARTED)
  if let m = c.chatDecisionsIntervalMin {
    let at = msDate(f.chatDecisionsRunAt)
    let age = at.map { now.timeIntervalSince($0) } ?? .infinity
    let lvl: Level = age <= m * 60 + c.nightSec + 300 ? .ok : age <= 3 * m * 60 + c.nightSec ? .warn : .bad
    rows.append(StatusRow(id: "chat", label: "대화 결정 기록", value: ago(at, now: now), level: at == nil ? .neutral : lvl, detail: "\(Int(m))분마다 확인"))
  }

  // 작업 기록 (the Swift bot's session records; warnings per lead decision L1)
  if let m = f.sessionMemory { rows.append(m.row(now: now)) }

  // 모델 CLI (`slackme-bot doctor`)
  if let b = f.backends { rows.append(b.row(now: now)) }

  // 리뷰 사이트
  if let s = f.site {
    let when = ago(msDate(s.at), now: now)
    if s.ok {
      let shared = s.read != nil && s.read != "owner"
      rows.append(StatusRow(id: "site", label: "리뷰 사이트", value: shared ? "게시됨 · \(when)" : "게시됨 · 나만 볼 수 있음", level: shared ? .ok : .warn, detail: shared ? "" : "공유 범위를 조직으로 바꿔야 링크 첨부"))
    } else {
      rows.append(StatusRow(id: "site", label: "리뷰 사이트", value: "게시 실패 · \(when)", level: .bad, detail: siteWhy(s.why)))
    }
  }

  // 리뷰 작업
  if let run = f.reviews.first(where: { $0.status == "running" }) {
    let since = msDate(run.startedAt ?? run.createdAt)!
    let long = now.timeIntervalSince(since) > 3 * c.reviewTimeoutMin * 60
    rows.append(StatusRow(id: "review", label: "리뷰 작업", value: "\(run.repo.split(separator: "/").last ?? "")#\(run.number) · \(duration(now.timeIntervalSince(since))) 째", level: long ? .bad : .ok))
  }

  // 재시작 (live era only: boot events)
  let boots = recs.filter { $0.kind == "boot" && cal.isDate($0.t, inSameDayAs: now) }.count
  rows.append(StatusRow(id: "boots", label: "재시작", value: "오늘 \(boots)번", level: .neutral))

  var b = StatusBoard(rows: rows)
  let core = rows.filter { ["bot", "withheld", "busy", "slack"].contains($0.id) }.map(\.level)
  b.overall = core.max() ?? .neutral
  b.overallText = !p.pollerAlive ? "꺼짐" : h == nil ? "확인 중" : b.overall == .bad ? "멈춤 의심" : b.overall == .warn ? "지연" : "정상"
  if !p.pollerAlive { b.overall = .bad }
  return b
}

/// The bot's state in one word — the ONE definition the popover and the dashboard share (same function, same inputs).
/// Needs only health.json and the poller probe: no other state file, no watcher scan.
func botOverall(_ health: Health?, _ p: Probe, now: Date) -> (Level, String) {
  var f = Files()
  f.health = health
  let b = statusBoard(f, p, [], now: now, cal: .current)
  return (b.overall, b.overallText)
}

// MARK: - Exceptions (what went wrong under the owner's name)

struct Exceptions {
  var sendFailed = 0, answerErrors = 0, refused = 0, reviewFailed = 0, searchFailed = 0, boots = 0
  var total: Int { sendFailed + answerErrors + reviewFailed + searchFailed }
}

func exceptions(_ recs: [Rec], _ f: Files, _ w: Window) -> Exceptions {
  var e = Exceptions()
  for r in recs where w.contains(r.t) {
    switch (r.kind, r.status ?? "") {
    case ("post", "failed"): e.sendFailed += 1
    case ("answer", "error"): e.answerErrors += 1
    case ("answer", "refused"): e.refused += 1
    case ("review", "failed"): e.reviewFailed += 1
    case ("boot", _): e.boots += 1
    default: break
    }
  }
  e.searchFailed = (f.health?.failures ?? []).filter { msDate($0).map(w.contains) ?? false }.count
  return e
}

#if SLACKME_SELFTEST
// MARK: - Selftest (`SlackMe --selftest`)

func selftest() -> Bool {
  var cal = Calendar(identifier: .gregorian)
  cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
  let iso = { (s: String) in Event.parseDate(s)! }
  var ok = true
  func check(_ name: String, _ cond: Bool) {
    print(cond ? "PASS" : "FAIL", name)
    if !cond { ok = false }
  }
  func rec(_ t: String, _ kind: String = "answer", _ status: String = "posted", ts: String? = nil, route: String? = "quick", done: Double? = nil) -> Rec {
    var j: [String: Any] = ["t": t, "kind": kind, "status": status, "channel": "C1"]
    if let ts { j["ts"] = ts }
    if let route { j["route"] = route }
    if let done { j["doneMs"] = done }
    return Rec(j)!
  }
  let now = iso("2026-12-11T13:53:00Z")  // 22:53 KST
  // KST midnight: 2026-12-10T15:30Z is 00:30 on 12-11 in Seoul → today; 14:30Z (23:30 KST 12-10) is not.
  let today = window(.today, now: now, cal: cal)
  check("오늘 starts at KST midnight", today.contains(iso("2026-12-10T15:30:00Z")) && !today.contains(iso("2026-12-10T14:30:00Z")))
  check("오늘 is upper-bounded by now", !today.contains(iso("2026-12-11T14:00:00Z")))
  check("7일 starts 6 days before today", window(.week, now: now, cal: cal).start == iso("2026-12-04T15:00:00Z"))
  check("median odd", median([5, 1, 3]) == 3)
  check("median even", median([4, 1, 3, 2]) == 2.5)
  check("median empty", median([]) == nil)
  let recs = [
    rec("2026-12-11T01:00:00Z", ts: "1796951800.000100", done: 30_000),
    rec("2026-12-11T02:00:00Z", route: "deep"),
    rec("2026-12-11T03:00:00Z", "answer", "skipped"),
    rec("2026-12-11T03:30:00Z", "answer", "duplicate"),
    rec("2026-12-11T04:00:00Z", "post", "sent", route: nil),
  ]
  let a = answerCounts(recs, today)
  check("counts: duplicate ignored, skipped kept", a.received == 3 && a.answered == 2 && a.quick == 1 && a.deep == 1 && a.skipped == 1 && a.sent == 1)
  check("latency prefers the bot-measured doneMs", latency(recs, today, Cadence(), cal).median == 30)
  let b = buckets(recs, .week, now: now, cal: cal)
  check("7 daily buckets, today's last", b.count == 7 && b.last!.answered == 2 && b.last!.skipped == 1)
  // Slack 읽기 thresholds on a night cadence (900 s): 16 min since the last good search is fine, 1 hour is not.
  func healthBoard(okAgo: Double, streak: Int, mode: String = "live", bundled: Bool = false) -> StatusBoard {
    let json = """
      {"v":1,"pid":7,"mode":"\(mode)","startedAt":0,"updatedAt":\(now.timeIntervalSince1970 * 1000),"failures":[],"signals":{"count":0},
       "cfg":{"poll":{"daySec":180,"nightSec":900,"dayMaxSec":300,"dayStartHour":8,"dayEndHour":23},"repoRefreshIntervalSec":900,
       "repoMaxAgeSec":300,"answerTimeoutSec":360,"knowledgeIntervalSec":1800,"chatDecisionsIntervalMin":null,
       "reviewApprovalTtlHours":24,"reviewTimeoutMin":25},
       "tick":{"okAt":\((now.timeIntervalSince1970 - okAgo) * 1000),"streak":\(streak)},"next":{"at":\((now.timeIntervalSince1970 + 60) * 1000),"sec":900},
       "packTitle":"Pack","packStatus":[{"label":"Used today","value":"3 / 10"},{"label":"Waiting","value":"1","warn":true}]}
      """
    var f = Files()
    f.health = try? JSONDecoder().decode(Health.self, from: Data(json.utf8))
    return statusBoard(f, Probe(pollerPid: 7, pollerAlive: true, watcherAlive: true, signalAuth: true), [], now: now, cal: cal, practiceOK: bundled)
  }
  // A pack's own status and title arrive display-ready; approvals are shown from their generic fields only.
  let packed = try? JSONDecoder().decode(
    Health.self,
    from: Data(
      #"{"pid":1,"mode":"live","startedAt":0,"updatedAt":0,"failures":[],"signals":{"count":0},"tick":{"streak":0},"cfg":{"poll":{"daySec":1,"nightSec":1,"dayMaxSec":1,"dayStartHour":8,"dayEndHour":23},"repoRefreshIntervalSec":1,"repoMaxAgeSec":1,"answerTimeoutSec":1,"knowledgeIntervalSec":1,"reviewApprovalTtlHours":1,"reviewTimeoutMin":1},"packTitle":"Pack","packStatus":[{"label":"Used today","value":"3 / 10"},{"label":"Waiting","value":"1","warn":true}]}"#
        .utf8))
  check("health: a pack's status rows and title, as given", packed?.pageTitle == "Pack" && packed?.packStatus?.map(\.value) == ["3 / 10", "1"] && packed?.packStatus?.last?.warn == true)
  let cfgTitled = try? JSONDecoder().decode(
    Health.self,
    from: Data(
      #"{"pid":1,"mode":"live","startedAt":0,"updatedAt":0,"failures":[],"signals":{"count":0},"tick":{"streak":0},"cfg":{"poll":{"daySec":1,"nightSec":1,"dayMaxSec":1,"dayStartHour":8,"dayEndHour":23},"repoRefreshIntervalSec":1,"repoMaxAgeSec":1,"answerTimeoutSec":1,"knowledgeIntervalSec":1,"reviewApprovalTtlHours":1,"reviewTimeoutMin":1,"packTitle":"Pack"}}"#
        .utf8))
  check("health: a title among the pack's cfg fields counts too", cfgTitled?.pageTitle == "Pack" && cfgTitled?.packStatus == nil)
  let asked = try? JSONDecoder().decode(
    [Approval].self,
    from: Data(
      #"[{"id":"a","createdAt":0,"status":"pending","summary":"Grant access","amount":"30","approvalMsgTs":"1.0","channel":"C1","expiresAt":60000},{"id":"b","createdAt":0,"status":"pending","intent":{"type":"restart_worker"},"approvalMsgTs":"2.0","channel":"C1"},{"id":"c","createdAt":0,"status":"done","amount":"5 credits"},{"id":"d","createdAt":0,"status":"pending","summary":"Send 7 credits → `acct-1`","amount":"7 credits","approvalMsgTs":"3.0","channel":"C1"}]"#
        .utf8))
  check("approvals: the pack's summary (no Slack code marks) and amount, else the intent type",
    asked?.map(\.label) == ["Grant access", "restart_worker", "요청", "Send 7 credits → acct-1"] && asked?.first?.amountText == "30" + AppInfo.tokenSuffix
      && asked?[1].amountText == nil && asked?[2].amountText == "5 credits")
  var turnFiles = Files()
  turnFiles.approvals = asked ?? []
  let turn = myTurn(turnFiles, Cadence())
  check("내 차례: generic requests, the one with a deadline first, an amount the summary names not repeated",
    turn.first?.detail == "Grant access · 30" + AppInfo.tokenSuffix && turn.first?.deadline == msDate(60000)
      && Set(turn.dropFirst().map(\.detail)) == ["restart_worker", "Send 7 credits → acct-1"] && turn.dropFirst().allSatisfy { $0.deadline == nil })
  check("action counts by status", actionCounts(asked ?? [], Window(start: .distantPast, end: .distantFuture)).pending == 3)
  func slackLevel(okAgo: Double, streak: Int) -> Level {
    healthBoard(okAgo: okAgo, streak: streak).rows.first { $0.id == "slack" }?.level ?? .neutral
  }
  check("Slack 읽기 ok 16 min after a good search at night", slackLevel(okAgo: 960, streak: 0) == .ok)
  check("Slack 읽기 warn after one failure", slackLevel(okAgo: 960, streak: 1) == .warn)
  check("Slack 읽기 bad after 3 failures", slackLevel(okAgo: 960, streak: 3) == .bad)
  check("Slack 읽기 bad 1 hour after the last good search", slackLevel(okAgo: 3600, streak: 0) == .bad)
  let live = healthBoard(okAgo: 60, streak: 0), devShadow = healthBoard(okAgo: 60, streak: 0, mode: "shadow")
  let practice = healthBoard(okAgo: 60, streak: 0, mode: "shadow", bundled: true)
  check("a live bot reads 실행 중 · 정상", live.rows.first?.value == "실행 중" && live.overallText == "정상")
  check("dev: a shadow bot still warns, as it always has", devShadow.rows.first?.value == "실행 중 · 게시 안 함(shadow)" && devShadow.overallText == "지연")
  check("bundled: 연습 모드 is said, not flagged as 지연", practice.rows.first?.value == "실행 중 · 연습 모드" && practice.overallText == "정상")
  // Copy and formatting (restyle): no "0분" tails, minutes dropped from 10 h, units split for the KPI value.
  check("duration 160 s", duration(160) == "2분 40초")
  check("duration 600 s", duration(600) == "10분")
  check("duration 3900 s", duration(3900) == "1시간 5분")
  check("duration 2 h exact", duration(7200) == "2시간")
  check("duration 16 h", duration(57_600 + 120) == "16시간")
  check("until 16 h 0 m", until(now.addingTimeInterval(57_600), now: now) == "16시간 뒤")
  check("until 20 min", until(now.addingTimeInterval(1_190), now: now) == "20분 뒤")
  check("KPI parts", durationParts(160).map { $0.0 + "|" + $0.1 } == ["2|분", "40|초"])
  check("bot marker stripped", stripBotMarker(":robot_face: 넵, 확인할게요") == "넵, 확인할게요" && stripBotMarker("보통 글") == "보통 글")
  check("preview drops colour emoji", previewText("괜찮아요 ✅ 자세한 건") == "괜찮아요 자세한 건")
  check("site reason as a fragment", !siteWhy("공개(public) 페이지는 사람 확인 없이는 바뀌지 않아요 — Share 범위를 조직으로 바꿔 주세요").hasSuffix("요"))
  // The popover and the dashboard read the bot's state through one function.
  let alive = Probe(pollerPid: 7, pollerAlive: true, watcherAlive: true, signalAuth: true)
  check("botOverall = dashboard overall (no health)", botOverall(nil, alive, now: now).1 == "확인 중")
  check("botOverall says 꺼짐 when the poller is gone", botOverall(nil, Probe(pollerPid: nil, pollerAlive: false, watcherAlive: true, signalAuth: false), now: now).1 == "꺼짐")
  // The supervisor (Supervisor.swift, Spawn.swift).
  check("backoff 1 s, then doubling, capped at 5 min", [0, 1, 2, 3, 9, 40].map(backoff) == [1, 2, 4, 8, 300, 300])
  check("exit text", exitText(1 << 8) == "종료 코드 1" && exitText(9) == "신호 9")
  let env = botEnvironment(
    ["HOME": "/h", "SSH_AUTH_SOCK": "/s", "SLACKME_TEST_STATE_DIR": "/x", "XPC_SERVICE_NAME": "v", "PATH": "/old"], path: "/new")
  check("bot env: own PATH, no test overrides, no job name", env == ["HOME": "/h", "SSH_AUTH_SOCK": "/s", "PATH": "/new"])
  check("process args of this process", processArgs(getpid())?.contains("--selftest") == true)
  let launch = try? JSONDecoder().decode(BotLaunch.self, from: Data(#"{"bin":"/b/slackme-bot","path":"/n:/usr/bin"}"#.utf8))
  check("bot-launch.json shape", launch?.bin == "/b/slackme-bot" && launch?.path == "/n:/usr/bin")
  let down = Probe(pollerPid: nil, pollerAlive: false, watcherAlive: true, signalAuth: false, supervisor: SupervisorNote(value: "봇 시작 실패", level: .bad, detail: "slackme-bot"))
  let downBoard = statusBoard(Files(), down, [], now: now, cal: cal)
  check("a failed start shows on the bot row and its own row", downBoard.rows.first?.detail == "봇 시작 실패" && downBoard.rows.contains { $0.id == "supervisor" && $0.level == .bad })
  func watcherRow(_ r: WatcherRead?) -> StatusRow? {
    statusBoard(Files(), Probe(pollerPid: 7, pollerAlive: true, watcherAlive: true, signalAuth: true, watcherRead: r), [], now: now, cal: cal).rows.first { $0.id == "watcher" }
  }
  check("watcher held by a privacy prompt is not 실행 중", watcherRow(.waiting(since: now.addingTimeInterval(-60)))?.value == "macOS 허용 대기")
  check("a watcher just started is not flagged yet", watcherRow(.waiting(since: now.addingTimeInterval(-5)))?.value == "실행 중")
  check("a watcher that reads is 실행 중", watcherRow(.reading)?.value == "실행 중" && watcherRow(.denied)?.value == "Slack 로그 못 읽음")
  // watcher.log as the watcher writes it; only the lines after its LAST start count.
  let wlog = NSTemporaryDirectory() + "slackme-selftest-watcher.log"
  func wstate(_ lines: [String]) -> WatcherRead? {
    try? (lines.joined(separator: "\n") + "\n").write(toFile: wlog, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: wlog) }
    return watcherReadState(wlog)
  }
  let start = "2026-12-12T17:42:02Z [watcher] 시작 (허용 채널 4개, DM 포함)"
  let tailing = "2026-12-12T17:42:02Z [watcher] Slack 로그 감시 시작: /x/webapp-console.log"
  let cannot = "2026-12-12T17:42:03Z [watcher] Slack 로그를 읽을 수 없음 — Slack 데스크톱 실행 여부 / Full Disk Access 확인"
  let startedAt = ISO8601DateFormatter().date(from: "2026-12-12T17:42:02Z")
  check("watcher.log: held at the first read", startedAt != nil && wstate([tailing, start]) == startedAt.map { .waiting(since: $0) })
  check("watcher.log: reading", wstate([start, tailing]) == .reading)
  check("watcher.log: denied", wstate([start, tailing, cannot]) == .denied)
  check("watcher.log: an old denial before the last start does not count", wstate([start, tailing, cannot, start, tailing]) == .reading)
  check("watcher.log: Slack's log found later reads again", wstate([start, cannot, tailing]) == .reading && wstate([start, tailing, cannot, tailing]) == .reading)
  let off = statusBoard(Files(), Probe(pollerPid: 7, pollerAlive: true, watcherAlive: false, signalAuth: false, watcherEnabled: false), [], now: now, cal: cal)
  check("a watcher turned off in settings is 꺼 둠, not a failure", off.rows.first { $0.id == "watcher" }.map { $0.value == "꺼 둠" && $0.level == .neutral } == true)
  pathsSelftest(check)
  setupSelftest(check)
  setupClaudeSelftest(check)
  setupStepsSelftest(check)
  MainActor.assumeIsolated {
    presetsSelftest(check)
    setupPresetsSelftest(check)
    fullDiskAccessSelftest(check)
    channelsSelftest(check)
    toolsSelftest(check)
  }
  hubSelftest(check)
  importsSelftest(check)
  onboardingSelftest(check)
  rexSelftest(check)
  print(ok ? "selftest: all passed" : "selftest: FAILED")
  return ok
}
#endif


/// The bot's site-publish reason (a fixed sentence from src/site-publish.ts) as a fragment.
func siteWhy(_ why: String?) -> String {
  guard let why, !why.isEmpty else { return "" }
  if why.contains("Share 범위") || why.contains("public") { return "공개 페이지라 사람 확인 필요 · 공유 범위를 조직으로" }
  if why.contains("거절") { return "게시 권한 거절" }
  if why.contains("받지 못함") { return "게시 결과 없음" }
  return why
}
