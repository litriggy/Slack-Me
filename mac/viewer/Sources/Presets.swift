// 설정 프리셋: 절약 · 추천 · 최고 품질, each a value for every tunable option (models and thinking levels, answer limits,
// polling, digest and refresh cadence, session records, the knowledge folder, PR review limits), within the bot's own
// rules (ConfigLoader: types, ranges, choices). 추천 is the bot's defaults with the recommended models. Personal lists and
// paths get no invented values (setup fills the review repos and the work projects from the repos it found; the rest stay
// empty), and what reads private material or acts in the owner's name stays off in every preset: the owner turns it on.
// 시작하기 writes a preset with one config patch right after init (SetupPresets.swift); 설정's 프리셋 row fills the values
// the config does not have and changes the owner's own only on 내가 바꾼 값도 바꾸기.

import AppKit
import SwiftUI

enum PresetKind: Int, CaseIterable, Identifiable, Hashable {
  case saving, recommended, best
  var id: Int { rawValue }
  var title: String { ["절약", "추천", "최고 품질"][rawValue] }
  var about: String {
    switch self {
    case .saving: return "가벼운 모델과 낮은 생각 수준, 느긋한 확인 간격으로 비용을 아껴요"
    case .recommended: return "답의 질과 비용의 균형이에요 · 처음이라면 이걸로 시작해요"
    case .best: return "가장 좋은 모델과 높은 생각 수준, 짧은 확인 간격 · 비용이 가장 많이 들어요"
    }
  }
}

/// A preset value: text, a whole number or a switch (what every preset path holds).
enum PresetValue: Equatable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
  case text(String), number(Int), flag(Bool)
  init(stringLiteral v: String) { self = .text(v) }
  init(integerLiteral v: Int) { self = .number(v) }
  init(booleanLiteral v: Bool) { self = .flag(v) }
  var json: Any {
    switch self {
    case .text(let s): return s
    case .number(let n): return n
    case .flag(let b): return b
    }
  }
}

/// One option and its value in each preset.
struct PresetRow {
  /// tuned: the presets set it (설정's row fills and changes it). privacy: off in every preset and never changed by 설정's
  /// row (the owner turns it on). personal: the owner's own (written only by setup, from what it knows).
  enum Kind { case tuned, privacy, personal }
  let path: [String]
  /// 절약, 추천, 최고 품질.
  let values: [PresetValue]
  let kind: Kind
  var id: String { path.joined(separator: ".") }
  func value(_ k: PresetKind) -> PresetValue { values[k.rawValue] }
}

/// One value to write: its config path and JSON value.
struct PresetSetting {
  let path: [String]
  let value: Any
  var id: String { path.joined(separator: ".") }
}

enum Presets {
  private static func r(_ id: String, _ saving: PresetValue, _ recommended: PresetValue, _ best: PresetValue, _ kind: PresetRow.Kind = .tuned) -> PresetRow {
    PresetRow(path: id.split(separator: ".").map(String.init), values: [saving, recommended, best], kind: kind)
  }
  private static func all(_ id: String, _ v: PresetValue, _ kind: PresetRow.Kind = .tuned) -> PresetRow { r(id, v, v, v, kind) }

  /// Every option a preset writes, in 설정's order: 절약, 추천, 최고 품질.
  static let rows: [PresetRow] = [
    // 감시
    all("trigger.posterModel", "haiku"),
    // 답변
    r("answer.model", "sonnet", "opus", "opus"),
    r("answer.deepEffort", "medium", "high", "xhigh"),
    r("answer.quickModel", "sonnet", "sonnet", "opus"),  // answers take a thinking level: haiku stays where none is passed
    r("answer.quickEffort", "low", "medium", "high"),
    r("answer.routerModel", "haiku", "haiku", "sonnet"),
    r("answer.timeoutSec", 300, 300, 600),
    r("answer.maxConcurrent", 1, 2, 2),
    r("answer.threadMessages", 20, 30, 50),
    // 확인 간격
    r("poll.daySec", 300, 180, 120),
    r("poll.dayMaxSec", 600, 300, 240),
    r("poll.nightSec", 1800, 900, 600),
    all("poll.dayStartHour", 8),
    all("poll.dayEndHour", 23),
    // 팀 지식
    r("knowledge.intervalSec", 3600, 1800, 900),
    r("knowledge.model", "haiku", "sonnet", "opus"),
    r("knowledge.maxDecisionsKb", 32, 48, 64),
    r("knowledge.chatDecisions.intervalMin", 60, 30, 15),
    r("knowledge.chatDecisions.model", "haiku", "sonnet", "opus"),
    r("repoRefreshIntervalSec", 1800, 900, 600),
    r("repoMaxAgeSec", 600, 300, 120),
    // 작업 기록
    all("sessionMemory.enabled", false, .privacy),
    all("sessionMemory.record.decisions", true),
    all("sessionMemory.record.results", true),
    all("sessionMemory.record.process", true),
    all("sessionMemory.audience", "answer", .privacy),
    r("sessionMemory.model", "haiku", "sonnet", "opus"),
    r("sessionMemory.maxChunksPerRun", 2, 4, 6),
    all("sessionMemory.idleMin", 30),
    r("sessionMemory.intervalMin", 60, 30, 15),
    all("sessionMemory.keepSessions", 200),
    all("sessionMemory.keepDays", 180),
    all("sessionMemory.retention", "archive"),
    // 지식 폴더 (off until the owner turns it on in the guide or 설정; its default folder is the app's)
    all("hub.dir", .text(Hub.defaultDir), .personal),
    all("hub.collect.memory", false, .privacy),
    all("hub.collect.dualBrain", false, .privacy),
    all("hub.collect.plans", false, .privacy),
    all("hub.collect.notes", false, .privacy),
    all("hub.collect.recaps", false, .privacy),
    r("hub.intervalMin", 60, 30, 15),
    r("hub.docsModel", "haiku", "sonnet", "opus"),
    r("hub.maxDocsPerRun", 2, 3, 5),
    // PR 리뷰
    all("review.autoApprove", false, .privacy),
    all("review.ownerAutoPost", false, .privacy),
    r("review.claudeModel", "sonnet", "opus", "opus"),
    r("review.codeReviewLevel", "medium", "high", "xhigh"),
    all("review.agyFullCheckout", false, .privacy),
    r("review.timeoutMin", 25, 25, 40),
    r("review.maxDiffKb", 200, 400, 400),
    r("review.maxQueue", 3, 5, 5),
    all("review.approvalTtlHours", 24),
  ]

  static func row(_ id: String) -> PresetRow? { rows.first { $0.id == id } }
  static func value(_ k: PresetKind, _ id: String) -> PresetValue? { row(id)?.value(k) }

  /// 설정's field for a path (label, kind, fallback).
  static func field(_ path: [String]) -> Field? { settingsSections.flatMap(\.fields).first { $0.path == path } }

  /// A value as 설정 shows it: with its unit for numbers, an option's name, else as it is.
  static func show(_ f: Field, _ v: Any?) -> String {
    if case .int(let unit) = f.kind, let n = v as? Int { return "\(n)\(unit)" }
    return f.show(v)
  }

  /// The config patch 설정 sends (kind config, mode patch, baseSha, changes, confirmedPaths) for every value the config
  /// does not hold yet; nil when it holds them all. confirmedPaths names each path set, plus each block the file does not
  /// have yet (the save tool sees that whole new block change), as 설정's own saves confirm it.
  static func request(_ values: [PresetSetting], config: [String: Any], baseSha: String) -> [String: Any]? {
    let changes = values.filter { canonical(jsonGet(config, $0.path)) != canonical($0.value) }
    guard !changes.isEmpty else { return nil }
    var confirmed = changes.map(\.id)
    for c in changes {
      guard let i = c.path.indices.first(where: { jsonGet(config, Array(c.path[...$0])) == nil }), i < c.path.count - 1 else { continue }
      let block = c.path[...i].joined(separator: ".")
      if !confirmed.contains(block) { confirmed.append(block) }
    }
    return [
      "kind": "config", "mode": "patch", "baseSha": baseSha, "changes": changes.map { ["path": $0.path, "value": $0.value] as [String: Any] },
      "confirmedPaths": confirmed,
    ]
  }

  // MARK: 설정's 프리셋 row

  /// What applying a preset in 설정 does (pure): `fills` are the tuned values the config does not have (and 설정 shows
  /// differently while unset), `changed` the ones the owner set to something else. Privacy and personal values are never
  /// part of it. The 지식 폴더 values join only when the file has a hub block or its default folder passes the rules (the
  /// save tool checks the folder as soon as the block appears).
  struct Plan {
    struct Item {
      let field: Field
      let current: Any?
      let value: Any
    }
    var fills: [Item] = []
    var changed: [Item] = []
    var isEmpty: Bool { fills.isEmpty && changed.isEmpty }
  }

  static func plan(_ k: PresetKind, config: [String: Any], hubUsable: Bool) -> Plan {
    var plan = Plan()
    for row in rows where row.kind == .tuned {
      guard let f = field(row.path) else { continue }
      if row.path.first == "hub", jsonGet(config, ["hub"]) == nil, !hubUsable { continue }
      let v = row.value(k).json
      if let cur = jsonGet(config, row.path) {
        if canonical(cur) != canonical(v) { plan.changed.append(Plan.Item(field: f, current: cur, value: v)) }
      } else if canonical(f.fallback) != canonical(v) {
        plan.fills.append(Plan.Item(field: f, current: f.fallback, value: v))
      }
    }
    return plan
  }

  /// The preset the config already is (every tuned value as the preset has it), if any.
  static func matching(_ config: [String: Any], hubUsable: Bool) -> PresetKind? {
    PresetKind.allCases.first { plan($0, config: config, hubUsable: hubUsable).isEmpty }
  }

  /// The row's word on the picked preset.
  static func status(_ plan: Plan) -> String {
    if plan.isEmpty { return "지금 이 프리셋 그대로예요" }
    return [plan.fills.isEmpty ? nil : "빈 값 \(plan.fills.count)개", plan.changed.isEmpty ? nil : "내가 바꾼 값 \(plan.changed.count)개"]
      .compactMap { $0 }.joined(separator: " · ")
  }

  /// Every value the question lists, none left out (what is confirmed is exactly what is shown): each value 적용 fills,
  /// then each of the owner's own it would change, as "섹션 · 이름: 값" (two sections share some names).
  static func confirmLines(_ plan: Plan) -> (fills: [String], changed: [String]) {
    func name(_ f: Field) -> String { (settingsSections.first { $0.fields.contains { $0.id == f.id } }.map { "\($0.title) · " } ?? "") + f.label }
    return (
      plan.fills.map { "• \(name($0.field)): \(show($0.field, $0.value))" },
      plan.changed.map { "• \(name($0.field)): \(show($0.field, $0.current)) → \(show($0.field, $0.value))" }
    )
  }

  /// The one question before a preset is saved in 설정: every value it fills, and the owner's own listed apart with 내가
  /// 바꾼 값도 바꾸기 (never the Return default). nil: 취소; true: the owner's own values too.
  @MainActor
  static func confirm(_ k: PresetKind, _ plan: Plan) -> Bool? {
    NSApp.activate(ignoringOtherApps: true)
    let (a, answers) = confirmAlert(k, plan)
    let i = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    return i >= 0 && i < answers.count ? answers[i] : nil
  }

  /// The question itself, and what each of its buttons answers.
  @MainActor
  static func confirmAlert(_ k: PresetKind, _ plan: Plan) -> (NSAlert, [Bool?]) {
    let lines = confirmLines(plan)
    var list: [String] = []
    if !lines.fills.isEmpty { list += ["빈 값 \(lines.fills.count)개를 채워요"] + lines.fills }
    if !lines.changed.isEmpty { list += (list.isEmpty ? [] : [""]) + ["내가 바꾼 값 \(lines.changed.count)개 (‘내가 바꾼 값도 바꾸기’에서만 바꿔요)"] + lines.changed }
    let a = NSAlert()
    a.messageText = "\(k.title) 프리셋을 적용할까요?"
    a.informativeText = "아래 값을 저장하면 봇이 쉴 때 다시 시작하며 적용해요. 이전 설정은 state/edits/에 남아요."
    // The whole list, scrolling past a screenful: nothing is confirmed unseen.
    let scroll = NSTextView.scrollableTextView()
    scroll.frame = NSRect(x: 0, y: 0, width: 460, height: min(300, CGFloat(list.count) * 17 + 14))
    scroll.borderType = .bezelBorder
    if let text = scroll.documentView as? NSTextView {
      text.string = list.joined(separator: "\n")
      text.font = .systemFont(ofSize: 12)
      text.isEditable = false
      text.textContainerInset = NSSize(width: 4, height: 6)
    }
    a.accessoryView = scroll
    var answers: [Bool?] = []
    if !plan.fills.isEmpty {
      a.addButton(withTitle: "빈 값만 채우기")
      answers.append(false)
    }
    if !plan.changed.isEmpty {
      a.addButton(withTitle: "내가 바꾼 값도 바꾸기")
      answers.append(true)
    }
    let cancel = a.addButton(withTitle: "취소")
    answers.append(nil)
    cancel.keyEquivalent = "\u{1b}"
    if plan.fills.isEmpty {
      // Only the owner's own would change: Return cancels, the change is a click.
      a.buttons.first?.keyEquivalent = ""
      cancel.keyEquivalent = "\r"
    }
    return (a, answers)
  }

  /// A preset save at 시작 that failed, said once setup is over: a sheet on the dashboard window (none in tests: logged).
  @MainActor
  static func tell(_ why: String) {
    logger.notice("setup: preset not saved: \(why, privacy: .public)")
    guard NSApp != nil, let w = NSApp.windows.first(where: { $0.isVisible && $0.title == dashboardTitle }) else { return }
    let a = NSAlert()
    a.messageText = "설정 프리셋을 저장하지 못했어요"
    a.informativeText = "\(why)\n\n봇은 기본값으로 시작해요. 설정 맨 위의 프리셋에서 다시 적용할 수 있어요."
    a.addButton(withTitle: "확인")
    a.beginSheetModal(for: w)
  }
}

extension SettingsModel {
  /// The 지식 폴더 values can be filled: the file has its block, or the default folder passes the rules.
  var presetHubUsable: Bool {
    if jsonGet(original, ["hub"]) != nil { return true }
    let projects = (jsonGet(original, ["knowledge", "chatDecisions", "projects"]) as? [Any])?.compactMap { $0 as? String } ?? []
    return hubCheck(Hub.defaultDir, projects: projects).usable
  }

  /// 적용: the plan, one question, then saveFields (설정's own path: the same restart when idle). `done` gets the row's note
  /// (nil: cancelled).
  func applyPreset(_ k: PresetKind, _ done: @escaping @MainActor ((String, Level)?) -> Void) {
    let plan = Presets.plan(k, config: original, hubUsable: presetHubUsable)
    guard !plan.isEmpty else { return done(("이미 \(k.title) 프리셋 값이에요", .ok)) }
    guard let overwrite = Presets.confirm(k, plan) else { return done(nil) }
    let items = plan.fills + (overwrite ? plan.changed : [])
    guard !items.isEmpty else { return done(("바꾼 게 없어요", .ok)) }
    savePreset(items, k, done)
  }

  /// The save; refused while it sets 지식 폴더 values (the save tool judges the folder's rules), the rest once more
  /// without them.
  private func savePreset(_ items: [Presets.Plan.Item], _ k: PresetKind, withoutHub: Bool = false, _ done: @escaping @MainActor ((String, Level)?) -> Void) {
    saveFields(items.map { ($0.field, $0.value) }, confirmedByCaller: true) { [weak self] reply in
      let hub = items.filter { $0.field.path.first == "hub" }
      if reply["ok"] as? Bool == true {
        done(withoutHub ? ("\(k.title) 프리셋을 적용했어요 · 지식 폴더 값은 빼고요", .warn) : ("\(k.title) 프리셋을 적용했어요 · 봇이 쉴 때 다시 시작하며 적용해요", .ok))
      } else if reply["cancelled"] as? Bool == true {
        done(("저장 안 함", .warn))
      } else if reply["conflict"] as? Bool == true {
        done(("설정 파일이 바뀌어 새로 불러왔어요 · 다시 적용해 주세요", .warn))
      } else if !hub.isEmpty, hub.count < items.count, let self {
        self.savePreset(items.filter { $0.field.path.first != "hub" }, k, withoutHub: true, done)
      } else {
        done(((reply["error"] as? String) ?? "저장하지 못했어요", .bad))
      }
    }
  }
}

/// 설정's 프리셋 row (top of the page): pick a preset and 적용. The values the config lacks are filled; what the owner set
/// is changed only on 내가 바꾼 값도 바꾸기.
struct PresetSettingsRow: View {
  @Environment(\.palette) var p
  @ObservedObject var s: SettingsModel
  @State private var picked: PresetKind?
  @State private var note: (String, Level)?

  var body: some View {
    let usable = s.presetHubUsable
    let k = picked ?? Presets.matching(s.original, hubUsable: usable) ?? .recommended
    let plan = Presets.plan(k, config: s.original, hubUsable: usable)
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 10) {
        Text("프리셋").font(TS.body).foregroundStyle(p.fg)
        Seg(items: PresetKind.allCases.map { ($0, $0.title) }, selection: Binding(get: { k }, set: { picked = $0; note = nil }))
        OutlineButton(text: "적용", icon: "wand.and.stars") { s.applyPreset(k) { note = $0 } }
          .disabled(plan.isEmpty || s.saving).opacity(plan.isEmpty || s.saving ? 0.4 : 1)
        Spacer(minLength: 8)
        Text(note?.0 ?? Presets.status(plan)).font(TS.caption).foregroundStyle(note.flatMap { p.attention($0.1) } ?? p.mutedFg)
          .lineLimit(1).truncationMode(.tail)
      }
      Text("\(k.about) · 비어 있는 값만 채우고, 내가 바꾼 값은 물어본 뒤에만 바꿔요").font(TS.caption).foregroundStyle(p.faint)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, 16).padding(.vertical, 12)
    .background(p.surface, in: RoundedRectangle(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.surfaceBorder, lineWidth: 1))
  }
}

#if SLACKME_SELFTEST
/// `SlackMe --preset-patch <config.json> [--preset saving|recommended|best]`: the config patch 시작 would send for that
/// preset on that config (no personal lists; the 지식 폴더 by this data root's rules) as one JSON line, for the bot's own
/// save tool to judge after an init (what its loader accepts is the last word on the table). nil: no config there.
func presetPatchJSON(_ file: String, _ kind: String?) -> String? {
  guard let data = FileManager.default.contents(atPath: file), let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
  var p = SetupPreset()
  p.kind = ["saving": .saving, "best": .best][kind ?? ""] ?? .recommended
  let usable = Hub.check(dir: Hub.defaultDir, home: AppPaths.home, dataRoot: AppPaths.dataRoot, projectRoots: []).usable
  guard let op = Presets.request(p.values(repos: [], projects: [], hubUsable: usable), config: config, baseSha: sha256Hex(data)),
    let json = try? JSONSerialization.data(withJSONObject: op, options: [.sortedKeys])
  else { return "{}" }
  return String(decoding: json, as: UTF8.self)
}

// MARK: - Selftest

/// The bot's own rules for each preset path (ConfigLoader's schema and the Swift-only blocks: type, range, choices),
/// mirrored for the selftest: the app is built apart from the bot's package.
enum PresetRule {
  case text, model, flag, number(min: Int, max: Int?), oneOf([String])

  static let efforts = ["low", "medium", "high", "xhigh", "max"]
  static let all: [String: PresetRule] = [
    "trigger.posterModel": .model, "answer.model": .model, "answer.deepEffort": .oneOf(efforts), "answer.quickModel": .model,
    "answer.quickEffort": .oneOf(efforts), "answer.routerModel": .model, "answer.timeoutSec": .number(min: 1, max: nil),
    "answer.maxConcurrent": .number(min: 1, max: nil), "answer.threadMessages": .number(min: 1, max: nil),
    "poll.daySec": .number(min: 60, max: nil), "poll.dayMaxSec": .number(min: 60, max: nil), "poll.nightSec": .number(min: 60, max: nil),
    "poll.dayStartHour": .number(min: 0, max: 23), "poll.dayEndHour": .number(min: 1, max: 24),
    "knowledge.intervalSec": .number(min: 1, max: nil), "knowledge.model": .model, "knowledge.maxDecisionsKb": .number(min: 1, max: nil),
    "knowledge.chatDecisions.intervalMin": .number(min: 1, max: nil), "knowledge.chatDecisions.model": .model,
    "repoRefreshIntervalSec": .number(min: 1, max: nil), "repoMaxAgeSec": .number(min: 1, max: nil),
    "sessionMemory.enabled": .flag, "sessionMemory.record.decisions": .flag, "sessionMemory.record.results": .flag,
    "sessionMemory.record.process": .flag, "sessionMemory.audience": .oneOf(["answer", "owner"]), "sessionMemory.model": .model,
    "sessionMemory.maxChunksPerRun": .number(min: 1, max: nil), "sessionMemory.idleMin": .number(min: 1, max: nil),
    "sessionMemory.intervalMin": .number(min: 1, max: nil), "sessionMemory.keepSessions": .number(min: 1, max: nil),
    "sessionMemory.keepDays": .number(min: 1, max: nil), "sessionMemory.retention": .oneOf(["archive", "delete"]),
    "hub.dir": .text, "hub.collect.memory": .flag, "hub.collect.dualBrain": .flag, "hub.collect.plans": .flag, "hub.collect.notes": .flag,
    "hub.collect.recaps": .flag, "hub.intervalMin": .number(min: 1, max: nil), "hub.docsModel": .model, "hub.maxDocsPerRun": .number(min: 1, max: nil),
    "review.autoApprove": .flag, "review.ownerAutoPost": .flag, "review.claudeModel": .model,
    "review.codeReviewLevel": .oneOf(["low", "medium", "high", "xhigh"]), "review.agyFullCheckout": .flag,
    "review.timeoutMin": .number(min: 1, max: nil), "review.maxDiffKb": .number(min: 1, max: nil), "review.maxQueue": .number(min: 1, max: nil),
    "review.approvalTtlHours": .number(min: 1, max: nil),
  ]

  func allows(_ v: PresetValue) -> Bool {
    switch (self, v) {
    case (.text, .text(let s)): return !s.isEmpty
    case (.model, .text(let s)): return ["opus", "sonnet", "haiku"].contains(s)
    case (.flag, .flag): return true
    case (.number(let lo, let hi), .number(let n)): return n >= lo && (hi.map { n <= $0 } ?? true)
    case (.oneOf(let options), .text(let s)): return options.contains(s)
    default: return false
    }
  }
}

/// The three tables (within the bot's rules; 추천 = the bot's defaults but the recommended models; 절약 never above 추천,
/// 최고 품질 never below), what 설정's row fills and what it changes only when asked, and that nothing in 설정 is left blank
/// where a value is expected.
@MainActor
func presetsSelftest(_ check: (String, Bool) -> Void) {
  let rows = Presets.rows
  check("presets: every row within the bot's rules, in all three presets",
    rows.allSatisfy { row in PresetRule.all[row.id].map { rule in PresetKind.allCases.allSatisfy { rule.allows(row.value($0)) } } ?? false }
      && rows.count == PresetRule.all.count && Set(rows.map(\.id)).count == rows.count)
  check("presets: every row is one of 설정's fields, of the same kind, its choices offered",
    rows.allSatisfy { row in
      guard let f = Presets.field(row.path) else { return false }
      return PresetKind.allCases.allSatisfy { k in
        switch (f.kind, row.value(k)) {
        case (.choice(let o), .text(let s)): return o.contains(s)
        case (.options(let o), .text(let s)): return o.contains { $0.0 == s }
        case (.int, .number), (.bool, .flag), (.text, .text): return true
        default: return false
        }
      }
    })
  func num(_ k: PresetKind, _ id: String) -> Int { if case .number(let n)? = Presets.value(k, id) { return n } else { return -1 } }
  check("presets: polling stays in order (낮 최대 ≥ 낮 간격, the day ends after it starts)",
    PresetKind.allCases.allSatisfy { num($0, "poll.dayMaxSec") >= num($0, "poll.daySec") && num($0, "poll.dayEndHour") > num($0, "poll.dayStartHour") })

  // 추천: the bot's own defaults (ConfigLoader, SessionMemoryDefaults, HubDefaults), the recommended models, privacy off.
  let loaderDefaults: [String: PresetValue] = [
    "trigger.posterModel": "haiku", "answer.model": "sonnet", "answer.deepEffort": "high", "answer.quickModel": "sonnet", "answer.quickEffort": "medium",
    "answer.routerModel": "haiku", "answer.timeoutSec": 300, "answer.maxConcurrent": 2, "answer.threadMessages": 30, "poll.daySec": 180,
    "poll.dayMaxSec": 300, "poll.nightSec": 900, "poll.dayStartHour": 8, "poll.dayEndHour": 23, "knowledge.intervalSec": 1800,
    "knowledge.model": "sonnet", "knowledge.maxDecisionsKb": 48, "knowledge.chatDecisions.intervalMin": 30, "knowledge.chatDecisions.model": "sonnet",
    "repoRefreshIntervalSec": 900, "repoMaxAgeSec": 300, "sessionMemory.enabled": false, "sessionMemory.record.decisions": true,
    "sessionMemory.record.results": true, "sessionMemory.record.process": true, "sessionMemory.audience": "answer", "sessionMemory.model": "sonnet",
    "sessionMemory.maxChunksPerRun": 4, "sessionMemory.idleMin": 30, "sessionMemory.intervalMin": 30, "sessionMemory.keepSessions": 200,
    "sessionMemory.keepDays": 180, "sessionMemory.retention": "archive", "hub.dir": .text(Hub.defaultDir), "hub.collect.memory": true,
    "hub.collect.dualBrain": true, "hub.collect.plans": true, "hub.collect.notes": true, "hub.collect.recaps": true, "hub.intervalMin": 30,
    "hub.docsModel": "sonnet", "hub.maxDocsPerRun": 3, "review.autoApprove": false, "review.ownerAutoPost": false, "review.claudeModel": "opus",
    "review.codeReviewLevel": "high", "review.agyFullCheckout": false, "review.timeoutMin": 25, "review.maxDiffKb": 400, "review.maxQueue": 5,
    "review.approvalTtlHours": 24,
  ]
  let tunedAway = rows.filter { $0.value(.recommended) != loaderDefaults[$0.id] }.map(\.id)
  check("presets: 추천 is the bot's defaults, but deep answers on opus and the 지식 폴더's own-notes sources off",
    loaderDefaults.count == rows.count
      && tunedAway == ["answer.model", "hub.collect.memory", "hub.collect.dualBrain", "hub.collect.plans", "hub.collect.notes", "hub.collect.recaps"])
  check("presets: what reads private material or acts as the owner is off in all three",
    rows.filter { $0.kind == .privacy }.allSatisfy { row in PresetKind.allCases.allSatisfy { row.value($0) != .flag(true) } }
      && Set(rows.filter { $0.kind == .privacy }.map(\.id)) == [
        "sessionMemory.enabled", "sessionMemory.audience", "hub.collect.memory", "hub.collect.dualBrain", "hub.collect.plans", "hub.collect.notes",
        "hub.collect.recaps", "review.autoApprove", "review.ownerAutoPost", "review.agyFullCheckout",
      ])
  check("presets: no invented personal values (only the app's default 지식 폴더 location is in the table)",
    rows.filter { $0.kind == .personal }.map(\.id) == ["hub.dir"]
      && ["review.repos", "knowledge.chatDecisions.projects", "knowledge.teamAuthors", "knowledge.ownerNotesDirs", "review.agyBin", "review.agyModel"]
        .allSatisfy { Presets.row($0) == nil })
  // 절약 never costs more than 추천, 최고 품질 never less: models and thinking up, amounts up, intervals down.
  let modelRank = ["haiku": 0, "sonnet": 1, "opus": 2]
  let levelRank = Dictionary(uniqueKeysWithValues: PresetRule.efforts.enumerated().map { ($1, $0) })
  let intervals: Set = [
    "poll.daySec", "poll.dayMaxSec", "poll.nightSec", "knowledge.intervalSec", "knowledge.chatDecisions.intervalMin", "repoRefreshIntervalSec",
    "repoMaxAgeSec", "sessionMemory.intervalMin", "hub.intervalMin",
  ]
  func rank(_ row: PresetRow, _ k: PresetKind) -> Int? {
    switch (PresetRule.all[row.id], row.value(k)) {
    case (.model?, .text(let s)): return modelRank[s]
    case (.oneOf?, .text(let s)): return levelRank[s]
    case (.number?, .number(let n)): return intervals.contains(row.id) ? -n : n  // a shorter interval is more (and costs more)
    default: return nil
    }
  }
  let ordered = rows.filter { $0.kind == .tuned && !["poll.dayStartHour", "poll.dayEndHour", "sessionMemory.retention"].contains($0.id) }
  check("presets: 절약 ≤ 추천 ≤ 최고 품질 on every model, thinking level, amount and (reversed) interval",
    ordered.allSatisfy { row in
      guard let a = rank(row, .saving), let b = rank(row, .recommended), let c = rank(row, .best) else { return row.value(.saving) == row.value(.best) }
      return a <= b && b <= c
    }
      && rank(Presets.row("poll.daySec")!, .saving)! < rank(Presets.row("poll.daySec")!, .best)!)

  // 설정's row: fill-only by default, the owner's own only when asked; privacy and personal never.
  let fresh: [String: Any] = [
    "principal": ["name": "홍길동", "pronoun": "they"], "answer": [String: Any](), "trigger": ["channels": ["C0FAKECHAN1"], "postMode": "shadow"],
    "knowledge": ["channels": ["C0FAKECHAN1"]], "review": ["enabled": false], "watcher": ["enabled": false],
  ]
  let fill = Presets.plan(.recommended, config: fresh, hubUsable: true)
  let fillIds = Set(fill.fills.map(\.field.id))
  check("설정 preset: on a fresh config it only fills, every tuned value 설정 would show differently or blank",
    fill.changed.isEmpty && fillIds.contains("answer.model") && fillIds.contains("poll.daySec") && fillIds.contains("review.timeoutMin")
      && !fillIds.contains("sessionMemory.model")  // unset, and 설정 already shows sonnet (the same)
      && fill.fills.allSatisfy { Presets.row($0.field.id)?.kind == .tuned })
  var owned = fresh
  setJSON(&owned, ["answer", "model"], "haiku")  // the owner's own
  setJSON(&owned, ["poll", "daySec"], 180)  // as 추천 has it
  setJSON(&owned, ["sessionMemory", "enabled"], true)  // privacy: never touched
  setJSON(&owned, ["hub", "collect", "memory"], true)
  setJSON(&owned, ["review", "agyModel"], "fake-model")  // personal: never touched
  let mixed = Presets.plan(.recommended, config: owned, hubUsable: true)
  let touched = Set((mixed.fills + mixed.changed).map(\.field.id))
  let saving = Presets.plan(.saving, config: fresh, hubUsable: true)
  let shown = Presets.confirmLines(saving), mixedShown = Presets.confirmLines(mixed)
  check("설정 preset: the question lists every value it saves, each once by section and name (none cut off), the owner's as old → new",
    shown.fills.count == saving.fills.count && saving.fills.count > 12 && Set(shown.fills).count == shown.fills.count
      && zip(saving.fills, shown.fills).allSatisfy { $1.contains($0.field.label) } && shown.fills.contains("• 작업 기록 · 정리 모델: haiku")
      && shown.fills.contains("• 팀 지식 · 정리 모델: haiku") && shown.fills.contains("• 확인 간격 · 낮 간격: 300초")
      && mixedShown.changed == ["• 답변 · 깊게 답할 때: haiku → opus"])
  check("설정 preset: a value the owner set differently is listed apart (changed only on 내가 바꾼 값도 바꾸기), one already as the preset is not",
    mixed.changed.map(\.field.id) == ["answer.model"] && canonical(mixed.changed.first?.current) == canonical("haiku")
      && canonical(mixed.changed.first?.value) == canonical("opus") && !touched.contains("poll.daySec") && !fill.fills.isEmpty)
  check("설정 preset: privacy switches and personal values are never filled or changed",
    !touched.contains { $0.hasPrefix("sessionMemory.enabled") || $0.hasPrefix("hub.collect.") || $0.hasPrefix("review.auto") || $0 == "review.ownerAutoPost" }
      && !touched.contains("review.agyModel") && !touched.contains("hub.dir") && !touched.contains("review.agyFullCheckout"))
  check("설정 preset: the 지식 폴더 values wait while its default folder would be refused (no hub block yet)",
    !Presets.plan(.saving, config: fresh, hubUsable: false).fills.contains { $0.field.path.first == "hub" }
      && Presets.plan(.saving, config: fresh, hubUsable: true).fills.contains { $0.field.id == "hub.intervalMin" })
  var applied = fresh
  for item in fill.fills { setJSON(&applied, item.field.path, item.value) }
  check("설정 preset: once applied, the config is that preset, and applying again changes nothing",
    Presets.matching(applied, hubUsable: true) == .recommended && Presets.plan(.recommended, config: applied, hubUsable: true).isEmpty
      && Presets.matching(fresh, hubUsable: true) == nil && Presets.status(Presets.plan(.recommended, config: applied, hubUsable: true)) == "지금 이 프리셋 그대로예요")
  // Nothing blank where 설정 expects a value, after either way of applying.
  func blanks(_ config: [String: Any]) -> [String] {
    settingsSections.flatMap(\.fields).filter { f in
      switch f.kind {
      case .int, .choice, .options: return true
      case .text: return !f.optional
      default: return false
      }
    }
    .filter { jsonGet(config, $0.path) == nil && $0.fallback == nil }.map(\.id)
  }
  var viaSetup = fresh
  for v in SetupPreset().values(repos: [], projects: [], hubUsable: true) { setJSON(&viaSetup, v.path, v.value) }
  check("설정 preset: nothing blank where a value is expected, after setup's preset or 설정's fill (was \(blanks(fresh).count))",
    blanks(viaSetup).isEmpty && blanks(applied).isEmpty && blanks(fresh).count > 20)
}
#endif
